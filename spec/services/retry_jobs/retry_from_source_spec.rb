require "rails_helper"

RSpec.describe RetryJobs::Modes::RetryFromSource do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user:) }
  let_it_be(:job) { Factories.job_record(user:, repository:, state: "failed") }
  let(:workflow) do
    Workflow.create!(job:, trigger_kind: "initial", agent_provider: job.agent_provider, state: "failed",
      started_at: 2.minutes.ago, finished_at: 1.minute.ago, cleaned_up_at: Time.current)
  end
  let(:step) { workflow.steps.create!(kind: "implement", position: 2, state: "failed") }
  let!(:run) { step.runs.create!(job:, trigger_kind: "initial", agent_provider: job.agent_provider, state: "failed") }
  let(:sha) { "a" * 40 }
  let(:refs) { {} }
  let(:mode) { described_class.new(job:, source_workflow_id: workflow.id) }

  before do
    allow_any_instance_of(WorkflowWorkspaceRecovery).to receive(:remote_sha) { |_, ref| refs[ref] }
  end

  def snapshot
    ref = "refs/syrus/snapshots/test"
    refs[ref] = sha
    WorkflowSourceSnapshots.record!(workflow:, creator_step: step, source_ref: ref, source_sha: sha, tree_sha: "b" * 40)
  end

  it "only restores the required commit and dispatches the verified source rung" do
    snapshot
    workflow.update_columns(cleaned_up_at: nil)
    verdict = run.create_run_failure_classification!(classification: "required_commit_unavailable",
      retryable: false, provenance: "structured", classified_at: Time.current, problem_evidence: { expected_sha: "c" * 40 })
    expect(Repairs::Availability.new(job, workflow:).retry_from_source).not_to be_available
    verdict.update!(problem_evidence: { expected_sha: sha })
    expect(Repairs::Availability.new(job, workflow:).retry_from_source).to be_available

    result = WorkEngine::Reconciler.call(source: "spec", run_id: run.id, execute_repairs: true)
    expect(result.issues.find { |issue| issue.kind == "nonretryable_semantic_git_failure" }).to have_attributes(
      safe_to_auto_repair: true, recommended_repair_action: "retry_from_source")
    expect(result.repair_plans.map(&:action)).to include("retry_from_source")
    expect(result.repair_executions.find { |e| e.action == "retry_from_source" }.status).to eq("applied"), result.repair_executions.inspect
    attempt = job.auto_retry_attempts.sole
    expect(attempt.retry_kind).to eq("retry_from_source")
    waiting = WorkEngine::Reconciler.call(source: "spec", run_id: run.id)
    expect(waiting.issues.map(&:recommended_repair_action)).to include("wait_for_repair")
    expect { AutoRetryJob.perform_now(attempt.id) }.to change(Run, :count).by(1)
    expect(workflow.reload.artifact("pending_source_retry")).to include("sha" => sha)
    expect(attempt.reload.performed_at).to be_present
  end

  it "reopens a cleaned attempt at its failed step with a typed warning in the agent prompt" do
    snapshot
    expect(mode.preflight).to be_eligible
    expect { @result = mode.execute }.to change(Run, :count).by(1).and change(Workflow, :count).by(0)
    expect(@result.run).to have_attributes(step_id: step.id, parent_session_id: Steps::Base::DISABLE_AGENT_RESUME)
    expect(workflow.reload).to be_running
    expect(workflow.artifact("pending_source_retry")).to include("sha" => sha, "source" => "source_snapshot")
    warning = workflow.workflow_warnings.sole
    expect(warning).to have_attributes(kind: "retry_from_source", step_id: step.id)
    expect(warning.evidence.fetch("excluded_from_checkout")).to include("uncommitted_changes")
    expect(AgentEnvironmentSnapshot.for_run(@result.run, workspace_path: nil)).to include("source_snapshot", sha, "uncommitted changes")
  end

  it "rejects a collect redirected to an immutable grader even when a checkpoint resolves" do
    allow(Feature).to receive(:distributed_workflow_dag_enabled?).and_return(true)
    unavailable = snapshot
    refs.clear
    step.update!(kind: "grader", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
      details: { "source_snapshot_id" => unavailable.id, "name" => "tests", "required" => true })
    collect = workflow.steps.create!(kind: "grader_collect", position: 3, state: "failed",
      details: { Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true })
    collect.runs.create!(job:, trigger_kind: "initial", state: "failed")
    ref = RunCheckpoint.remote_ref_for(run)
    refs[ref] = sha
    RunCheckpoint.create!(run:, workflow:, step:, job:, repository:, user:, step_kind: step.kind,
      commit_sha: sha, remote_ref: ref, status: "published", published_at: Time.current)
    expect(WorkflowWorkspaceRecovery.new(workflow:).retry_point.source).to eq("run_checkpoint")
    expect(RetryFailedStepEnqueuer.resumable?(workflow:, failed_step: collect)).to be(true)
    expect(RetryFailedStepEnqueuer.resumable?(workflow:, failed_step: collect, from_source: true)).to be(false)
    expect(mode.preflight).not_to be_eligible
    expect(mode.execute).to have_attributes(reason_code: "source_requires_workspace")
    expect(workflow.reload.artifact("pending_source_retry")).to be_nil
    expect(workflow.workflow_warnings).to be_empty
  end

  it "rechecks the plan target when it differs from the step used for availability" do
    snapshot
    allow(Feature).to receive(:distributed_workflow_dag_enabled?).and_return(true)
    grader = workflow.steps.create!(kind: "grader", position: 1, state: "failed",
      placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT)
    expect(mode.preflight).to be_eligible
    result = RetryFailedStepEnqueuer.call(workflow:, failed_step: grader, availability_operation: :retry_from_source)
    expect(result.reason_code).to eq("source_requires_workspace")
    expect(workflow.reload).to be_failed
    expect(workflow.artifact("pending_source_retry")).to be_nil
    expect(workflow.workflow_warnings).to be_empty
  end

  it "rolls back the pin and warning if reopening fails" do
    snapshot
    allow_any_instance_of(Workflow).to receive(:reopen!).and_raise(ActiveRecord::RecordInvalid)
    expect { mode.execute }.to raise_error(ActiveRecord::RecordInvalid)
    expect(workflow.reload.artifact("pending_source_retry")).to be_nil
    expect(workflow.workflow_warnings).to be_empty
    expect(workflow).to be_failed
  end

  it "uses the latest attempt without operator context and refuses an explicitly stale id" do
    snapshot
    old = workflow.id
    newer = Workflow.create!(job:, trigger_kind: "retry", state: "failed", cleaned_up_at: Time.current)
    newer_step = newer.steps.create!(kind: "implement", position: 1, state: "failed")
    newer_step.runs.create!(job:, trigger_kind: "retry", state: "failed")
    WorkflowSourceSnapshots.record!(workflow: newer, creator_step: newer_step, source_ref: refs.keys.first,
      source_sha: sha, tree_sha: "b" * 40)
    expect(described_class.new(job:, source_workflow_id: old).execute.reason_code).to eq("not_latest_workflow")
    expect(described_class.new(job:).execute.run.step).to eq(newer_step)
  end

  it "accepts a published checkpoint for the newest mutation and rejects a stale snapshot" do
    snapshot
    prior = workflow.steps.create!(kind: "implement", position: 1, state: "succeeded")
    head = "c" * 40
    mutation = prior.runs.create!(job:, state: "succeeded", head_sha: head, trigger_kind: "initial", agent_provider: job.agent_provider)
    expect(mode.preflight).not_to be_eligible
    ref = RunCheckpoint.remote_ref_for(mutation)
    refs[ref] = head
    RunCheckpoint.create!(run: mutation, workflow:, step: prior, job:, repository:, user:, step_kind: prior.kind,
      commit_sha: head, remote_ref: ref, status: "published", published_at: Time.current)
    expect(mode.execute).to be_success
    expect(workflow.reload.artifact("pending_source_retry")).to include("sha" => head, "source" => "run_checkpoint")
  end

  it "only uses the Job branch when it holds the exact successful mutation" do
    job.update!(branch_name: "work")
    prior = workflow.steps.create!(kind: "implement", position: 1, state: "succeeded")
    prior.runs.create!(job:, state: "succeeded", head_sha: sha, trigger_kind: "initial", agent_provider: job.agent_provider)
    refs["refs/heads/work"] = "d" * 40
    expect(mode.preflight).not_to be_eligible
    refs["refs/heads/work"] = sha
    expect(mode.execute).to be_success
    expect(workflow.reload.artifact("pending_source_retry")).to include("source" => "durable_branch", "sha" => sha)
  end

  it "rejects superseded attempts and explicit remediation vetoes even with a matching source" do
    snapshot
    step.update!(details: { "remediation" => "restart_workflow", "failure_code" => "workspace_lost" })
    expect(mode.preflight).not_to be_eligible
    step.update!(details: {})
    expect(mode.preflight).to be_eligible
    Workflow.create!(job:, trigger_kind: "retry", state: "failed")
    expect(mode.execute).to have_attributes(reason_code: "not_latest_workflow")
    expect(workflow.reload.artifact("pending_source_retry")).to be_nil
  end

  it "rechecks the recorded PR head under lock and refuses a moving ref" do
    job.update!(pr_number: 12, mergeability_head_sha: sha)
    refs["refs/pull/12/head"] = sha
    expect(mode.preflight).to be_eligible
    refs["refs/pull/12/head"] = "b" * 40
    expect(mode.execute).to have_attributes(reason_code: "source_unavailable")
    expect(workflow.reload).to be_failed
    expect(workflow.workflow_warnings).to be_empty
    refs["refs/pull/12/head"] = sha
    expect(mode.execute).to be_success
    expect(workflow.reload.artifact("pending_source_retry")).to include("source" => "pr_head", "sha" => sha)
  end

  %w[git_state_corrupt workspace_lost workspace_recovery_failed workspace_checkout_invalid].each do |code|
    it "accepts structured #{code} without a cleanup timestamp" do
      workflow.update!(cleaned_up_at: nil)
      step.update!(details: { "failure_code" => code })
      snapshot
      expect(mode.preflight).to be_eligible
      expect(mode.execute).to be_success
    end
  end

  %w[timeout worker_died worker_died_under_resource_pressure].each do |code|
    it "requires workspace evidence beyond #{code} and rechecks the holder under lock" do
      workflow.update!(cleaned_up_at: nil, worker_storage_key: "shared")
      step.update!(details: { "failure_code" => code })
      snapshot
      allow(InstanceVersion).to receive(:worker_queue_live?).and_return(false)
      expect(mode.preflight).to be_eligible

      allow(InstanceVersion).to receive(:worker_queue_live?).and_return(true)
      expect(Repairs::Availability.new(job, workflow:).retry_from_source).to be_hidden
      expect(mode.execute).to have_attributes(reason_code: "not_applicable")
      expect(workflow.reload).to be_failed
      expect(workflow.artifact("pending_source_retry")).to be_nil
      expect(workflow.workflow_warnings).to be_empty
      expect(RetryJobs::Modes::FailedStep.new(job:).preflight).to be_eligible
    end
  end

  it "drops dead storage affinity and provider resume for ordinary step retry" do
    workflow.update!(cleaned_up_at: nil, worker_hostname: "gone", worker_storage_key: "dead")
    allow(InstanceVersion).to receive(:worker_queue_live?).and_return(false)
    result = RetryJobs::Modes::FailedStep.new(job:).execute
    expect(result.run).to have_attributes(parent_session_id: Steps::Base::DISABLE_AGENT_RESUME)
    expect(workflow.reload).to have_attributes(worker_hostname: nil, worker_storage_key: nil, last_workspace_storage_key: "dead")
  end
end
