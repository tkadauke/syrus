require "rails_helper"

RSpec.describe "RetryJobs modes" do
  def checkpoint_source
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job:, trigger_kind: "initial", state: "failed", finished_at: 1.minute.ago)
    step = workflow.steps.create!(kind: "implement", position: 0, state: "succeeded")
    run = step.runs.create!(job:, user: job.user, trigger_kind: "initial", state: "succeeded")
    ref = RunCheckpoint.remote_ref_for(run)
    revision = stub_repository_content(job.repository, ref:, files: { "implementation" => "complete" })
    stub_repository_content(job.repository, files: {})
    RunCheckpoint.create!(run:, workflow:, step:, job:, user: job.user, repository: job.repository,
      step_kind: step.kind, commit_sha: revision.id, remote_ref: ref, status: "published", published_at: Time.current)
    workflow.steps.create!(kind: "summarize", position: 1, state: "failed")
    workflow
  end

  it "keeps auto smart retry behavior and forces implementation mode to skip checkpoint resume" do
    source = checkpoint_source
    auto = RetryJobs::Modes::Auto.new(job: source.job).execute
    expect(auto.workflow).to have_attributes(trigger_kind: "retry", job: source.job)
    expect(auto.workflow.artifact("checkpoint_resume")).to be(true)
    expect(auto.workflow.artifact("checkpoint_source_workflow_id")).to eq(source.id)

    job = checkpoint_source.job
    implementation = RetryJobs::Modes::Implementation.new(job:).execute
    expect(implementation.workflow).to have_attributes(trigger_kind: "retry", job:)
    expect(implementation.workflow.artifact("checkpoint_resume")).to be_nil
    expect(implementation.workflow.artifacts).to include(
      RebaseTarget::BASE_BRANCH_ARTIFACT => job.effective_base_branch,
      "skip_existing_branch_checkout" => true,
      "implementation_retry" => true,
      "retry_requested_mode" => "implementation"
    )
  end

  it "executes failed_step against the selected failed Workflow" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")
    step = workflow.steps.create!(kind: "implement", position: 1, state: "failed")
    step.runs.create!(job:, trigger_kind: "initial", state: "failed", agent_provider: job.agent_provider)

    result = RetryJobs::Modes::FailedStep.new(job:, source_workflow_id: workflow.id).execute

    expect(result).to be_success
    expect(result.run).to have_attributes(step:, workflow:)
    expect(result.run.parent_session_id).not_to eq(Steps::Base::DISABLE_AGENT_RESUME)
  end

  it "executes a declared fresh-session recovery without resuming provider state" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")
    step = workflow.steps.create!(kind: "implement", state: "failed", position: 1)
    run = step.runs.create!(job:, trigger_kind: "initial", state: "failed")
    run.create_run_failure_classification!(classification: "timeout", retryable: true,
      confidence: 1.0, classified_at: Time.current)
    mode = RetryJobs::Modes::FailedStep.new(job:, source_workflow_id: workflow.id,
      recovery_action: "retry_fresh_session")
    result = mode.execute
    expect(result).to be_success
    expect(result.run).to have_attributes(step:, workflow:, parent_session_id: Steps::Base::DISABLE_AGENT_RESUME)
  end

  def failed_grade_loop
    job = Factories.job_record(state: "failed")
    template = [ {
      "type" => "retry_until", "max_iterations" => 2, "repair" => [ "implement" ],
      "check" => [ "grader_fanout", "grader_collect" ], "repair_first" => false
    } ]
    workflow = Workflow.create!(job:, trigger_kind: "initial", state: "failed", chain_template: template)
    target = workflow.steps.create!(kind: "grader_fanout", state: "failed", position: 1, iteration: 2, loop_id: "old-loop")
    workflow.steps.create!(kind: "grader_collect", state: "cancelled", position: 2, iteration: target.iteration, loop_id: target.loop_id)
    target.runs.create!(job:, trigger_kind: "initial", state: "failed")
    target
  end

  it "restarts the grade loop when the plan requests a fresh loop" do
    target = failed_grade_loop
    workflow = target.workflow
    job = workflow.job
    plan = Recovery::Plan::Result.new(
      kind: "loop_exhausted", headline: "Restart", recommended_action: "restart_grade_loop",
      mode: "failed_step", explanation: "Restart the loop", guidance: :none, declaration: nil, shape: nil, declared: true,
      workflow:, run: nil, step: target, problem_code: "loop_exhausted_after_grader_failure")

    result = RetryJobs::Modes::FailedStep.new(job:, source_workflow_id: workflow.id).execute(plan:)

    expect(result).to be_success
    expect(result.step).to have_attributes(kind: "grader_fanout", iteration: 1, workflow:)
    expect(result.step.loop_id).to be_present
    expect(result.step.loop_id).not_to eq(target.loop_id)
    expect(result.step.details).to include("restarted_from_loop_id" => target.loop_id)
    expect(result.run).to have_attributes(step: result.step, parent_session_id: Steps::Base::DISABLE_AGENT_RESUME)
  end

  it "reruns the existing grade loop iteration when the plan preserves it" do
    target = failed_grade_loop
    workflow = target.workflow
    job = workflow.job
    plan = Recovery::Plan::Result.new(
      kind: "planned_recovery", headline: "Recover", recommended_action: "rerun_unchanged",
      mode: "failed_step", explanation: "Retry this iteration", guidance: :none, declaration: nil, shape: nil, declared: true,
      workflow:, run: nil, step: target, problem_code: "timeout")

    result = RetryJobs::Modes::FailedStep.new(job:, source_workflow_id: workflow.id).execute(plan:)

    expect(result).to be_success
    expect(result.run.reload.step).to have_attributes(id: target.id, loop_id: "old-loop", iteration: 2)
    expect(workflow.steps.find_by!(kind: "grader_collect", loop_id: "old-loop")).to be_queued
  end

  %w[rerun_unchanged rebuild_unit run_branch].each do |action|
    it "executes #{action} at the plan's target despite a later failure" do
      job = Factories.job_record(state: "failed")
      workflow = Workflow.create!(job:, trigger_kind: "initial", state: "failed")
      target = workflow.steps.create!(kind: "stack_base_agent_rebase", state: "failed", position: 1)
      plan = Recovery::Plan::Result.new(
        kind: "planned_recovery", headline: "Recover", recommended_action: action,
        mode: "failed_step", explanation: "Follow the plan", guidance: :none, declaration: nil, shape: nil, declared: true,
        workflow:, run: nil, step: target, problem_code: "timeout")
      target.runs.create!(job:, trigger_kind: "initial", state: "failed")
      later = workflow.steps.create!(kind: "implement", state: "failed", position: 2)
      later.runs.create!(job:, trigger_kind: "initial", state: "failed")
      expect(RetryFailedStepEnqueuer.failed_step_for(workflow)).to eq(later)

      result = RetryJobs::Modes::FailedStep.new(job:, source_workflow_id: workflow.id).execute(plan:)

      expect(result).to be_success
      expect(result.run).to have_attributes(step: target, workflow:, parent_session_id: Steps::Base::DISABLE_AGENT_RESUME)
      expect(later.reload).to be_failed
    end
  end

  it "selects an available alternate provider when the plan recovers a content refusal" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job:, trigger_kind: "initial", state: "failed", agent_provider: "claude")
    target = workflow.steps.create!(kind: "implement", state: "failed", position: 1)
    run = target.runs.create!(job:, trigger_kind: "initial", state: "failed", agent_provider: "claude")
    plan = Recovery::Plan::Result.new(
      kind: "provider_content_refused", headline: "Retry", recommended_action: "retry_fresh_session",
      mode: "failed_step", explanation: "Try another provider", guidance: :none, declaration: nil, shape: nil, declared: true,
      workflow:, run:, step: target,
      problem_code: ProviderContentRefusal::CLASSIFICATION)
    candidate = Struct.new(:provider).new("codex")
    allow(ProviderRouting::Resolver).to receive(:call).and_call_original
    allow(ProviderRouting::Resolver).to receive(:call).with(job:, task_key: "retry").and_return([ candidate ])
    allow(App::ProviderAvailability).to receive(:for_user).and_call_original
    allow(App::ProviderAvailability).to receive(:for_user).with(job.user, "codex").and_return(nil)

    result = RetryJobs::Modes::FailedStep.new(job:, source_workflow_id: workflow.id).execute(plan:)

    expect(result).to be_success
    expect(result.run).to have_attributes(step: target, workflow:, agent_provider: "codex", parent_session_id: Steps::Base::DISABLE_AGENT_RESUME)
  end

  it "executes refresh_base with the selected checkpoint source and audit reason" do
    source = checkpoint_source
    mode = RetryJobs::Modes::RefreshBase.new(job: source.job, source_workflow_id: source.id,
      reason: "Emergency fix landed")
    result = mode.execute

    expect(result).to be_success
    expect(result.workflow.artifacts).to include(
      "checkpoint_source_workflow_id" => source.id, "base_refresh_reason" => "Emergency fix landed"
    )
  end
end
