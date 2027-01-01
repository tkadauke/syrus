require "rails_helper"

RSpec.describe WorkflowOutcomeOverrides::ReviewGate do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user:) }
  let_it_be(:job) { Factories.job_record(user:, repository:, state: "failed") }
  let(:workflow) { Workflow.create!(job:, trigger_kind: "initial", state: "failed", started_at: 1.minute.ago) }
  let(:head) { "a" * 40 }
  let!(:implementation) do
    workflow.steps.create!(kind: "implement", position: 1, state: "succeeded")
      .runs.create!(job:, trigger_kind: "initial", state: "succeeded", head_sha: head)
  end
  let(:details) { { "reviewed_head_sha" => head, "required" => false, "failure_code" => "review_evidence_capture_failed" } }
  let(:review) { workflow.steps.create!(kind: "adversarial_review", position: 2, state: "failed", details:) }
  let!(:run) { review.runs.create!(job:, trigger_kind: "initial", state: "failed") }

  def candidate
    WorkflowOutcomeOverrides::CandidateResolver.for_job(job.reload).find { |value| value.gate_failure[:gate_kind].in?(%w[optional_review required_review review_panel]) }
  end

  def record
    WorkflowOutcomeOverrides::Recorder.call(job:, fingerprint_digest: candidate.fingerprint.digest, actor: user,
      channel: "ui", reason: "Verified the reviewer outage", permission_decision: { "decision" => "confirmed" })
  end

  it "skips an unavailable optional review once and keeps the failed evidence" do
    continuation = workflow.steps.create!(kind: "summarize", state: "cancelled", position: 3)
    workflow.update!(chain_template: [ { "type" => "loop", "steps" => %w[implement adversarial_review], "max_iterations" => 3 } ])
    review.update!(next_step: continuation, loop_id: "review")
    override = record
    2.times { WorkflowOutcomeOverrides::Resumer.call(override:) }
    expect(review.reload).to be_skipped
    expect(run.reload).to be_failed
    expect(override.reload).to be_consumed
    expect(continuation.reload.runs.count).to eq(1)
    expect(workflow.steps.where(kind: "implement").count).to eq(1)
    expect(workflow.reload.artifact("adversarial_review_iterations").sole).to include(
      "verdict" => "skipped", "run_id" => run.id, "reviewed_head_sha" => head, "outcome_override_id" => override.id
    )
    expect(WorkflowOutcomeOverrides::CandidateResolver.for_job(job.reload)).to be_empty
  end

  it "allows an unavailable inline panel reviewer but excludes a fanout child" do
    decision = { "members" => [ { "provider" => "claude" } ], "min_members" => 1,
      "panel_id" => "inline", "on_unavailable" => "fail" }
    review.update!(details: details.except("failure_code").merge("panel_execution" => decision))
    handler = Steps::AdversarialReview.new(run.reload)
    allow(handler).to receive(:review_config).and_return(nil)
    allow_any_instance_of(WorkflowWorkspace).to receive(:setup).and_return(true)
    allow(handler).to receive(:capture_review_evidence!)
    run.update!(prompt: "Review this commit")
    allow(handler).to receive(:run_agent).and_raise(
      Steps::Base::StepFailed.new("expired", problem_code: :provider_auth_expired)
    )
    expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
      expect(error.problem.code).to eq("review_execution_unavailable")
      run.create_run_diagnostic!(error_class: error.class.name, problem_code: error.problem.code)
    end
    inline = review.reload.details
    expect(inline["panel_member"]).to be(true)
    review.update!(details: inline.except("panel_execution"))
    expect(candidate).to be_nil
    review.update!(details: inline)
    WorkflowOutcomeOverrides::Resumer.call(override: record)
    expect(review.reload).to be_skipped
  end

  it "allows only the consumed required review exception through the barrier on this commit" do
    workflow.set_artifact!("review_gate_contributions", [
      { "step_kind" => review.kind, "required" => true, "verdict_artifact" => "adversarial_review_iterations" }
    ])
    continuation = workflow.steps.create!(kind: "summarize", state: "cancelled", position: 3)
    review.update!(next_step: continuation, details: details.merge("required" => true, "panel_member" => true,
      "panel_execution" => { "members" => [ { "provider" => "codex" } ] }))
    run.create_run_diagnostic!(error_class: "StepFailed", problem_code: "missing_required_tool_call")
    barrier = Workflows::ImmutableReviewHeadBarrier
    override = record
    expect(override.gate_kind).to eq("required_review")
    expect(barrier.satisfied_for?(continuation)).to be(false)
    2.times { WorkflowOutcomeOverrides::Resumer.call(override:) }
    expect(continuation.reload.runs.count).to eq(1)
    expect(review.reload).to be_skipped
    expect(run.reload).to be_failed
    expect(override.reload).to be_consumed
    expect(barrier.required_reviews_satisfied?(workflow.reload)).to be(true)
    implementation.update!(head_sha: "b" * 40)
    expect(barrier.satisfied_for?(continuation.reload)).to be(false)
    expect(barrier.required_reviews_satisfied?(workflow.reload)).to be(false)
  end

  it "rejects a changed verdict before consuming the exception" do
    review.update!(details: details.merge("required" => true))
    override = record
    workflow.set_artifact!("adversarial_review_iterations", [ { "iteration" => review.iteration, "verdict" => "needs_work" } ])
    expect(candidate).to be_nil
    expect { WorkflowOutcomeOverrides::Resumer.call(override:) }.to raise_error(WorkflowOutcomeOverrides::Resumer::ResumeFailed)
    expect(override.reload).not_to be_consumed
  end

  it "preserves independent panel votes when a failed collector cannot skip a request for changes" do
    review.update!(kind: "review_panel_collect", details: details.merge(
      "required" => true, "panel_id" => "panel", "panel_review_kind" => "security_review",
      "failure_code" => "review_execution_unavailable"
    ))
    workflow.set_artifact!("security_review_iterations", [
      { "iteration" => review.iteration, "panel_id" => "panel", "verdict" => "needs_work", "provider" => "codex" }
    ])

    result = WorkflowOutcomeOverrides::CandidateResolver.new(job.reload).inspection
    expect(result.fetch(:denied_reviews).sole).to include(reason_code: :verdict)
    expect(result.fetch(:candidates).sole).to include(gate_kind: "review", step_id: review.id)
  end

  it "rejects unknown requirements, unclassified and stale review evidence" do
    review.update!(details: details.except("required"))
    expect(candidate).to be_nil
    review.update!(details: details.except("failure_code"))
    expect(candidate).to be_nil
    review.update!(details:)
    override = record
    implementation.update!(head_sha: "b" * 40)
    expect { WorkflowOutcomeOverrides::Resumer.call(override:) }.to raise_error(WorkflowOutcomeOverrides::Resumer::ResumeFailed)
    expect(override.reload).not_to be_consumed
    expect(review.reload).to be_failed
  end

  it "passes a failed Workflow over a required review whose reviewer never ran" do
    # A required review that could not execute fails its Workflow with a
    # remediation that forbids resuming the Step in place. Overriding it is
    # the operator's way past that: the Step must be skipped and the Workflow
    # continue, without asking the same reviewer again.
    reason = "reviewer did not call submit_security_review after 1 prior failed attempt(s) of the same kind"
    continuation = workflow.steps.create!(kind: "summarize", state: "cancelled", position: 3)
    review.update!(kind: "security_review", next_step: continuation, details: { "reviewed_head_sha" => head,
      "required" => true, "security_review_skipped" => true, "security_review_skip_reason" => reason })
    run.create_run_diagnostic!(error_class: "Steps::Base::StepFailed", problem_code: "review_execution_unavailable")
    # The barrier's view of the Workflow: the security review is required.
    workflow.set_artifact!("review_gate_contributions", [ { "step_kind" => "security_review",
      "verdict_artifact" => "security_review_iterations", "exit_verdicts" => %w[approved skipped], "required" => true } ])
    workflow.set_artifact!("security_review_iterations", [ {
      "iteration" => review.iteration, "step_id" => review.id, "run_id" => run.id,
      "critique" => "Security review skipped: #{reason}", "verdict" => "skipped", "skipped" => true, "skip_reason" => reason
    } ])
    infrastructure = WorkflowOutcomeOverrides::CandidateResolver.for_job(job.reload)
      .find { |value| value.gate_failure[:gate_kind] == "reviewer_infrastructure" }
    override = WorkflowOutcomeOverrides::Recorder.call(job:, fingerprint_digest: infrastructure.fingerprint.digest,
      actor: user, channel: "ui", reason: "The reviewer declined to run", permission_decision: { "decision" => "confirmed" })

    WorkflowOutcomeOverrides::Resumer.call(override:)

    expect(override.reload).to be_consumed
    expect(review.reload).to be_skipped
    expect(run.reload).to be_failed
    expect(continuation.reload.runs.count).to eq(1)
    expect(Workflows::ImmutableReviewHeadBarrier.satisfied_for?(continuation)).to be(true)
    expect(workflow.reload).not_to be_failed
    expect(workflow.artifact("security_review_iterations").sole).to include(
      "effective_verdict" => "approved", "outcome_override_id" => override.id, "reviewed_head_sha" => head
    )
  end

  context "with an active panel" do
    let(:vote) { { "iteration" => 1, "panel_id" => "panel", "verdict" => "needs_work", "provider" => "claude", "reviewed_head_sha" => head } }
    let(:aggregate) { vote.merge("aggregate" => true) }

    before do
      job.update_columns(state: "running")
      workflow.update_columns(state: "running")
      review.update_columns(kind: "review_panel_collect", state: "succeeded", loop_id: "review",
        details: { "reviewed_head_sha" => head, "panel_id" => "panel", "panel_review_kind" => "adversarial_review" })
      repair = workflow.steps.create!(kind: "implement", position: 3, loop_id: "review", iteration: 2)
      review.update!(next_step: repair)
      workflow.set_artifact!("adversarial_review_iterations", [ vote, aggregate ])
    end

    it "keeps implementation and latest workflow reads constant as collectors accumulate" do
      attempts = [ workflow, Workflow.create!(job:, trigger_kind: "initial", state: "running") ]
      reads = lambda do
        statements = []
        track = lambda do |*, payload|
          sql = payload[:sql]
          statements << sql if payload[:name] != "SCHEMA" && sql.match?(/\bFROM [`"]?(workflows|steps|runs)\b/i)
        end
        ActiveSupport::Notifications.subscribed(track, "sql.active_record") { expect(candidate).to be_nil }
        statements.size
      end

      attempts.each do |attempt|
        attempt.steps.create!(kind: "review_panel_collect", position: 10, state: "succeeded",
          details: review.details.merge("panel_id" => "older"))
      end
      baseline = reads.call
      expect(baseline).to be_positive
      attempts.each do |attempt|
        3.times do |index|
          attempt.steps.create!(kind: "review_panel_collect", position: 11 + index, state: "succeeded",
            details: review.details.merge("panel_id" => "older-#{index}"))
        end
      end

      expect(reads.call).to eq(baseline)
    end

    it "dispatches the grader continuation without releasing work that depends on collection" do
      repair = review.next_step
      collect = workflow.steps.create!(kind: "grader_collect", position: 4, depends_on_ids: [ repair.id ])
      publish = workflow.steps.create!(kind: "summarize", position: 5, depends_on_ids: [ collect.id ])
      repair.update!(next_step: collect)
      collect.update!(next_step: publish)
      WorkflowOutcomeOverrides::Resumer.call(override: record)
      expect(repair.reload).to be_skipped
      expect(collect.reload.depends_on_ids).to eq([ review.id ])
      expect(collect.runs.count).to eq(1)
      expect(publish.reload.runs).to be_empty
    end

    it "applies one panel decision without replacing any member vote" do
      other_job = Factories.job_record(user:, repository:, state: "failed")
      expect { WorkflowOutcomeOverrides::CandidateResolver.new(other_job).find!(candidate.fingerprint.digest) }
        .to raise_error(WorkflowOutcomeOverrides::CandidateResolver::NotFound)
      override = record
      WorkflowOutcomeOverrides::Resumer.call(override:)
      entries = workflow.reload.artifact("adversarial_review_iterations")
      expect(entries.first).to eq(vote)
      expect(entries.last).to include("effective_verdict" => "approved", "outcome_override_id" => override.id)
      expect(override.reload).to be_consumed
      expect(WorkflowOutcomeOverrides::CandidateResolver.for_job(job.reload)).to be_empty
      expect(other_job.reload).to be_failed
    end

    it "cannot consume a panel decision after a vote changes" do
      override = record
      workflow.set_artifact!("adversarial_review_iterations", [ vote.merge("critique" => "new"), aggregate ])
      expect { WorkflowOutcomeOverrides::Resumer.call(override:) }.to raise_error(WorkflowOutcomeOverrides::Resumer::ResumeFailed)
      expect(override.reload).not_to be_consumed
    end
  end
end
