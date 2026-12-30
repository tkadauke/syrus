require "rails_helper"
require "ostruct"

RSpec.describe Steps::StackAutoRebase do
  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main") }
  let(:job) do
    Factories.job(
      user: user,
      repository: repository,
      issue_number: 42,
      pr_number: 7,
      branch_name: "syrus/issue-42-1"
    )
  end
  let!(:child) do
    Factories.job_record(
      user: user,
      repository: repository,
      issue_number: 43,
      pr_number: 8,
      branch_name: "syrus/issue-43-2",
      parent_job: job
    )
  end
  let(:workflow) { Workflows::StackRebase.instantiate(job: job) }
  let(:auto_step) { workflow.steps.find_by!(kind: "stack_auto_rebase") }
  let(:agent_step) { workflow.steps.find_by!(kind: "stack_agent_rebase") }
  let(:run) { Run.create!(job: job, step: auto_step, trigger_kind: "stack_rebase") }

  it "skips the agent step when every branch rebases deterministically" do
    root_result = AutoRebase::Result.new(true, "rebased", "advanced root", changed: true, pre_sha: "a", post_sha: "b", base_sha: "m")
    child_result = AutoRebase::Result.new(true, "rebased", "no-op", changed: false, pre_sha: "c", post_sha: "c", base_sha: "b")
    allow(AutoRebase).to receive(:new)
      .with(job, base_branch: "main")
      .and_return(instance_double(AutoRebase, call: root_result))
    allow(AutoRebase).to receive(:new)
      .with(child, base_branch: "syrus/issue-42-1")
      .and_return(instance_double(AutoRebase, call: child_result))

    described_class.new(run).call

    expect(agent_step.reload.state).to eq("skipped")
    expect(workflow.reload.artifact("stack_rebase_agent_pending")).to eq([])
    expect(workflow.artifact("stack_rebase_results").map { |entry| entry.dig("result", "reason") }).to eq(%w[ rebased rebased ])
  end

  it "stops at the first conflict and leaves the rest for one agent run" do
    conflict = AutoRebase::Result.new(false, "conflict", nil, pre_sha: "a", base_sha: "m")
    allow(AutoRebase).to receive(:new)
      .with(job, base_branch: "main")
      .and_return(instance_double(AutoRebase, call: conflict))
    expect(AutoRebase).not_to receive(:new).with(child, anything)

    described_class.new(run).call

    expect(agent_step.reload.state).to eq("queued")
    expect(workflow.reload.artifact("stack_rebase_agent_pending").map { |entry| entry["job_id"] }).to eq([ job.id, child.id ])
  end

  it "refreshes a queued plan and its ownership when a linear descendant materializes" do
    queued_workflow = WorkUnits::Launcher.instantiate(kind: "stack_rebase", job: job)
    queued_step = queued_workflow.steps.find_by!(kind: "stack_auto_rebase")
    queued_run = Run.create!(job: job, step: queued_step, trigger_kind: "stack_rebase")
    grandchild = Factories.job_record(
      user: user,
      repository: repository,
      issue_number: 44,
      pr_number: 9,
      branch_name: "syrus/issue-44-3",
      parent_job: child
    )
    results = [ job, child, grandchild ].map.with_index do |_stack_job, index|
      AutoRebase::Result.new(true, "rebased", "clean", changed: true, pre_sha: "pre#{index}", post_sha: "post#{index}", base_sha: "base#{index}")
    end
    allow(AutoRebase).to receive(:new).and_return(*results.map { |result| instance_double(AutoRebase, call: result) })

    described_class.new(queued_run).call

    expect(AutoRebase).to have_received(:new).with(job, base_branch: "main").ordered
    expect(AutoRebase).to have_received(:new).with(child, base_branch: job.branch_name).ordered
    expect(AutoRebase).to have_received(:new).with(grandchild, base_branch: child.branch_name).ordered
    expect(queued_workflow.reload.artifact(StackRebasePlan::STACK_ARTIFACT).map { |entry| entry["job_id"] })
      .to eq([ job.id, child.id, grandchild.id ])
    expect(queued_workflow.artifact("stack_rebase_plan_reconciliation")).to include(
      "status" => "refreshed",
      "reason" => "linear_descendants_added"
    )
    expect(queued_workflow.work_unit.work_unit_members.pluck(:job_id)).to include(grandchild.id)
    expect(queued_workflow.work_unit.work_unit_locks.active.pluck(:lock_key))
      .to include("maintenance:rebase:job:#{grandchild.id}")
  end

  it "supersedes and recreates a queued workflow when a recorded branch head changed" do
    job.runs.create!(trigger_kind: "initial", state: "succeeded", head_sha: "old-head")
    queued_workflow = WorkUnits::Launcher.instantiate(kind: "stack_rebase", job: job)
    queued_step = queued_workflow.steps.find_by!(kind: "stack_auto_rebase")
    queued_run = Run.create!(job: job, step: queued_step, trigger_kind: "stack_rebase", state: "running")
    job.runs.create!(trigger_kind: "chat_feedback", state: "succeeded", head_sha: "new-head")
    allow(WorkUnits::Launcher).to receive(:start!).and_call_original
    expect(AutoRebase).not_to receive(:new)

    expect {
      described_class.new(queued_run).call
    }.to raise_error(Steps::Base::RunEndedExternally, /stale plan was superseded/)

    expect(queued_workflow.reload).to be_cancelled
    expect(queued_workflow.artifact("stack_rebase_plan_reconciliation")).to include(
      "status" => "rejected",
      "reason" => "branch_head_changed"
    )
    replacement = job.workflows.where(trigger_kind: "stack_rebase").where.not(id: queued_workflow.id).last
    expect(replacement).to be_present
    expect(replacement.artifact(StackRebasePlan::STACK_ARTIFACT).first["head_sha"]).to eq("new-head")
    expect(WorkUnits::Launcher).to have_received(:start!).with(replacement)
  end

  it "supersedes before mutation when the recorded stack topology changed" do
    queued_workflow = WorkUnits::Launcher.instantiate(kind: "stack_rebase", job: job)
    queued_step = queued_workflow.steps.find_by!(kind: "stack_auto_rebase")
    queued_run = Run.create!(job: job, step: queued_step, trigger_kind: "stack_rebase", state: "running")
    child.update!(parent_job: nil)
    allow(WorkUnits::Launcher).to receive(:start!).and_call_original
    expect(AutoRebase).not_to receive(:new)

    expect {
      described_class.new(queued_run).call
    }.to raise_error(Steps::Base::RunEndedExternally, /stale plan was superseded/)

    expect(queued_workflow.reload).to be_cancelled
    expect(queued_workflow.artifact("stack_rebase_plan_reconciliation")).to include(
      "status" => "rejected",
      "reason" => "topology_changed",
      "recorded_job_ids" => [ job.id, child.id ],
      "live_job_ids" => [ job.id ]
    )
    expect(WorkUnits::Launcher).to have_received(:start!)
  end

  it "stops without recreating while an Epic has a newly added unmaterialized member" do
    epic = Factories.epic(user: user, repository: repository)
    job.update!(epic: epic, state: "implemented")
    child.update!(epic: epic, state: "implemented")
    queued_workflow = WorkUnits::Launcher.instantiate(kind: "stack_rebase", job: job)
    queued_step = queued_workflow.steps.find_by!(kind: "stack_auto_rebase")
    queued_run = Run.create!(job: job, step: queued_step, trigger_kind: "stack_rebase", state: "running")
    Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 45, state: "running")
    expect(AutoRebase).not_to receive(:new)

    expect {
      described_class.new(queued_run).call
    }.to raise_error(Steps::Base::RunEndedExternally)

    expect(queued_workflow.reload).to be_cancelled
    expect(queued_workflow.artifact("stack_rebase_plan_reconciliation")).to include(
      "status" => "deferred",
      "reason" => "epic_not_fully_materialized"
    )
    expect(job.workflows.where(trigger_kind: "stack_rebase").count).to eq(1)
  end

  # Regression: a deferred plan was cancelled as superseded, which tells Job
  # propagation a replacement will take over. None does, so a failed Job the
  # rebase had lifted to running stayed running with nothing advancing it.
  it "returns a Job it lifted to running to failed when it defers the plan" do
    epic = Factories.epic(user: user, repository: repository)
    job.update!(epic: epic, state: "failed")
    child.update!(epic: epic, state: "implemented")
    queued_workflow = WorkUnits::Launcher.instantiate(kind: "stack_rebase", job: job)
    job.update!(state: "queued")
    queued_workflow.start!
    expect(job.reload).to be_running
    queued_step = queued_workflow.steps.find_by!(kind: "stack_auto_rebase")
    queued_run = Run.create!(job: job, step: queued_step, trigger_kind: "stack_rebase", state: "running")
    Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 46, state: "running")
    expect(AutoRebase).not_to receive(:new)

    expect { described_class.new(queued_run).call }.to raise_error(Steps::Base::RunEndedExternally)

    expect(queued_workflow.reload).to be_cancelled
    expect(queued_workflow.artifact("cancelled_reason")).to eq(Workflow::STACK_REBASE_DEFERRED_REASON)
    expect(job.reload).to be_failed
  end

  it "closes an already-landed stack member instead of leaving it to be rebased forever" do
    job.update!(state: "failed")
    result = AutoRebase::Result.new(
      true,
      AutoRebase::ALREADY_LANDED_REASON,
      "no commits left ahead of main - this branch's work is already on the base",
      changed: false,
      pre_sha: "head",
      post_sha: "base",
      base_sha: "base"
    )
    client = instance_double(
      GithubClient,
      add_issue_comment: nil,
      close_pull_request: nil,
      pull_request: OpenStruct.new(body: ""),
      update_pull_request_base: nil,
      update_pull_request_body: nil
    )
    allow(GithubClient).to receive(:for).and_return(client)
    allow(AutoRebase).to receive(:new)
      .with(job, base_branch: "main")
      .and_return(instance_double(AutoRebase, call: result))
    allow(AutoRebase).to receive(:new)
      .with(child, base_branch: "syrus/issue-42-1")
      .and_return(instance_double(AutoRebase, call: AutoRebase::Result.new(true, "rebased", "no-op", changed: false, pre_sha: "c", post_sha: "c", base_sha: "base")))

    described_class.new(run).call

    apply_pending_job_closures!
    expect(job.reload).to be_closed
    expect(job.closure_reason).to eq("pr_merged")
    expect(client).to have_received(:close_pull_request).with(repository.slug, 7)
    expect(client).to have_received(:update_pull_request_base).with(repository.slug, 8, base: repository.default_branch)
    expect(workflow.reload.artifact("stack_rebase_results").first.dig("result", "reason")).to eq(AutoRebase::ALREADY_LANDED_REASON)
  end
end
