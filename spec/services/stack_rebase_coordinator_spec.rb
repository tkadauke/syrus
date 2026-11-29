require "rails_helper"
require "ostruct"

RSpec.describe StackRebaseCoordinator do
  include ActiveJob::TestHelper

  let(:repository) { Factories.repository }
  let(:parent) do
    Factories.job_record(repository: repository, issue_number: 41).tap do |job|
      job.update!(branch_name: "syrus/issue-41-#{job.id}", pr_number: 41)
      job.runs.create!(trigger_kind: "initial", agent_provider: job.agent_provider, head_sha: "a" * 40)
    end
  end
  let(:child) do
    Factories.job_record(repository: repository, issue_number: 42).tap do |job|
      JobDependency.create!(job: job, depends_on_job: parent, source: "manual")
      job.update!(parent_job: parent, branch_name: "syrus/issue-42-#{job.id}", pr_number: 42)
    end
  end

  before do
    child
    clear_enqueued_jobs
  end

  describe "pending auto-retry on a child" do
    let(:workflow) { child.workflows.create!(trigger_kind: "initial", state: "failed") }

    def pending_attempt(classification)
      step = Step.create!(workflow: workflow, kind: "pr_open", position: 0, state: "failed")
      run = Run.create!(job: child, step: step, trigger_kind: "initial", agent_provider: "claude", state: "failed")
      AutoRetryAttempt.create!(
        job: child, workflow: workflow, run: run, agent_provider: "claude",
        failure_classification: classification, retry_kind: "failed_step",
        attempt_number: 1, scheduled_at: 3.hours.from_now
      )
    end

    it "skips the automatic cascade and leaves the attempt pending" do
      attempt = pending_attempt("content_conflict")

      expect {
        described_class.parent_amended(parent)
      }.not_to change { child.reload.workflows.where(trigger_kind: "stack_rebase").count }
      expect(attempt.reload.skipped_reason).to be_nil
    end

    it "supersedes a pending awaiting_stable_base attempt and rebases" do
      attempt = pending_attempt("awaiting_stable_base")

      expect {
        described_class.parent_amended(parent)
      }.to change { child.reload.workflows.where(trigger_kind: "stack_rebase").count }.by(1)
      expect(attempt.reload.skipped_reason).to be_present
    end

    it "still lets an operator-initiated rebase run in both cases" do
      pending_attempt("content_conflict")
      pending_attempt("awaiting_stable_base")

      expect {
        RebaseWorkflowSelector.instantiate(job: child, base_branch: parent.branch_name)
      }.to change { child.reload.workflows.where(trigger_kind: "stack_rebase").count }.by(1)
    end
  end

  # Regression: a child whose pr_open failed on the stack base barrier has no
  # PR, and the cascade returned early for it, so the parent moving or
  # landing -- the change the child was waiting for -- never re-drove it.
  describe "a child whose finished work never reached a PR" do
    let(:workflow) { child.workflows.create!(trigger_kind: "initial", agent_provider: "claude", state: "failed") }
    let!(:pr_open_step) { Step.create!(workflow: workflow, kind: "pr_open", position: 0, state: "failed") }

    before do
      child.update!(pr_number: nil, branch_name: nil, state: "failed")
      workflow.set_artifact!(StackBaseFreshness::AWAITING_ARTIFACT, {
        "parent_ref" => parent.branch_name, "reason" => "awaiting_stable_base"
      })
      run = Run.create!(job: child, step: pr_open_step, trigger_kind: "initial", agent_provider: "claude",
                        state: "failed", finished_at: 1.hour.ago)
      RunFailureClassification.find_or_initialize_by(run: run).update!(classification: "awaiting_stable_base", retryable: true,
                                        confidence: 1.0, reason: "seeded", classified_at: 1.hour.ago)
    end

    it "re-drives its pr_open when the parent is amended" do
      expect {
        described_class.parent_amended(parent)
      }.to change { pr_open_step.reload.runs.count }.by(1)
      expect(pr_open_step.state).to eq("queued")
      expect(child.reload.workflows.where(trigger_kind: "stack_rebase")).to be_empty
    end

    it "re-drives its pr_open when the parent lands" do
      expect {
        described_class.parent_merged(parent)
      }.to change { pr_open_step.reload.runs.count }.by(1)
      expect(child.reload.parent_job).to be_nil
    end
  end

  it "enqueues a stack_rebase workflow for leaf children when the parent is amended" do
    expect {
      described_class.parent_amended(parent)
    }.to change { child.reload.workflows.where(trigger_kind: "stack_rebase").count }.by(1)
      .and change { enqueued_jobs.count { |job| job[:job] == RunJob } }.by(1)
  end

  it "does not automatically stack rebase while an Epic child has not produced a PR branch" do
    epic = Factories.epic(user: parent.user, repository: repository)
    parent.update!(epic: epic)
    child.update!(epic: epic, state: "implemented")
    Factories.job_record(
      user: parent.user,
      repository: repository,
      epic: epic,
      issue_number: 43,
      state: "running"
    )

    expect {
      described_class.parent_amended(parent)
    }.not_to change { child.reload.workflows.where(trigger_kind: "stack_rebase").count }
  end

  it "rebases amended children leaf-most first" do
    older_child = child
    newer_child = Factories.job_record(repository: repository, issue_number: 43).tap do |job|
      JobDependency.create!(job: job, depends_on_job: parent, source: "manual")
      job.update!(parent_job: parent, branch_name: "syrus/issue-43-#{job.id}", pr_number: 43)
    end
    dispatched = []
    allow(WorkUnits::Launcher).to receive(:start!) { |workflow| dispatched << workflow }

    described_class.parent_amended(parent)

    expect(dispatched.map(&:job_id)).to eq([ newer_child.id, older_child.id ])
    expect(dispatched.map { |workflow| workflow.artifact("rebase_base_branch") }).to eq([
      parent.branch_name,
      parent.branch_name
    ])
  end

  it "starts a stack rebase for the whole child subtree when a middle stack parent is amended" do
    grandchild = Factories.job_record(
      user: child.user,
      repository: repository,
      issue_number: 44,
      pr_number: 44,
      branch_name: "syrus/issue-44-#{child.id}",
      parent_job: child
    )
    dispatched = []
    allow(WorkUnits::Launcher).to receive(:start!) { |workflow| dispatched << workflow }

    described_class.parent_amended(parent)

    expect(dispatched.size).to eq(1)
    workflow = dispatched.first
    expect(workflow.trigger_kind).to eq("stack_rebase")
    expect(workflow.job_id).to eq(child.id)
    expect(workflow.artifact(StackRebasePlan::STACK_ARTIFACT).map { |entry| entry["job_id"] }).to eq([
      child.id,
      grandchild.id
    ])
    expect(workflow.artifact(StackRebasePlan::STACK_ARTIFACT).map { |entry| entry["base_branch"] }).to eq([
      parent.branch_name,
      child.branch_name
    ])
  end

  it "re-points children to main and rebases them when the parent merges" do
    parent.update_columns(state: "closed", closure_reason: "pr_merged")
    client = instance_double(
      GithubClient,
      update_pull_request_base: nil,
      pull_request: OpenStruct.new(body: ""),
      update_pull_request_body: nil
    )
    allow(GithubClient).to receive(:for).and_return(client)

    expect {
      described_class.parent_merged(parent)
    }.to change { child.reload.parent_job_id }.from(parent.id).to(nil)
      .and change { child.workflows.where(trigger_kind: "rebase").count }.by(1)
      .and change { enqueued_jobs.count { |job| job[:job] == RunJob } }.by(1)

    expect(client).to have_received(:update_pull_request_base)
      .with(repository.slug, child.pr_number, base: repository.default_branch)
  end

  # A merge train lands a whole stacked Epic at once. Each parent then closes
  # as merged a few seconds before its child does, and rebasing that child
  # would only rewrite (and force-push) a branch whose work already landed.
  it "does not rebase a child that landed in the same merge train as its parent" do
    parent.update_columns(state: "closed", closure_reason: "pr_merged")
    train = MergeTrain.create!(repository: repository, base_branch: "main", state: "succeeded", priority: "medium")
    train.members.create!(job: parent, position: 0, state: "merged")
    train.members.create!(job: child, position: 1, state: "merged")
    client = instance_double(GithubClient, update_pull_request_base: nil, pull_request: OpenStruct.new(body: ""), update_pull_request_body: nil)
    allow(GithubClient).to receive(:for).and_return(client)

    expect {
      described_class.parent_merged(parent)
    }.not_to change { child.workflows.where(trigger_kind: %w[rebase stack_rebase]).count }
  end

  it "still rebases a child whose earlier train landed it but not with this parent" do
    parent.update_columns(state: "closed", closure_reason: "pr_merged")
    earlier = MergeTrain.create!(repository: repository, base_branch: "main", state: "succeeded", priority: "medium")
    earlier.members.create!(job: child, position: 0, state: "merged")
    client = instance_double(GithubClient, update_pull_request_base: nil, pull_request: OpenStruct.new(body: ""), update_pull_request_body: nil)
    allow(GithubClient).to receive(:for).and_return(client)

    expect {
      described_class.parent_merged(parent)
    }.to change { child.workflows.where(trigger_kind: "rebase").count }.by(1)
  end

  it "re-points children to main and rebases them when the parent closes with no changes" do
    client = instance_double(
      GithubClient,
      update_pull_request_base: nil,
      pull_request: OpenStruct.new(body: ""),
      update_pull_request_body: nil
    )
    allow(GithubClient).to receive(:for).and_return(client)

    expect {
      parent.close_with_reason!("no_changes")
    }.to change { child.reload.parent_job_id }.from(parent.id).to(nil)
      .and change { child.workflows.where(trigger_kind: "rebase").count }.by(1)
      .and change { enqueued_jobs.count { |job| job[:job] == RunJob } }.by(1)

    expect(client).to have_received(:update_pull_request_base)
      .with(repository.slug, child.pr_number, base: repository.default_branch)
  end

  it "does not unwind children when the parent closes without merging" do
    parent.close_with_reason!("pr_closed")

    expect(child.reload.parent_job).to eq(parent)
    expect(child.workflows.where(trigger_kind: "rebase")).to be_empty
  end
end
