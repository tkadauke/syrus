require "rails_helper"

RSpec.describe ManualAgenticRun::Enqueuer do
  let(:operator) { Factories.user }
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:job) do
    Factories.job_record(
      user: user,
      repository: repository,
      state: "implemented",
      branch_name: "syrus/direct-61",
      pr_number: 2561
    )
  end

  it "starts an audited manual agentic workflow on the current PR branch" do
    allow(WorkUnits::Launcher).to receive(:start!).and_call_original

    result = described_class.call(
      user: operator,
      job: job,
      base: "current_pr_branch",
      instructions: "Inspect the failing rspec check and update only tests.",
      reason: "Operator requested focused repair.",
      push: true
    )

    expect(result.workflow).to have_attributes(job: job, trigger_kind: "manual_agentic_run")
    expect(RecoveryIntervention.find_by!(resulting_run: result.run)).to have_attributes(
      action: "manual_agentic_run", actor_type: "operator", actor_id: operator.id, job: job, resulting_workflow: result.workflow
    )
    expect(result.workflow.artifact("manual_agentic_run_base")).to eq("current_pr_branch")
    expect(result.workflow.artifact("manual_agentic_run_push")).to be(true)
    expect(result.workflow.artifact("manual_agentic_run_instructions")).to eq("Inspect the failing rspec check and update only tests.")
    expect(result.workflow.steps.pluck(:kind)).to include("prepare", "manual_agentic_run", "grader_fanout", "grader_collect", "summarize_amend", "push")
    expect(result.workflow.work_unit).to be_present
    expect(WorkUnits::Launcher).to have_received(:start!).with(result.workflow)
  end

  it "launches GitHub access through the dedicated repair WorkUnit and role" do
    # Test uses a single database without live Solid Queue workers.
    allow_any_instance_of(RunQueueResolver).to receive(:live_worker_payloads).and_return([ {
      hostname: "broker", capability_diagnostics: {}, queues: [ "runs_gh_broker" ], capabilities: { "os" => [ "linux" ], "toolchain" => [ "gh_broker" ] }
    } ])
    waiting = attach_work_unit(Workflow.create!(job:, trigger_kind: "initial", agent_provider: "claude"))
    # No failed Step remains to retry on this ladder.
    Workflow.create!(job:, trigger_kind: "initial", state: "failed", problem_code: "base_moved")
    extra = [ "repository:#{repository.id}", "landing:#{repository.id}:1" ]
    extra.each { |key| waiting.work_unit_locks.create!(lock_key: key) }

    result = described_class.call(user: operator, job: job, base: "current_pr_branch", instructions: "Inspect the branch.",
      reason: "Check remote state.", github_access: true, publication_target: ManualAgenticRun.publication_target(job), expected_outcomes: { remote_branch: { name: job.branch_name, sha: "local_head" } })
    workflow = result.workflow
    expect(workflow.trigger_kind).to eq("break_glass_repair")
    expect(workflow.artifact("break_glass_state_mutations")).to be(false)
    expect(workflow.artifact("break_glass_publication_target")).to eq(ManualAgenticRun.publication_target(job))
    expect(RecoveryIntervention.find_by!(resulting_run: result.run)).to have_attributes(
      action: "break_glass", actor_type: "operator", actor_id: operator.id, job: job, resulting_workflow: workflow
    )
    expect(waiting.work_unit_locks.active).to be_empty
    workflow.work_unit.block!(reason: "manual_pause")
    expect(workflow.work_unit.work_unit_locks.active.pluck(:lock_key)).to match_array([ "job:#{job.id}", "maintenance:rebase:job:#{job.id}", *extra ])
    expect { waiting.mark_running! }.to raise_error(WorkUnits::Launcher::LockConflict)
    expect(workflow.work_unit.kind).to eq("break_glass_repair")
    expect(workflow.steps.pluck(:kind)).to eq(%w[prepare break_glass_repair grader_fanout grader_collect summarize_amend push])
    expect(workflow.artifact("manual_agentic_run_github_destructive")).to be(false)
    repair = workflow.steps.find_by!(kind: "break_glass_repair")
    expect(AgentRole.for_step_kind(repair.kind)).to eq(AgentRole::WORKFLOW_BREAK_GLASS_REPAIR)
    repair_run = Run.new(step: repair)
    expect(ManualAgenticRun::GithubAccess.for(repair_run)).to be_enabled
    request = double(run: repair_run, agent: nil, chat_session: nil)
    expect(Permissions::ExecutionGate.new.send(:role_for, request)).to eq(AgentRole::WORKFLOW_BREAK_GLASS_REPAIR)
    expect(ManualAgenticRun::GithubAccess.for(Run.new(step: workflow.steps.find_by!(kind: "summarize_amend")))).not_to be_enabled
  end

  context "when repairing a failed tree" do
    let(:failed) do
      Workflow.create!(job:, trigger_kind: "initial", state: "failed", problem_code: "base_moved", last_workspace_hostname: "owner",
        last_workspace_storage_key: "disk")
    end

    def dispatch(queues)
      # Solid Queue's process database is absent in the single-database test environment.
      allow(InstanceVersion).to receive(:worker_queue_live?) { |name| queues.include?(name) }
      allow_any_instance_of(RunQueueResolver).to receive(:live_worker_payloads).and_return([ {
        hostname: "owner", capability_diagnostics: {}, queues:, capabilities: { "os" => [ "linux" ], "toolchain" => [ "gh_broker" ] }
      } ])
      described_class.call(user: operator, job:, base: "failed_workflow_workspace", failed_workflow_id: failed.id,
        instructions: "Inspect.", reason: "Repair.", github_access: true, publication_target: ManualAgenticRun.publication_target(job),
        expected_outcomes: { pull_request: { state: "open" } })
    end

    it "routes the first step to the retained storage before any worker filesystem check" do
      result = dispatch(%w[resume-disk runs_gh_broker])
      expect(result.workflow.reload).to have_attributes(worker_hostname: "owner", worker_storage_key: "disk")
      expect(result.workflow.artifact("local_source_path")).to be_nil
      expect(RunQueueResolver.resolve(run: result.run)).to have_attributes(queue_name: "resume-disk", sticky_resume: true)
    end

    it "targets the host dispatch queue when the failed workflow only recorded a hostname" do
      failed.update!(last_workspace_storage_key: nil)
      result = dispatch(%w[worker-owner runs_gh_broker])
      expect(RunQueueResolver.resolve(run: result.run)).to have_attributes(queue_name: "worker-owner", sticky_resume: true)
    end

    it "uses the capable pool when the holding worker is gone" do
      result = dispatch(%w[runs_gh_broker])
      expect(RunQueueResolver.resolve(run: result.run)).to have_attributes(queue_name: "runs_gh_broker", sticky_resume: false)
    end
  end

  it "returns the original locks when reservation fails before the intervention is recorded" do
    waiting = attach_work_unit(Workflow.create!(job:, trigger_kind: "initial", agent_provider: "claude"))
    # No failed Step remains to retry on this ladder.
    Workflow.create!(job:, trigger_kind: "initial", state: "failed", problem_code: "base_moved")
    allow(RecoveryIntervention).to receive(:create!).and_raise(ActiveRecord::RecordInvalid)

    expect {
      described_class.call(user: operator, job:, base: "current_pr_branch", instructions: "Inspect.",
        reason: "Repair.", github_access: true, publication_target: ManualAgenticRun.publication_target(job), expected_outcomes: { pull_request: { state: "open" } })
    }.to raise_error(ActiveRecord::RecordInvalid)
    expect(waiting.work_unit_locks.active.pluck(:lock_key)).to eq([ "job:#{job.id}" ])
    expect(BreakGlass::Fence.active_job_ids).not_to include(job.id)
  end

  it "refuses a target changed between proposal and confirmation before reserving work" do
    target = ManualAgenticRun.publication_target(job)
    job.update!(pr_number: job.pr_number + 1)
    expect(WorkUnits::Launcher).not_to receive(:instantiate)
    expect {
      described_class.call(user: operator, job:, base: "current_pr_branch", instructions: "Inspect.",
        reason: "Repair.", github_access: true, state_mutations: true, publication_target: target,
        expected_outcomes: { pull_request: { state: "open" } })
    }.to raise_error(PendingActions::PreconditionMoot) { |error| expect(error.reason_code).to eq("publication_target_changed") }
  end

  it "rejects pushing from a fresh checkout" do
    expect {
      described_class.call(
        user: operator,
        job: job,
        base: "fresh_checkout",
        instructions: "Diagnose branch divergence.",
        reason: "Operator requested diagnosis.",
        push: true
      )
    }.to raise_error(ArgumentError, /fresh_checkout cannot push/)
  end

  it "returns a failed-workspace base when the retained workspace exists" do
    failed = Workflow.create!(job: job, trigger_kind: "manual", state: "failed", agent_provider: job.agent_provider)
    path = WorkflowWorkspace.path_for(failed)
    FileUtils.mkdir_p(path)

    result = ManualAgenticRun::FailedWorkflowWorkspace.new(
      job: job,
      payload: { "failed_workflow_id" => failed.id }
    ).resolve

    expect(result).to be_success
    expect(result.artifacts).to include(
      "manual_agentic_run_base" => "failed_workflow_workspace",
      "failed_workflow_id" => failed.id,
      "local_source_path" => path.to_s,
      "local_source_branch" => job.branch_name
    )
  ensure
    FileUtils.rm_rf(path) if path
  end

  it "returns a structured base result when the failed workspace is unavailable" do
    result = ManualAgenticRun::FailedWorkflowWorkspace.new(
      job: job,
      payload: {}
    ).resolve

    expect(result).not_to be_success
    expect(result.error).to eq("failed_workflow_workspace_unavailable")
    expect(result.valid_bases).to eq(%w[current_pr_branch fresh_checkout])
  end
end
