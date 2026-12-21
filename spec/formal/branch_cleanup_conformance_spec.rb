require "rails_helper"

# The fixture exhausts the facts consumed by the real reconciler decision.
# The remaining examples exercise every deletion entry point mirrored by the
# model and establish its caller-bound repository/branch premise.
RSpec.describe "BranchCleanup model conformance" do
  cases = FormalConformance.cases("branch_cleanup")

  it "covers every combination of cleanup facts" do
    expect(cases.size).to eq(256)
  end

  it "agrees with the real reconciler on every case" do
    user = Factories.user(github_token: "ghp_test")
    repository = Factories.repository(user: user, default_branch: "main")
    client = instance_double(GithubClient, branch_head_sha: "sha", delete_branch: true)
    allow(GithubClient).to receive(:for).and_return(client)

    disagreements = cases.reject do |example|
      if example.fetch("default_branch")
        repository.default_branch = example.fetch("syrus_namespace") ? "syrus/default" : "main"
        branch = repository.default_branch
      else
        repository.default_branch = "main"
        branch = example.fetch("syrus_namespace") ? "syrus/candidate" : "contributor/candidate"
      end

      owner = instance_double(Job, external_pr?: example.fetch("external_job"))
      reconciler = BranchCleanup::Reconciler.new(
        repository:, user:, branch_name: branch, owner_job: owner, dry_run: true
      )
      allow(reconciler).to receive(:live_job_branch?).and_return(example.fetch("live_job"))
      allow(reconciler).to receive(:active_workflow_branch?).and_return(example.fetch("active_workflow"))
      allow(reconciler).to receive(:active_train_branch?).and_return(example.fetch("active_train"))
      allow(reconciler).to receive(:required_by_open_work?).and_return(example.fetch("required_by_open_work"))
      allow(reconciler).to receive(:open_pr_ref?).and_return(example.fetch("open_pull_request"))

      (reconciler.call.status == :candidate) == example.fetch("may_delete")
    end

    expect(disagreements).to be_empty, "#{disagreements.size} disagreements, first: #{disagreements.first.inspect}"
  end

  it "binds merge-close deletion to the Job's repository and branch" do
    repository = instance_double(Repository)
    user = instance_double(User)
    job = instance_double(Job, repository:, user:, branch_name: "syrus/owned", branch_deleted_at: nil)
    result = BranchCleanup::Reconciler::Result.new(status: :protected, reason: "fixture")

    expect(BranchCleanup::Reconciler).to receive(:new).with(
      repository:, user:, branch_name: "syrus/owned", owner_job: job
    ).and_return(instance_double(BranchCleanup::Reconciler, call: result))

    PullRequestMergeCloser.new(job: job).send(:delete_branch)
  end

  it "binds JobBranch deletion to the Job's repository and branch" do
    repository = instance_double(Repository)
    user = instance_double(User)
    job = instance_double(Job, repository:, user:, branch_name: "syrus/owned", branch_deleted_at: nil, head_sha: "sha")
    result = BranchCleanup::Reconciler::Result.new(status: :candidate, reason: "safe to delete")

    expect(BranchCleanup::Reconciler).to receive(:new).with(
      repository:, user:, branch_name: "syrus/owned", recorded_sha: "sha",
      require_recorded_sha: true, owner_job: job, dry_run: true
    ).and_return(instance_double(BranchCleanup::Reconciler, call: result))

    expect(BranchCleanup::JobBranch.call(job:, dry_run: true)).to eq(result)
  end

  it "rejects external and foreign-repository Jobs before abandoned cleanup" do
    base = {
      closed?: true, closure_reason: "cancelled", in_fork_review_mode?: false,
      pr_number: 7, branch_name: "syrus/owned", pr_repository_id: nil, repository_id: 1
    }

    expect(AbandonedJobCleanup.applicable?(instance_double(Job, **base, external_pr?: true))).to be(false)
    expect(AbandonedJobCleanup.applicable?(instance_double(Job, **base, external_pr?: false, pr_repository_id: 2))).to be(false)
  end

  it "binds workspace-prune deletion to the closed Job's repository and branch" do
    user = Factories.user(github_token: "ghp_test")
    repository = Factories.repository(user: user)
    job = Factories.job_record(user:, repository:, branch_name: "syrus/owned", state: "running")
    workflow = Workflow.create!(job:, trigger_kind: "initial", state: "running")
    job.update_columns(state: "closed", finished_at: Time.current)
    workflow.update_columns(
      state: "failed", finished_at: (WorkflowWorkspacePruneJob::RETAIN_AFTER_SUCCESS_OR_CANCEL + 1.hour).ago,
      cleaned_up_at: nil
    )
    result = BranchCleanup::Reconciler::Result.new(status: :protected, reason: "fixture")

    expect(BranchCleanup::Reconciler).to receive(:new).with(
      repository:, user:, branch_name: "syrus/owned", owner_job: job
    ).and_return(instance_double(BranchCleanup::Reconciler, call: result))

    WorkflowWorkspacePruneJob.new.send(:db_sweep)
  end
end
