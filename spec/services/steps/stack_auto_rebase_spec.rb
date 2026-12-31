require "rails_helper"
require "ostruct"

RSpec.describe Steps::StackAutoRebase do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main") }
  let_it_be(:job) do
    Factories.job(
      user: user,
      repository: repository,
      issue_number: 42,
      pr_number: 7,
      branch_name: "syrus/issue-42-1"
    )
  end
  let_it_be(:child) do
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

  def run_on_stack(target_run, members, change: :independent)
    Dir.mktmpdir do |dir|
      git = GitRunner.new
      sh = ->(*args) { git.run(*args, chdir: dir).strip }
      sh.call("init", "-q", "-b", "main")
      sh.call("config", "user.name", "Test")
      sh.call("config", "user.email", "test@example.com")
      sh.call("commit", "--allow-empty", "-m", "Base")
      members.each do |member|
        sh.call("switch", "-c", member.branch_name)
        File.write(File.join(dir, member.id.to_s), "work")
        sh.call("add", ".")
        sh.call("commit", "-m", "Change #{member.id}")
      end
      sh.call("switch", "main")
      path = change == :independent ? "main.txt" : members.first.id.to_s
      File.write(File.join(dir, path), change == :landed ? "work" : "new content")
      sh.call("add", ".")
      sh.call("commit", "-m", "Advance main")
      allow(GithubAuthenticatedGit).to receive(:run).and_yield(dir)

      described_class.new(target_run).call

      yield sh if block_given?
    end
  end

  it "skips the agent step when every branch rebases deterministically" do
    run_on_stack(run, [ job, child ]) do |sh|
      expect(sh.call("merge-base", "main", job.branch_name)).to eq(sh.call("rev-parse", "main"))
      expect(sh.call("merge-base", job.branch_name, child.branch_name)).to eq(sh.call("rev-parse", job.branch_name))
    end

    expect(agent_step.reload.state).to eq("skipped")
    expect(workflow.reload.artifact("stack_rebase_agent_pending")).to eq([])
    expect(workflow.artifact("stack_rebase_results").map { |entry| entry.dig("result", "reason") }).to eq(%w[ rebased rebased ])
  end

  it "stops at the first conflict and leaves the rest for one agent run" do
    run_on_stack(run, [ job, child ], change: :conflict)

    expect(workflow.reload.artifact("stack_rebase_results")).to contain_exactly(
      include("job_id" => job.id, "result" => include("reason" => "conflict"))
    )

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
    run_on_stack(queued_run, [ job, child, grandchild ])

    results = queued_workflow.reload.artifact(StackRebasePlan::RESULTS_ARTIFACT)
    expect(results.map { |entry| entry.values_at("job_id", "base_branch") }).to eq([
      [ job.id, "main" ], [ child.id, job.branch_name ], [ grandchild.id, child.branch_name ]
    ])
    expect(results).to all(include("result" => include("reason" => "rebased")))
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
    }.to raise_error(Steps::Base::RunEndedExternally)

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
    }.to raise_error(Steps::Base::RunEndedExternally)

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
    client = GithubClient.new(user: user, access_token: "token")
    allow(client).to receive_messages(
      add_issue_comment: nil,
      close_pull_request: nil,
      pull_request: OpenStruct.new(body: ""),
      update_pull_request_base: nil,
      update_pull_request_body: nil
    )
    allow(GithubClient).to receive(:for).and_return(client)
    run_on_stack(run, [ job, child ], change: :landed)

    apply_pending_job_closures!
    expect(job.reload).to be_closed
    expect(job.closure_reason).to eq("pr_merged")
    expect(client).to have_received(:close_pull_request).with(repository.slug, 7)
    expect(client).to have_received(:update_pull_request_base).with(repository.slug, 8, base: repository.default_branch)
    expect(workflow.reload.artifact("stack_rebase_results").first.dig("result", "reason")).to eq(AutoRebase::ALREADY_LANDED_REASON)
  end
end
