require "rails_helper"

RSpec.describe "RetryJobs modes" do
  it "keeps auto smart retry behavior and forces implementation mode to skip checkpoint resume" do
    job = Factories.job_record
    auto_result = RetryWorkflowEnqueuer::Result.new(workflow: instance_double(Workflow), error: nil, circuit: nil)
    implementation_result = RetryWorkflowEnqueuer::Result.new(workflow: instance_double(Workflow), error: nil, circuit: nil)

    allow(RetryWorkflowEnqueuer).to receive(:call).with(job: job).and_return(auto_result)
    allow(RetryWorkflowEnqueuer).to receive(:call)
      .with(job: job, agent_provider: nil, provider_validation: :retry_alternate, resume_checkpoint: false, retry_kind: "retry", artifacts: {
        RebaseTarget::BASE_BRANCH_ARTIFACT => job.effective_base_branch,
        "skip_existing_branch_checkout" => true,
        "implementation_retry" => true,
        "retry_requested_mode" => "implementation"
      })
      .and_return(implementation_result)

    plan = instance_double(Recovery::Plan::Result)
    expect(RetryJobs::Modes::Auto.new(job: job).execute(plan:)).to eq(auto_result)
    expect(RetryJobs::Modes::Implementation.new(job: job).execute(plan:)).to eq(implementation_result)
  end

  it "executes failed_step against the selected failed Workflow" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")
    result = RetryFailedStepEnqueuer::Result.new(run: instance_double(Run), workflow: workflow,
      step: instance_double(Step), error: nil)
    allow(RetryFailedStepEnqueuer).to receive(:call).with(
      workflow:, availability_operation: :retry_step, failed_step: nil, disable_session_resume: false, restart_grade_loop: false
    ).and_return(result)

    expect(RetryJobs::Modes::FailedStep.new(job: job, source_workflow_id: workflow.id).execute).to eq(result)
  end

  it "executes a declared fresh-session recovery without resuming provider state" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")
    step = workflow.steps.create!(kind: "implement", state: "failed", position: 1)
    run = step.runs.create!(job:, trigger_kind: "initial", state: "failed")
    run.create_run_failure_classification!(classification: "timeout", retryable: true,
      confidence: 1.0, classified_at: Time.current)
    result = RetryFailedStepEnqueuer::Result.new(run: instance_double(Run), workflow: workflow,
      step: instance_double(Step), error: nil)
    allow(RetryFailedStepEnqueuer).to receive(:call)
      .with(workflow:, availability_operation: :retry_step, failed_step: step, disable_session_resume: true, restart_grade_loop: false).and_return(result)

    mode = RetryJobs::Modes::FailedStep.new(job:, source_workflow_id: workflow.id,
      recovery_action: "retry_fresh_session")
    expect(mode.execute).to eq(result)
  end

  it "executes the plan's target and loop flags instead of inferring them from the UI action" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job:, trigger_kind: "initial", state: "failed")
    target = workflow.steps.create!(kind: "grader_fanout", state: "failed", position: 1)
    plan = instance_double(Recovery::Plan::Result,
      kind: "loop_exhausted", headline: "Restart", recommended_action: "restart_grade_loop",
      mode: "failed_step", explanation: "Restart the loop", guidance: :none, evidence: {},
      operator_only?: false,
      step: target, disable_session_resume?: true, restart_grade_loop?: true, problem_code: "loop_exhausted_after_grader_failure")
    result = RetryFailedStepEnqueuer::Result.new(run: instance_double(Run), workflow:, step: target, error: nil)
    allow(RetryFailedStepEnqueuer).to receive(:call).with(
      workflow:, availability_operation: :retry_step, failed_step: target, disable_session_resume: true, restart_grade_loop: true
    ).and_return(result)

    mode = RetryJobs::Modes::FailedStep.new(job:, source_workflow_id: workflow.id)

    expect(mode.execute(plan:)).to eq(result)
  end

  %w[rerun_unchanged rebuild_unit run_branch].each do |action|
    it "executes #{action} at the plan's target without restarting the grade loop" do
      job = Factories.job_record(state: "failed")
      workflow = Workflow.create!(job:, trigger_kind: "initial", state: "failed")
      target = workflow.steps.create!(kind: "stack_base_agent_rebase", state: "failed", position: 1)
      plan = instance_double(Recovery::Plan::Result,
        kind: "planned_recovery", headline: "Recover", recommended_action: action,
        mode: "failed_step", explanation: "Follow the plan", guidance: :none, evidence: {},
        operator_only?: false,
        step: target, disable_session_resume?: true, restart_grade_loop?: false, problem_code: "timeout")
      result = RetryFailedStepEnqueuer::Result.new(run: instance_double(Run), workflow:, step: target, error: nil)
      allow(RetryFailedStepEnqueuer).to receive(:call).with(
        workflow:, availability_operation: :retry_step, failed_step: target, disable_session_resume: true, restart_grade_loop: false
      ).and_return(result)

      expect(RetryJobs::Modes::FailedStep.new(job:, source_workflow_id: workflow.id).execute(plan:)).to eq(result)
    end
  end

  it "selects an available alternate provider when the plan recovers a content refusal" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job:, trigger_kind: "initial", state: "failed", agent_provider: "claude")
    target = workflow.steps.create!(kind: "implement", state: "failed", position: 1)
    run = target.runs.create!(job:, trigger_kind: "initial", state: "failed", agent_provider: "claude")
    plan = instance_double(Recovery::Plan::Result,
      kind: "provider_content_refused", headline: "Retry", recommended_action: "retry_fresh_session",
      mode: "failed_step", explanation: "Try another provider", guidance: :none, evidence: {},
      operator_only?: false,
      workflow:, run:, step: target, disable_session_resume?: true, restart_grade_loop?: false,
      problem_code: ProviderContentRefusal::CLASSIFICATION)
    candidate = Struct.new(:provider).new("codex")
    allow(ProviderRouting::Resolver).to receive(:call).with(job:, task_key: "retry").and_return([ candidate ])
    allow(App::ProviderAvailability).to receive(:for_user).with(job.user, "codex").and_return(nil)
    result = RetryFailedStepEnqueuer::Result.new(run:, workflow:, step: target, error: nil)
    allow(RetryFailedStepEnqueuer).to receive(:call).with(
      workflow:, availability_operation: :retry_step, failed_step: target, disable_session_resume: true, restart_grade_loop: false,
      agent_provider: "codex"
    ).and_return(result)

    expect(RetryJobs::Modes::FailedStep.new(job:, source_workflow_id: workflow.id).execute(plan:)).to eq(result)
  end

  it "executes refresh_base with the selected checkpoint source and audit reason" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")
    result = BaseRefreshRetryEnqueuer::Result.new(workflow: instance_double(Workflow), checkpoint: nil,
      error: nil, launch_result: nil)
    allow(BaseRefreshRetryEnqueuer).to receive(:call)
      .with(job: job, source_workflow: workflow, reason: "Emergency fix landed")
      .and_return(result)

    mode = RetryJobs::Modes::RefreshBase.new(job: job, source_workflow_id: workflow.id,
      reason: "Emergency fix landed")
    expect(mode.execute(plan: instance_double(Recovery::Plan::Result))).to eq(result)
  end
end
