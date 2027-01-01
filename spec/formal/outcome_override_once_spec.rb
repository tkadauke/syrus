require "rails_helper"

RSpec.describe "outcome-override single-use interleaving", :ci_only do
  self.use_transactional_tests = false

  after do
    # Non-transactional: overrides are append-only (destroy raises, and Job
    # restricts deletion while they exist), so they would otherwise block
    # every later non-transactional spec's cleanup. Delete them past the model.
    WorkflowOutcomeOverride.delete_all
    User.find_each { |user| complete_memory_offboarding!(user) }
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "records one row when concurrent recorders observe the same fingerprint" do
    user = Factories.user
    job = Factories.job(user:)
    workflow = job.workflows.last
    Step.create!(workflow:, kind: "grader", position: 10, state: "failed", details: {
      "name" => "lint", "required" => true, "technically_overridable" => true,
      "command" => "bin/lint", "exit_code" => 1, "output" => "known false positive"
    })
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY, "a" * 40)
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY, "plan-v1")
    candidate = WorkflowOutcomeOverrides::CandidateResolver.for_job(job).sole
    arguments = {
      job:, fingerprint_digest: candidate.fingerprint.digest, actor: user,
      channel: "agent", reason: "The configured check is demonstrably incorrect",
      permission_decision: { "decision" => "confirmed" }
    }

    active_barrier = nil
    allow(WorkflowOutcomeOverride).to receive(:find_by).and_wrap_original do |original, *args|
      result = original.call(*args)
      active_barrier&.wait(:both_recorders_observed_absence) if args.first == {
        fingerprint_digest: candidate.fingerprint.digest, invalidation_cause: nil
      }
      result
    end
    callers = 2.times.map do
      lambda do |barrier|
        active_barrier = barrier
        WorkflowOutcomeOverrides::Recorder.call(**arguments)
      end
    end

    run_concurrent_writers(callers, timeout: 60)

    expect(WorkflowOutcomeOverride.where(fingerprint_digest: candidate.fingerprint.digest).count).to eq(1)
  end

  it "records a fresh row in place of an invalidated one instead of returning it" do
    user = Factories.user
    job = Factories.job(user:)
    workflow = job.workflows.last
    Step.create!(workflow:, kind: "grader", position: 10, state: "failed", details: {
      "name" => "lint", "required" => true, "technically_overridable" => true,
      "command" => "bin/lint", "exit_code" => 1, "output" => "known false positive"
    })
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY, "a" * 40)
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY, "plan-v1")
    candidate = WorkflowOutcomeOverrides::CandidateResolver.for_job(job).sole
    arguments = {
      job:, fingerprint_digest: candidate.fingerprint.digest, actor: user,
      channel: "agent", reason: "The configured check is demonstrably incorrect",
      permission_decision: { "decision" => "confirmed" }
    }
    override = WorkflowOutcomeOverrides::Recorder.call(**arguments)
    override.invalidate!("resume_failed")

    recorded = WorkflowOutcomeOverrides::Recorder.call(**arguments)
    expect(recorded).not_to eq(override)
    expect(recorded).not_to be_invalidated
    expect(override.reload).to be_invalidated
  end

  it "lets only one concurrent grader application win consumption" do
    user = Factories.user
    job = Factories.job(user:)
    workflow = job.workflows.last
    grader = grader_step(workflow, 10)
    services = 2.times.map { grader_service(workflow, grader, head: "a" * 40) }
    override = record_grader_override(user, job, workflow, grader, services.first)
    active_barrier = nil
    results = Queue.new
    allow_any_instance_of(WorkflowOutcomeOverride).to receive(:consume!).and_wrap_original do |original, *args|
      active_barrier&.wait(:both_graders_selected_pending_override)
      original.call(*args)
    end
    callers = services.map do |service|
      lambda do |barrier|
        active_barrier = barrier
        results << service.apply!
      end
    end

    run_concurrent_writers(callers, timeout: 60)

    expect(2.times.map { results.pop }.tally).to eq(true => 1, false => 1)
    expect(override.reload).to be_consumed
  end

  it "lets only one concurrent review application win consumption" do
    user = Factories.user
    job = Factories.job(user:)
    workflow = job.workflows.last
    reviewed_head_sha = "c" * 40
    vote = {
      "iteration" => 1, "step_id" => 40, "provider" => "codex", "model" => "gpt-5",
      "verdict" => "needs_work", "critique" => "False positive."
    }
    review = Step.create!(workflow:, kind: "adversarial_review", position: 20, state: "succeeded",
      iteration: 1, details: { "reviewed_head_sha" => reviewed_head_sha })
    override = record_review_override(user, job, workflow, review, reviewed_head_sha, vote)
    arguments = {
      workflow:, collector_step: review, review_kind: "adversarial_review",
      panel_id: nil, reviewed_head_sha:, vote:
    }
    active_barrier = nil
    results = Queue.new
    allow_any_instance_of(WorkflowOutcomeOverride).to receive(:consume!).and_wrap_original do |original, *args|
      active_barrier&.wait(:both_reviews_selected_pending_override)
      original.call(*args)
    end
    callers = 2.times.map do
      lambda do |barrier|
        active_barrier = barrier
        results << WorkflowOutcomeOverrides::ReviewVerdict.apply!(**arguments)
      end
    end

    run_concurrent_writers(callers, timeout: 60)

    outcomes = 2.times.map { results.pop }
    expect(outcomes.count { |result| result["effective_verdict"] == "approved" }).to eq(1)
    expect(outcomes.count { |result| result == vote }).to eq(1)
    expect(override.reload).to be_consumed
  end

  it "consumes only an exact pending row and never reuses or cross-invalidates it" do
    user = Factories.user
    job = Factories.job(user:)
    first_workflow = job.workflows.last
    second_workflow = Workflow.create!(
      job:, user: job.user, trigger_kind: first_workflow.trigger_kind,
      agent_provider: job.agent_provider, priority: job.priority
    )
    first_grader = grader_step(first_workflow, 10)
    second_grader = grader_step(second_workflow, 10)
    first_service = grader_service(first_workflow, first_grader, head: "a" * 40)
    second_service = grader_service(second_workflow, second_grader, head: "a" * 40)
    first_override = record_grader_override(user, job, first_workflow, first_grader, first_service)
    second_override = record_grader_override(user, job, second_workflow, second_grader, second_service)

    stale_fingerprint = first_override.fingerprint.to_h.merge(candidate_head_sha: "f" * 40)
    expect { first_override.consume!(stale_fingerprint) }
      .to raise_error(ActiveRecord::RecordInvalid) do |error|
        expect(error.record).to eq(first_override)
        expect(error.record.errors.attribute_names).to include(:base)
      end
    changed_second = grader_service(second_workflow, second_grader, head: "b" * 40)
    expect(changed_second.apply!).to be(false)
    expect(first_override.reload).to have_attributes(consumed_at: nil, invalidation_cause: nil)
    expect(second_override.reload).to have_attributes(consumed_at: nil, invalidation_cause: "candidate_changed")

    expect(first_service.apply!).to be(true)
    expect(first_service.apply!).to be(false)
    expect(first_override.reload).to be_consumed
  end

  it "applies review evidence once while active-loop reconciliation is atomic" do
    user = Factories.user
    job = Factories.job(user:)
    workflow = job.workflows.last
    reviewed_head_sha = "c" * 40
    vote = {
      "iteration" => 1, "step_id" => 40, "provider" => "codex", "model" => "gpt-5",
      "verdict" => "needs_work", "critique" => "False positive."
    }
    workflow.set_artifact!("adversarial_review_iterations", [ vote ])
    review = Step.create!(workflow:, kind: "adversarial_review", position: 20, state: "succeeded",
      iteration: 1, loop_id: "review-loop", details: { "reviewed_head_sha" => reviewed_head_sha })
    repair = Step.create!(workflow:, kind: "implement", position: 21, iteration: 2, loop_id: "review-loop")
    continuation = Step.create!(workflow:, kind: "summarize", position: 22)
    review.update!(next_step_id: repair.id)
    repair.update!(next_step_id: continuation.id)
    identity = WorkflowOutcomeOverrides::ReviewVerdict.gate_identity(
      review_kind: "adversarial_review", panel_id: nil, vote:
    )
    digest = WorkflowOutcomeOverrides::ReviewVerdict.evidence_digest(vote)
    override = WorkflowOutcomeOverride.record!(
      gate_failure: { outcome: "failed", technically_overridable: true, structural: false,
                      gate_identity: identity, evidence_digest: digest },
      job:, workflow:, step: review, actor: user, gate_kind: "review", gate_identity: identity,
      candidate_head_sha: reviewed_head_sha, prompt_version: "adversarial_review",
      evidence_digest: digest, channel: "ui", reason: "Confirmed false positive",
      permission_decision: { "state" => "allow" }
    )

    WorkflowOutcomeOverrides::Resumer.call(override:)
    replay = WorkflowOutcomeOverrides::ReviewVerdict.apply!(
      workflow:, collector_step: review, review_kind: "adversarial_review",
      panel_id: nil, reviewed_head_sha:, vote:
    )

    expect(replay).to eq(vote)
    expect(override.reload).to be_consumed
    expect(workflow.reload.artifact("adversarial_review_iterations").sole)
      .to include("effective_verdict" => "approved", "outcome_override_id" => override.id)
    expect(repair.reload).to be_skipped
    expect(continuation.runs.count).to eq(1)
  end

  def grader_step(workflow, position)
    Step.create!(workflow:, kind: "grader", position:, state: "failed", details: {
      "name" => "rspec", "required" => true, "technically_overridable" => true,
      "command" => "bin/rspec", "exit_code" => 1, "output" => "failure"
    })
  end

  def grader_service(workflow, grader, head:)
    WorkflowOutcomeOverrides::GraderResult.new(
      workflow:, grader_step: grader, candidate_head_sha: head,
      candidate_tree_sha: "d" * 40, candidate_base_sha: "e" * 40,
      grader_plan_digest: "plan-v1",
      required_grader_plan: [ { "grader_key" => "rspec", "required" => true } ]
    )
  end

  def record_grader_override(user, job, workflow, grader, service)
    WorkflowOutcomeOverride.record!(
      gate_failure: service.failure, job:, workflow:, step: grader, actor: user,
      gate_kind: service.gate_kind, gate_identity: service.gate_identity,
      candidate_head_sha: "a" * 40, candidate_tree_sha: "d" * 40,
      candidate_base_sha: "e" * 40, plan_version: service.plan_version,
      evidence_digest: service.evidence_digest, channel: "ui",
      reason: "Confirmed false positive", permission_decision: { "state" => "allow" }
    )
  end

  def record_review_override(user, job, workflow, review, reviewed_head_sha, vote)
    identity = WorkflowOutcomeOverrides::ReviewVerdict.gate_identity(
      review_kind: "adversarial_review", panel_id: nil, vote:
    )
    digest = WorkflowOutcomeOverrides::ReviewVerdict.evidence_digest(vote)
    WorkflowOutcomeOverride.record!(
      gate_failure: { outcome: "failed", technically_overridable: true, structural: false,
                      gate_identity: identity, evidence_digest: digest },
      job:, workflow:, step: review, actor: user, gate_kind: "review", gate_identity: identity,
      candidate_head_sha: reviewed_head_sha, prompt_version: "adversarial_review",
      evidence_digest: digest, channel: "ui", reason: "Confirmed false positive",
      permission_decision: { "state" => "allow" }
    )
  end
end
