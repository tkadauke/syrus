require "rails_helper"

# The fixture exhausts the facts consumed by the real reconciler decision.
# The remaining examples exercise every deletion entry point mirrored by the
# model and establish its caller-bound repository/branch premise.
RSpec.describe "BranchCleanup model conformance" do
  cases = FormalConformance.cases("branch_cleanup")
  decision_cases = cases.select { |example| example.fetch("coding_action") == "decision" }

  it "covers every cleanup decision and Coding Mode transition fixture" do
    expect(decision_cases.size).to eq(256)
    expect(cases.size).to eq(752)
    lifecycle_cases = cases.select { |example| example.fetch("coding_action") == "lifecycle" }
    expect(lifecycle_cases.group_by { |example| example.fetch("lifecycle_path") }.transform_values(&:size)).to eq(
      "grace_expiry" => 64, "fork_pr_closed" => 64, "reset" => 64,
      "auto_merge" => 64, "train_landed" => 64, "train_failed" => 64,
      "train_member_landed" => 64
    )
    expect(lifecycle_cases).to include(
      include("lifecycle_may_delete" => true),
      include("lifecycle_may_delete" => false)
    )
  end

  it "binds fork cleanup to the fork repository rather than the upstream base repository" do
    fork_repository = instance_double(Repository, slug: "contributor/widgets")
    upstream_repository = instance_double(Repository, slug: "acme/widgets")
    user = instance_double(User)
    job = instance_double(
      Job, repository: fork_repository, user:, branch_name: "syrus/fork-work",
      pr_repository: upstream_repository
    )
    client = instance_double(GithubClient, delete_branch: true)
    allow(GithubClient).to receive(:for).with(repository: fork_repository, user:).and_return(client)
    allow(job).to receive(:update_column)
    poller = PollPullRequestJob.new
    poller.instance_variable_set(:@job, job)

    poller.send(:delete_fork_branch)

    expect(client).to have_received(:delete_branch).with("contributor/widgets", "syrus/fork-work")
    expect(client).not_to have_received(:delete_branch).with("acme/widgets", anything)
  end

  it "agrees with the real reconciler on every case" do
    user = Factories.user(github_token: "ghp_test")
    repository = Factories.repository(user: user, default_branch: "main")
    client = instance_double(GithubClient, branch_head_sha: "sha", delete_branch: true)
    allow(GithubClient).to receive(:for).and_return(client)

    disagreements = decision_cases.reject do |example|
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

  it "agrees when takeover records the Job branch as the checkout" do
    example = cases.find do |candidate|
      candidate.values_at("coding_action", "coding_checkout", "job_remote", "scratch_remote") ==
        [ "takeover", nil, true, false ]
    end
    allow(Feature).to receive(:coding_mode_enabled?).and_return(true)
    user = Factories.user(github_token: "ghp_test")
    repository = Factories.repository(user: user)
    job = Factories.job_record(user:, repository:, state: "implemented", branch_name: "syrus/job-owned")
    chat = ChatSession.create!(user:, repository:, mode: "coding")
    allow(ChatWorkspace).to receive(:ensure_job_branch_checkout!) do |session, _, branch|
      session.update_columns(coding_checkout_branch: branch)
    end

    JobCodingMode::Takeover.call(job:, user:, chat_session: chat)

    expect(chat.reload.coding_checkout_branch).to eq(
      { "job" => job.branch_name, "scratch" => "syrus/chat-scratch" }.fetch(example.fetch("next_checkout"))
    )
    expect(example.values_at("next_job_remote", "next_scratch_remote")).to eq([ true, false ])
  end

  it "agrees when workspace cancellation protects a live Job branch" do
    example = cases.find do |candidate|
      candidate.values_at("coding_action", "coding_checkout", "job_remote", "scratch_remote") ==
        [ "cancel_workspace", "job", true, false ]
    end
    user = Factories.user(github_token: "ghp_test")
    repository = Factories.repository(user:)
    branch = "syrus/job-owned"
    Factories.job_record(user:, repository:, state: "implemented", branch_name: branch)
    chat = ChatSession.create!(user:, repository:, mode: "coding", coding_checkout_branch: branch)
    FileUtils.mkdir_p(ChatWorkspace.repo_path_for(chat, repository).join(".git"))
    allow(GitRunner).to receive(:new).and_return(instance_double(GitRunner, run: ""))
    github = instance_double(GithubClient, access_token: "ghp_test")
    allow(github).to receive(:delete_branch)
    allow(GithubClient).to receive(:for).and_return(github)

    ChatWorkspace.cancel_coding_checkout!(chat, repository)

    expect(chat.reload.coding_checkout_branch).to be_nil
    expect(github).not_to have_received(:delete_branch)
    expect(example.values_at("next_checkout", "next_job_remote", "next_scratch_remote")).to eq([ nil, true, false ])
  end

  it "agrees when takeover cancellation deletes only the scratch branch" do
    example = cases.find do |candidate|
      candidate.values_at("coding_action", "coding_checkout", "job_remote", "scratch_remote") ==
        [ "cancel_takeover", "scratch", true, true ]
    end
    allow(Feature).to receive(:coding_mode_enabled?).and_return(true)
    user = Factories.user(github_token: "ghp_test")
    repository = Factories.repository(user:)
    branch = "syrus/chat-scratch"
    chat = ChatSession.create!(user:, repository:, mode: "coding", coding_checkout_branch: branch)
    FileUtils.mkdir_p(ChatWorkspace.repo_path_for(chat, repository).join(".git"))
    allow(GitRunner).to receive(:new).and_return(instance_double(GitRunner, run: ""))
    github = instance_double(
      GithubClient, access_token: "ghp_test", branch_head_sha: "scratch-sha",
      list_open_pull_requests: [], delete_branch: true
    )
    allow(GithubClient).to receive(:for).and_return(github)

    JobCodingMode::CancelTakeover.call(chat_session: chat, repository:)

    expect(github).to have_received(:delete_branch).with(repository.slug, branch)
    expect(chat.reload.coding_checkout_branch).to be_nil
    expect(example.values_at("next_checkout", "next_job_remote", "next_scratch_remote")).to eq([ nil, true, false ])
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
