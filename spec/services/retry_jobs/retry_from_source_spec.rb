require "rails_helper"

RSpec.describe RetryJobs::Modes::RetryFromSource do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:job) { Factories.job_record(user:, repository:, state: "failed") }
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

  it "reopens a cleaned attempt at its failed step with a typed warning in the agent prompt" do
    snapshot
    expect(mode.preflight).to be_eligible
    expect { @result = mode.execute }.to change(Run, :count).by(1).and change(Workflow, :count).by(0)
    expect(@result.run).to have_attributes(step_id: step.id, parent_session_id: Steps::Base::DISABLE_AGENT_RESUME)
    expect(workflow.reload).to be_running
    expect(workflow.artifact("pending_source_retry")).to include("sha" => sha, "source" => "source_snapshot")
    warning = workflow.workflow_warnings.sole
    expect(warning).to have_attributes(kind: "retry_from_source", step_id: step.id)
    expect(warning.evidence.fetch("lost")).to include("uncommitted_changes")
    expect(AgentEnvironmentSnapshot.for_run(@result.run, workspace_path: nil)).to include("source_snapshot", sha, "uncommitted changes")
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

  %w[git_state_corrupt workspace_lost workspace_recovery_failed workspace_checkout_invalid timeout].each do |code|
    it "accepts structured #{code} without a cleanup timestamp" do
      workflow.update!(cleaned_up_at: nil)
      step.update!(details: { "failure_code" => code })
      snapshot
      expect(mode.preflight).to be_eligible
      expect(mode.execute).to be_success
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
