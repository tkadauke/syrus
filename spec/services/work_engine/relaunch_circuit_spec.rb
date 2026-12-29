require "rails_helper"

RSpec.describe WorkEngine::RelaunchCircuit do
  let(:job) { Factories.job_record(agent_provider: "claude", state: "failed") }

  def fail_run(kind, step_kind, code, provider: "claude")
    workflow = Workflow.create!(job:, trigger_kind: kind, state: "failed", agent_provider: provider)
    step = Step.create!(workflow:, kind: step_kind, state: "failed", position: 1)
    run = Run.create!(job:, step:, trigger_kind: kind, state: "failed", agent_provider: provider)
    run.create_run_failure_classification!(classification: code, retryable: true, provenance: "structured", classified_at: Time.current,
      reason: "request #{run.id} failed")
    run
  end

  def plan_for(run)
    WorkEngine::Reconciler.call(source: "spec", run_id: run.id).repair_plans.find do |plan|
      plan.issue_kind == "retryable_run_failure"
    end
  end

  it "stops auto-merge after the quota rung even when provider and failure details change" do
    first = fail_run("auto_merge", "auto_merge", "provider_usage_limit")
    expect(described_class.new(first.workflow, "provider_usage_limit")).not_to be_open
    last = fail_run("auto_merge", "auto_merge", "provider_usage_limit", provider: "codex")
    expect(described_class.open?(job, kinds: WorkDefinitions.landing_workflow_kinds)).to be(true)
    expect(described_class.new(last.workflow, "provider_auth_expired")).not_to be_open
    processor = LandingQueueProcessor.new
    allow(processor).to receive(:landing_approval_satisfied?).and_return(true)
    expect(processor.send(:blockage_for, job)[:blocked_reason]).to eq(key: "landing_repair_exhausted")
  end

  it "stops automatic rebases after a failed handoff recovery without charging another definition" do
    fail_run("auto_merge", "force_push", "handoff_fix_missing")
    first = fail_run("rebase", "force_push", "handoff_fix_missing")
    expect(described_class.new(first.workflow, "handoff_fix_missing")).not_to be_open
    fail_run("rebase", "force_push", "handoff_fix_missing")
    expect(RebaseAttemptGuard.cap_reached?(job)).to be(true)
    Workflow.create!(job:, trigger_kind: "rebase", state: "succeeded")
    expect(described_class.open?(job, kinds: [ "rebase" ])).to be(false)
  end

  it "shares a landing fix's preserved relaunch with the next queue and reconciler decision" do
    run = fail_run("merge_train", "landing_fix", "required_commit_unavailable")
    attempt = AutoRetryAttempt.create!(job:, workflow: run.workflow, run:, agent_provider: "claude",
      failure_classification: "required_commit_unavailable", retry_kind: "preserved_merge_train",
      attempt_number: 1, scheduled_at: Time.current, performed_at: Time.current)
    expect(described_class.open?(job, kinds: WorkDefinitions.landing_workflow_kinds)).to be(true)
    replacement = fail_run("merge_train", "landing_fix", attempt.failure_classification, provider: "codex")
    expect(described_class.new(replacement.workflow, attempt.failure_classification).used).to eq(1)
    expect(plan_for(replacement).preconditions).to include("operator_rung" => "rebuild_train")
  end

  it "does not replay a fresh session when the resume rung was unavailable" do
    run = fail_run("initial", "implement", "provider_transient")
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(run.workflow)).and_return(true)
    plan = plan_for(run)
    expect(plan.preconditions).to include("operation" => "retry_step", "rung_index" => 1)
    AutoRetryAttempt.create!(job:, workflow: run.workflow, run:, agent_provider: "claude",
      failure_classification: "provider_transient", retry_kind: "fresh_session",
      attempt_number: 1, scheduled_at: Time.current, skipped_reason: "rejected")
    expect(described_class.new(run.workflow, "provider_transient").used).to eq(2)
    expect(plan_for(run).preconditions["rung_index"]).to be >= 2
  end

  it "selects a routed alternate once and then requires an operator to recheck credentials" do
    run = fail_run("initial", "implement", "provider_auth_expired")
    run.run_failure_classification.update!(retryable: false)
    candidate = ProviderRouting::Resolver::Candidate.new(provider: "codex", model: nil, effort_level: nil)
    allow(ProviderRouting::Resolver).to receive(:call).and_return([ candidate ])
    allow(App::ProviderAvailability).to receive(:for_user).and_return({ open: false })
    result = WorkEngine::Reconciler.call(source: "spec", run_id: run.id, execute_repairs: true)
    expect(result.repair_plans.map(&:action)).to include("switch_provider")
    attempt = run.workflow.auto_retry_attempts.sole
    expect(attempt).to have_attributes(agent_provider: "codex", retry_kind: "switch_provider")
    attempt.skip!("alternate unavailable", reason_code: "repair_unavailable")
    again = WorkEngine::Reconciler.call(source: "spec", run_id: run.id, execute_repairs: true)
    expect(again.repair_plans.map(&:preconditions)).to include(hash_including("operator_rung" => "recheck_external"))
    expect(run.workflow.auto_retry_attempts.count).to eq(1)
  end

  it "charges a refused train rebuild once per variant and stops at member ejection" do
    run = fail_run("merge_train", "merge_train_build", "merge_train_rebuild_required")
    run.run_failure_classification.update!(retryable: false)
    # The train is gone by execution time, so no replacement Workflow starts.
    2.times do |index|
      result = WorkEngine::Reconciler.call(source: "spec", run_id: run.id, execute_repairs: true)
      expect(result.repair_plans.map(&:preconditions)).to include(hash_including("operation" => "rebuild_train", "rung_index" => index))
      attempt = run.workflow.auto_retry_attempts.pending.sole
      expect(attempt.retry_kind).to eq("rebuild_train")
      AutoRetryJob.perform_now(attempt.id)
      expect(attempt.reload.skipped_reason).to be_present
    end
    result = WorkEngine::Reconciler.call(source: "spec", run_id: run.id, execute_repairs: true)
    expect(result.repair_plans.map(&:preconditions)).to include(hash_including("operator_rung" => "eject_member"))
    expect(job.auto_retry_attempts.count).to eq(2)
  end

  it "pre-checks a recovered step before recording an attempt" do
    run = fail_run("initial", "implement", "timeout")
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(run.workflow)).and_return(true)
    plan = plan_for(run)
    expect(plan.auto_executable).to be(true)
    run.step.update_columns(state: "succeeded")
    expect do
      2.times { WorkEngine::RepairExecutor::Policies::Base.for(plan.action).new(plan:, now: Time.current).execute }
    end.not_to change(AutoRetryAttempt, :count)
  end

  it "surfaces the operator only after automatic repair and skips repeated scheduling" do
    run = fail_run("initial", "implement", "timeout")
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(run.workflow)).and_return(true)
    plan = plan_for(run)
    expect(plan.auto_executable).to be(true)
    expect(plan.preconditions).not_to have_key("operator_rung")
    execute = -> { WorkEngine::RepairExecutor::Policies::Base.for(plan.action).new(plan:, now: Time.current).execute }
    expect(execute.call).to have_attributes(status: "applied")
    expect { execute.call }.not_to change(AutoRetryAttempt, :count)
    job.auto_retry_attempts.last.skip!("source refused", reason_code: "source_unavailable")
    availability = instance_double(Repairs::Availability)
    allow(Repairs::Availability).to receive(:new).and_return(availability)
    entry = Repairs::Availability::Entry.new("retry_from_source", "available", nil, nil)
    allow(availability).to receive(:retry_from_source).and_return(entry)
    second = plan_for(run)
    expect(second.preconditions).to include("operation" => "retry_from_source", "rung_index" => 1)
    expect(second.preconditions).not_to have_key("operator_rung")
    expect { WorkEngine::RepairExecutor::Policies::RetryFromSource.new(plan: second, now: Time.current).execute }
      .to change(AutoRetryAttempt, :count).by(1)
    job.auto_retry_attempts.last.skip!("source refused", reason_code: "source_unavailable")
    expect(plan_for(run).preconditions).to include("operator_rung" => "new_attempt")
    expect { execute.call }.not_to change(AutoRetryAttempt, :count)
  end
end
