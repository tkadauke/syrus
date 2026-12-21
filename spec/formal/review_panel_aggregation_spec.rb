require "rails_helper"

RSpec.describe "review-panel aggregation interleaving", :ci_only do
  self.use_transactional_tests = false

  it "includes a locked submission and an applied exact-head override in the aggregate" do
    user = Factories.user(codex_api_key: "test")
    repository = Factories.repository(user: user)
    job = Factories.job(repository: repository, user: user, owner_user: user)
    workflow = job.workflows.last
    reviewed_sha = "a" * 40
    panel_id = "routing-rule-44"

    skipped_step = Step.create!(
      workflow:, kind: "adversarial_review", position: 100, iteration: 1,
      details: { "panel_member" => true, "panel_id" => panel_id,
                 "provider" => "claude", "reviewed_head_sha" => reviewed_sha }
    )
    skipped_run = Run.create!(job:, step: skipped_step, trigger_kind: workflow.trigger_kind, agent_provider: "claude")
    allow(ReviewFindingEvents).to receive(:record)
    Steps::AdversarialReview.new(skipped_run).send(:skip_review!, "provider unavailable")

    dispatcher = StepDispatcher.new(workflow, advancing_from: skipped_step)
    dispatcher.send(:stamp_review_artifact!, "adversarial_review_iterations")
    skipped_vote = workflow.reload.artifact("adversarial_review_iterations").sole
    identity = WorkflowOutcomeOverrides::ReviewVerdict.gate_identity(
      review_kind: "adversarial_review", panel_id:, vote: skipped_vote
    )
    digest = WorkflowOutcomeOverrides::ReviewVerdict.evidence_digest(skipped_vote)
    override = WorkflowOutcomeOverride.record!(
      gate_failure: { outcome: "failed", technically_overridable: true, structural: false,
                      gate_identity: identity, evidence_digest: digest },
      job:, workflow:, actor: user, gate_kind: "reviewer_infrastructure", gate_identity: identity,
      candidate_head_sha: reviewed_sha, prompt_version: "adversarial_review", evidence_digest: digest,
      channel: "ui", reason: "Confirmed provider outage", permission_decision: { "state" => "allow" }
    )
    dispatcher.send(:apply_review_outcome_override!, "adversarial_review_iterations", "adversarial_review")

    submitted_step = Step.create!(
      workflow:, kind: "adversarial_review", position: 101, iteration: 1,
      details: { "panel_member" => true, "panel_id" => panel_id,
                 "provider" => "codex", "reviewed_head_sha" => reviewed_sha }
    )
    submitted_run = Run.create!(job:, step: submitted_step, trigger_kind: workflow.trigger_kind,
                                agent_provider: "codex", model: "gpt-5")
    collect = Step.create!(
      workflow:, kind: "review_panel_collect", position: 102, iteration: 1,
      details: { "panel_review_kind" => "adversarial_review", "panel_id" => panel_id,
                 "consensus" => "majority", "min_members" => 2, "dropped_members" => [],
                 "required" => true, "reviewed_head_sha" => reviewed_sha }
    )
    collect_run = Run.create!(job:, step: collect, trigger_kind: workflow.trigger_kind)

    active_barrier = nil
    allow(ReviewFindingEvents).to receive(:record) { active_barrier&.wait(:submission_holds_lock) }
    callers = [
      lambda do |barrier|
        active_barrier = barrier
        ReviewEvidence::VerdictSubmission.call!(
          run: submitted_run, artifact_key: "adversarial_review_iterations",
          review_kind: "adversarial_review", critique: "Looks good.", verdict: "approved"
        )
      end,
      lambda do |barrier|
        barrier.wait(:submission_holds_lock)
        Steps::ReviewPanelCollect.new(collect_run).call
      end
    ]

    cleanup = lambda do
      override.delete
      repository.destroy!
      complete_memory_offboarding!(user)
    end
    run_concurrent_writers(callers, cleanup:) do
      entries = workflow.reload.artifact("adversarial_review_iterations")
      aggregate = entries.find { |entry| entry["aggregate"] }
      expect(entries).to include(include("run_id" => submitted_run.id, "verdict" => "approved"))
      expect(aggregate.fetch("votes")).to include(
        include("original_verdict" => "skipped", "effective_verdict" => "approved",
                "outcome_override_id" => override.id),
        include("verdict" => "approved")
      )
      expect(ProviderRouting::PanelConsensus.call(
        member_verdicts: aggregate.fetch("votes").map do |vote|
          vote.merge("verdict" => vote["effective_verdict"] || vote["verdict"])
        end,
        consensus: "majority", min_members: 2
      ).verdict).to eq("approved")
    end
  end
end
