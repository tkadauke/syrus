require "rails_helper"

RSpec.describe App::JobRetryActions do
  let(:user) { Factories.user }
  let(:repo) { Factories.repository(user: user) }

  def actions_for(job)
    described_class.for(job)
  end

  def build_failed_workflow(job, trigger_kind: "initial", failed_step_kind: "coverage_analyze")
    if trigger_kind != "initial" && !job.workflows.exists?(trigger_kind: "initial")
      Workflow.create!(
        job: job,
        trigger_kind: "initial",
        agent_provider: job.agent_provider,
        state: "succeeded",
        started_at: 4.minutes.ago,
        finished_at: 3.minutes.ago
      )
    end
    workflow = Workflow.create!(
      job: job,
      trigger_kind: trigger_kind,
      agent_provider: job.agent_provider,
      state: "failed",
      started_at: 2.minutes.ago,
      finished_at: 1.minute.ago
    )
    step = workflow.steps.create!(
      kind: failed_step_kind,
      position: 1,
      state: "failed",
      started_at: 2.minutes.ago,
      finished_at: 1.minute.ago
    )
    [ workflow, step ]
  end

  def classify_failure(step, classification:, retryable: false)
    run = Run.create!(job: step.workflow.job, step: step, trigger_kind: step.workflow.trigger_kind, state: "failed")
    RunFailureClassification.create!(
      run: run,
      classification: classification,
      classified_at: Time.current,
      retryable: retryable,
      confidence: 0.9,
      reason: "test classification"
    )
    run
  end

  def recovery_decision(action, source_run_id: 123)
    RecoveryDecision::Decision.new(
      kind: action, outcome: "measured_failure", headline: action.humanize,
      recommended_action: action, mode: "failed_step", explanation: "Recover the failed step.",
      guidance: nil, evidence: { source_run_id: }
    )
  end

  it "builds failed-step executions for branch and work-unit recovery" do
    job = Factories.job_record(user: user, repository: repo, state: "failed")
    service = described_class.new(job)
    base = { key: "retry_failed_step", label: "Retry", path: "/retry_step" }
    allow(service).to receive(:failed_step_action).and_return(base)

    %w[run_branch rebuild_unit].each do |action|
      allow(service).to receive(:recovery_decision).and_return(recovery_decision(action))

      expect(service.send(:recovery_action)).to include(
        key: action, path: "/retry_step", body: { recovery_action: action }
      )
    end
  end

  it "does not route a resume-like recovery without a source run to failed-step retry" do
    service = described_class.new(Factories.job_record(user: user, repository: repo, state: "failed"))
    allow(service).to receive(:recovery_decision).and_return(recovery_decision("answer_question", source_run_id: nil))
    allow(service).to receive(:failed_step_action).and_return(path: "/retry_step")

    expect(service.send(:recovery_action)).to be_nil
  end

  it "routes answer-question recovery to the live parked question" do
    job = Factories.job_record(user: user, repository: repo, state: "failed")
    workflow, step = build_failed_workflow(job)
    run = step.runs.create!(job:, trigger_kind: workflow.trigger_kind, state: "failed")
    question = AgentQuestion.create!(run:, questions: [ { "question" => "Which database?", "options" => nil, "multiple" => false } ], asked_at: Time.current)
    service = described_class.new(job)
    allow(service).to receive(:recovery_decision).and_return(recovery_decision("answer_question", source_run_id: run.id))

    expect(service.send(:recovery_action)).to include(
      path: "/api/v1/app/agent_questions/#{question.id}/answer", body: { answer_question: true }
    )
  end

  describe "when the declaration conflicts with the work-definition retry gate" do
    it "requires an operator decision and hides the doomed retry-in-place action" do
      job = Factories.job_record(user: user, repository: repo, state: "failed")
      _workflow, step = build_failed_workflow(job, trigger_kind: "replay", failed_step_kind: "coverage_analyze")
      classify_failure(step, classification: "git_state_corrupt")

      actions = actions_for(job)

      expect(actions[:recovery_decision]).to include(recommended_action: "operator_only")
      expect(actions[:recovery]).to be_nil
      expect(actions[:failed_step]).to be_nil
    end
  end

  describe "when workspace recovery fails before an unstarted grade loop" do
    it "offers an executable fresh implementation retry and hides retry-in-place" do
      job = Factories.job_record(user: user, repository: repo, state: "failed")
      workflow, step = build_failed_workflow(job, failed_step_kind: "adversarial_review")
      classify_failure(step, classification: "workspace_recovery_failed", retryable: true)
      workflow.steps.create!(kind: "grader_fanout", position: 2, state: "cancelled", loop_id: "grade-loop")
      workflow.steps.create!(kind: "grader_collect", position: 3, state: "cancelled", loop_id: "grade-loop")
      workflow.steps.create!(kind: "summarize", position: 4, state: "cancelled")

      actions = actions_for(job)

      expect(RetryFailedStepEnqueuer.failed_step_for(workflow)).to eq(step)
      expect(actions[:failed_step]).to be_nil
      expect(actions[:implementation]).to include(
        key: "retry_implementation",
        path: "/api/v1/app/jobs/#{job.id}/retry_implementation"
      )
    end
  end

  describe "when a post-implementation step fails with a retryable, non-git classification" do
    it "offers the handler's declared fresh-session retry" do
      job = Factories.job_record(user: user, repository: repo, state: "failed")
      workflow, step = build_failed_workflow(job, failed_step_kind: "coverage_analyze")
      classify_failure(step, classification: "timeout", retryable: true)

      actions = actions_for(job)

      expect(actions[:recovery_decision]).to include(
        kind: "timeout", recommended_action: "retry_fresh_session",
        measured_failures: [], inconclusive_infrastructure_failures: []
      )
      expect(actions[:implementation]).to be_nil
      expect(actions[:failed_step]).to include(
        key: "retry_failed_step",
        workflow_id: workflow.id,
        step_kind: "coverage_analyze"
      )
    end
  end

  it "labels legacy validated-head recovery as a fresh-session retry through the failed-step path" do
    job = Factories.job_record(user: user, repository: repo, state: "failed")
    workflow, step = build_failed_workflow(job, failed_step_kind: "pr_open")
    classify_failure(step, classification: "pr_open_validated_head_lost", retryable: true)

    actions = actions_for(job)

    expect(actions[:failed_step]).to include(
      key: "retry_failed_step",
      label: "Retry in a fresh session",
      workflow_id: workflow.id,
      step_kind: "pr_open"
    )
    expect(actions[:implementation]).to be_nil
  end

  # Regression: an adversarial review failed with a problem whose remediation
  # is escalate. The Job page still offered Retry, and the retry was refused
  # at once because escalate cannot resume in place.
  describe "when a review fails with a problem that cannot resume in place" do
    it "does not offer a retry that would be refused" do
      job = Factories.job_record(user: user, repository: repo, state: "failed")
      workflow, step = build_failed_workflow(job, failed_step_kind: "adversarial_review")
      classify_failure(step, classification: "provider_prompt_too_long")

      expect(RetryFailedStepEnqueuer.resume_eligibility(workflow:, failed_step: step)).not_to be_eligible
      expect(actions_for(job)[:failed_step]).to be_nil
      serialized = App::JobDetailPayload.workflow_summaries(job:, user:).fetch(:workflows).find { |entry| entry[:id] == workflow.id }
      expect(serialized[:retry_available]).to be(false)
    end
  end

  # Regression: a summarize step failed with an escalate-remediation problem.
  # The step could not resume in place, and the implementation retry refused
  # with "should be retried from that step", so neither the Job page nor the
  # API had any retry that would run.
  describe "when a post-implementation step fails and cannot resume in place" do
    it "offers an implementation retry instead of a dead end" do
      job = Factories.job_record(user: user, repository: repo, state: "failed")
      workflow, step = build_failed_workflow(job, failed_step_kind: "summarize")
      classify_failure(step, classification: "application_error")

      expect(RetryFailedStepEnqueuer.resume_eligibility(workflow:, failed_step: step)).not_to be_eligible
      expect(RetryJobs::Modes::Implementation.new(job: job).preflight).to be_eligible
      actions = actions_for(job)
      expect(actions[:failed_step]).to be_nil
      expect(actions[:implementation]).to include(key: "retry_implementation", path: "/api/v1/app/jobs/#{job.id}/retry_implementation")
    end
  end

  describe "when a post-implementation step fails with no failure classification recorded" do
    it "keeps today's behavior: no implementation retry, retry-in-place is offered" do
      job = Factories.job_record(user: user, repository: repo, state: "failed")
      workflow, _step = build_failed_workflow(job, failed_step_kind: "coverage_analyze")

      actions = actions_for(job)

      expect(actions[:implementation]).to be_nil
      expect(actions[:failed_step]).to include(
        key: "retry_failed_step",
        workflow_id: workflow.id,
        step_kind: "coverage_analyze"
      )
    end
  end

  it "preserves the recovery decision while active work temporarily blocks its action" do
    job = Factories.job_record(user: user, repository: repo, state: "failed")
    workflow, = build_failed_workflow(job)
    blocker = RetryFailedStepEnqueuer::Blocker.new(
      reason_code: "active_work_lock", workflow_id: 123, workflow_slug: "WF-123", work_unit_id: 456
    )
    allow(RetryFailedStepEnqueuer).to receive(:preflight).with(workflow: workflow).and_return(blocker)

    actions = actions_for(job)

    expect(actions[:failed_step]).to be_nil
    expect(actions[:failed_step_blocker]).to include(
      reason_code: "active_work_lock", workflow_slug: "WF-123", work_unit_id: 456,
      message: "Available after WF-123 finishes."
    )
    expect(actions[:recovery_decision]).to be_present

    allow(RetryFailedStepEnqueuer).to receive(:preflight).with(workflow: workflow).and_return(nil)
    expect(actions_for(job)[:failed_step]).to include(workflow_id: workflow.id)
  end

  describe "when a grade loop failed" do
    it "requires an operator decision when no problem was declared" do
      job = Factories.job_record(user: user, repository: repo, state: "failed")
      workflow = Workflow.create!(
        job: job,
        trigger_kind: "retry",
        agent_provider: job.agent_provider,
        state: "failed",
        chain_template: [
          {
            "type" => "retry_until",
            "max_iterations" => 2,
            "repair" => [ "implement" ],
            "check" => [ "grader_fanout", "grader_collect" ],
            "repair_first" => false
          }
        ],
        started_at: 2.minutes.ago,
        finished_at: 1.minute.ago
      )
      fanout = workflow.steps.create!(kind: "grader_fanout", position: 1, state: "succeeded", loop_id: "grade-loop")
      collect = workflow.steps.create!(kind: "grader_collect", position: 2, state: "failed", loop_id: "grade-loop")
      fanout.update!(next_step: collect)

      actions = actions_for(job)

      expect(actions[:failed_step]).to include(
        key: "retry_failed_step",
        label: "Operator decision needed",
        step_kind: "grader_fanout"
      )
    end

    it "requires an operator decision when cancelled graders have no declared problem" do
      job = Factories.job_record(user: user, repository: repo, state: "failed")
      workflow = Workflow.create!(
        job: job,
        trigger_kind: "initial",
        agent_provider: job.agent_provider,
        state: "failed",
        chain_template: [
          {
            "type" => "retry_until",
            "max_iterations" => 2,
            "repair" => [ "implement" ],
            "check" => [ "grader_fanout", "grader_collect" ],
            "repair_first" => false
          }
        ],
        started_at: 2.minutes.ago,
        finished_at: 1.minute.ago
      )
      fanout = workflow.steps.create!(kind: "grader_fanout", position: 1, state: "succeeded", loop_id: "grade-loop")
      grader = workflow.steps.create!(
        kind: "grader",
        position: 2,
        state: "cancelled",
        loop_id: "grade-loop",
        details: { "name" => "tests", "required" => true }
      )
      collect = workflow.steps.create!(kind: "grader_collect", position: 3, state: "succeeded", loop_id: "grade-loop")
      downstream = workflow.steps.create!(kind: "coverage_analyze", position: 4, state: "failed")
      fanout.update!(next_step: grader)
      grader.update!(next_step: collect, depends_on_ids: [ fanout.id ])
      collect.update!(next_step: downstream, depends_on_ids: [ grader.id ])
      fanout.runs.create!(job: job, trigger_kind: "initial", state: "succeeded")
      collect.runs.create!(job: job, trigger_kind: "initial", state: "succeeded")
      downstream.runs.create!(job: job, trigger_kind: "initial", state: "failed")

      actions = actions_for(job)

      expect(actions[:failed_step]).to include(
        key: "retry_failed_step",
        label: "Operator decision needed",
        step_kind: "grader_fanout"
      )
    end
  end

  describe "when an implementation-shaped step fails with a git_state_corrupt workspace" do
    it "still offers implementation retry and still hides retry-in-place" do
      job = Factories.job_record(user: user, repository: repo, state: "failed")
      _workflow, step = build_failed_workflow(job, failed_step_kind: "implement")
      classify_failure(step, classification: "git_state_corrupt")

      actions = actions_for(job)

      expect(actions[:implementation]).to include(key: "retry_implementation")
      expect(actions[:failed_step]).to be_nil
    end
  end

  {
    "base_refresh_retry" => "base_refresh_rebase",
    "rebase" => "force_push",
    "stack_rebase" => "stack_force_push"
  }.each do |trigger_kind, failed_step_kind|
    it "offers Retry implementation after a failed #{trigger_kind} workflow when its preflight is eligible" do
      job = Factories.job_record(user: user, repository: repo, state: "failed")
      build_failed_workflow(job, trigger_kind: trigger_kind, failed_step_kind: failed_step_kind)

      preflight = RetryJobs::Modes::Implementation.new(job: job).preflight
      actions = actions_for(job)

      expect(preflight).to be_eligible
      expect(actions[:implementation]).to include(
        key: "retry_implementation",
        path: "/api/v1/app/jobs/#{job.id}/retry_implementation"
      )
    end

    it "offers Retry implementation after a cancelled #{trigger_kind} workflow" do
      job = Factories.job_record(user: user, repository: repo, state: "failed")
      Workflow.create!(
        job: job,
        trigger_kind: "initial",
        agent_provider: job.agent_provider,
        state: "succeeded",
        started_at: 4.minutes.ago,
        finished_at: 3.minutes.ago
      )
      Workflow.create!(
        job: job,
        trigger_kind: trigger_kind,
        agent_provider: job.agent_provider,
        state: "cancelled",
        started_at: 2.minutes.ago,
        finished_at: 1.minute.ago
      )

      preflight = RetryJobs::Modes::Implementation.new(job: job).preflight
      expect(preflight).to be_eligible, preflight.message
      expect(actions_for(job)[:implementation]).to include(key: "retry_implementation")
    end
  end

  # Regression: a retry card confirmed after a newer attempt had succeeded
  # still re-ran the old blocked attempt from the base, and its publication
  # then collided with the newer attempt already on the PR branch.
  it "refuses to retry an attempt a newer successful publication superseded" do
    job = Factories.job_record(user: user, repository: repo, state: "failed", pr_number: 77, branch_name: "syrus/direct-77")
    old_attempt = Workflow.create!(job: job, trigger_kind: "initial", agent_provider: job.agent_provider, state: "failed",
      started_at: 3.hours.ago, finished_at: 2.hours.ago)
    Workflow.create!(job: job, trigger_kind: "retry", agent_provider: job.agent_provider, state: "succeeded",
      started_at: 90.minutes.ago, finished_at: 1.hour.ago)

    preflight = RetryJobs::Modes::Implementation.new(job: job, source_workflow_id: old_attempt.id, explicit_operator_intent: true).preflight

    expect(preflight).not_to be_eligible
    expect(preflight.message).to include("newer attempt already succeeded")
  end

  it "stops offering retry of a failed publication once its branch divergence was resolved" do
    job = Factories.job_record(user: user, repository: repo, state: "implemented")
    workflow, _step = build_failed_workflow(job, failed_step_kind: "pr_open")
    expect(actions_for(job)[:failed_step]).to include(key: "retry_failed_step")

    workflow.set_artifact!("branch_divergence_recovery", { "action" => "force_pushed", "at" => Time.current.iso8601 })

    expect(actions_for(job)[:failed_step]).to be_nil
  end

  it "omits implementation retry when its preflight refuses" do
    job = Factories.job_record(user: user, repository: repo, state: "failed")
    build_failed_workflow(job, failed_step_kind: "pr_open")

    preflight = RetryJobs::Modes::Implementation.new(job: job).preflight
    actions = actions_for(job)

    expect(preflight).not_to be_eligible
    expect(actions[:implementation]).to be_nil
    expect(actions).not_to have_key(:implementation_unavailable_reason)
  end

  it "does not offer implementation retry for a landing workflow" do
    job = Factories.job_record(user: user, repository: repo, state: "failed")
    build_failed_workflow(job, trigger_kind: "auto_merge", failed_step_kind: "implement")

    expect(actions_for(job)[:implementation]).to be_nil
  end

  it "agrees with implementation preflight for every workflow trigger kind" do
    Workflow::TriggerKind.values.each do |trigger_kind|
      job = Factories.job_record(user: user, repository: repo, state: "failed")
      build_failed_workflow(job, trigger_kind: trigger_kind, failed_step_kind: "implement")

      preflight = RetryJobs::Modes::Implementation.new(job: job).preflight
      action = actions_for(job)[:implementation]

      expect(action.present?).to eq(preflight.eligible?), "expected agreement for #{trigger_kind}"
    end
  end
end
