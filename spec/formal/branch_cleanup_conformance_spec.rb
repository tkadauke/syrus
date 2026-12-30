require "rails_helper"

# The fixture exhausts the facts consumed by the real reconciler decision.
# The remaining examples exercise every deletion entry point mirrored by the
# model and establish its caller-bound repository/branch premise.
RSpec.describe "BranchCleanup model conformance" do
  cases = FormalConformance.cases("branch_cleanup")
  decision_cases = cases.select { |example| example.fetch("coding_action") == "decision" }

  it "covers every cleanup decision and Coding Mode transition fixture" do
    expect_input_coverage(decision_cases, flags: %w[
      active_train active_workflow default_branch external_job live_job open_pull_request required_by_open_work syrus_namespace
    ])
    lifecycle_cases, transitions = (cases - decision_cases).partition { |row| row.fetch("coding_action") == "lifecycle" }
    expect_input_coverage(lifecycle_cases,
      flags: %w[correct_repository job_closed landing_recorded no_live_stacked_child pr_closed train_terminal],
      lifecycle_path: %w[grace_expiry fork_pr_closed reset auto_merge train_landed train_failed train_member_landed])
    expect_input_coverage(transitions, flags: %w[job_remote scratch_remote], coding_checkout: [ nil, "job", "scratch" ],
      coding_action: %w[takeover push cancel_workspace cancel_takeover])
    expect(lifecycle_cases).to include(
      include("lifecycle_may_delete" => true),
      include("lifecycle_may_delete" => false)
    )
  end

  def stub_remote(repository, branch, sha: "abc123")
    api = "https://api.github.com/repos/#{repository.slug}"
    headers = { "Content-Type" => "application/json" }
    stub_request(:get, "#{api}/pulls").with(query: hash_including(state: "open"))
      .to_return(headers:, body: [].to_json)
    ref = "#{api}/git/refs/heads/#{branch}"
    stub_request(:get, ref).to_return(headers:, body: { object: { sha: } }.to_json)
    stub_request(:delete, ref).to_return(status: 204)
  end

  it "binds fork cleanup to the fork repository rather than the upstream base repository" do
    user = Factories.user(github_token: "ghp_test")
    fork = Factories.repository(user:, owner: "contributor", name: "widgets")
    upstream = Factories.repository(user:, owner: "acme", name: "widgets")
    job = Factories.job_record(user:, repository: fork, pr_repository: upstream,
      branch_name: "syrus/fork-work", pr_number: 7, state: "implemented")
    stub_request(:get, "https://api.github.com/repos/#{upstream.slug}/pulls/7")
      .to_return(headers: { "Content-Type" => "application/json" },
        body: { number: 7, state: "open", merged: false, labels: [ { name: "syrus-stop" } ] }.to_json)
    fork_delete = stub_remote(fork, job.branch_name)
    upstream_delete = stub_remote(upstream, job.branch_name)

    PollPullRequestJob.perform_now(job.id)

    expect(fork_delete).to have_been_requested
    expect(upstream_delete).not_to have_been_requested
    expect(job.reload.branch_deleted_at).to be_present
  end

  it "agrees with the real reconciler on every case" do
    user = Factories.user(github_token: "ghp_test")
    repository = Factories.repository(user: user, default_branch: "main")
    stub_remote(repository, "syrus/candidate")

    disagreements = decision_cases.reject do |example|
      if example.fetch("default_branch")
        repository.default_branch = example.fetch("syrus_namespace") ? "syrus/default" : "main"
        branch = repository.default_branch
      else
        repository.default_branch = "main"
        branch = example.fetch("syrus_namespace") ? "syrus/candidate" : "contributor/candidate"
      end

      owner = Job.new(kind: example.fetch("external_job") ? "external_pr" : "issue", repository:, user:)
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
    deletion = stub_remote(repository, branch)

    ChatWorkspace.cancel_coding_checkout!(chat, repository)

    expect(chat.reload.coding_checkout_branch).to be_nil
    expect(deletion).not_to have_been_requested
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
    deletion = stub_remote(repository, branch)

    JobCodingMode::CancelTakeover.call(chat_session: chat, repository:)

    expect(deletion).to have_been_requested
    expect(chat.reload.coding_checkout_branch).to be_nil
    expect(example.values_at("next_checkout", "next_job_remote", "next_scratch_remote")).to eq([ nil, true, false ])
  end

  it "binds merge-close deletion to the Job's repository and branch" do
    user = Factories.user(github_token: "ghp_test")
    job = Factories.job_record(user:, state: "implemented", branch_name: "syrus/owned", pr_number: 7)
    deletion = stub_remote(job.repository, job.branch_name)

    PullRequestMergeCloser.call(job:)

    expect(deletion).to have_been_requested
    expect(job.reload.branch_deleted_at).to be_present
    expect(job.branch_deleted_sha).to eq("abc123")
  end

  it "binds JobBranch deletion to the Job's repository and branch" do
    user = Factories.user(github_token: "ghp_test")
    job = Factories.job_with_run(user:, state: "implemented", branch_name: "syrus/owned",
      workflow_attrs: { state: "succeeded" }, run_attrs: { state: "succeeded", head_sha: "abc123" })
    job.update!(state: "closed", finished_at: Time.current)
    deletion = stub_remote(job.repository, job.branch_name)

    expect(BranchCleanup::JobBranch.call(job:, dry_run: true).status).to eq(:candidate)
    job.runs.sole.update!(head_sha: "different")
    expect(BranchCleanup::JobBranch.call(job:, dry_run: true).status).to eq(:protected)
    job.runs.sole.update!(head_sha: nil)
    expect(BranchCleanup::JobBranch.call(job:, dry_run: true).status).to eq(:protected)
    expect(deletion).not_to have_been_requested
    expect(job.reload.branch_deleted_at).to be_nil
  end

  it "protects an external PR even when its branch and recorded SHA qualify for cleanup" do
    user = Factories.user(github_token: "ghp_test")
    job = Factories.job_with_run(user:, state: "implemented", branch_name: "syrus/contributor",
      workflow_attrs: { state: "succeeded" }, run_attrs: { state: "succeeded", head_sha: "abc123" })
    job.update!(state: "closed", finished_at: Time.current)
    deletion = stub_remote(job.repository, job.branch_name, sha: job.head_sha)

    expect(BranchCleanup::JobBranch.call(job:, dry_run: true).status).to eq(:candidate)
    job.update!(kind: "external_pr", external_pr_number: 17, issue_number: nil)
    expect(BranchCleanup::JobBranch.call(job:, dry_run: true).status).to eq(:protected)
    expect(deletion).not_to have_been_requested
    expect(job.reload.branch_deleted_at).to be_nil
  end

  it "rejects external and foreign-repository Jobs before abandoned cleanup" do
    base = { state: "closed", closure_reason: "cancelled", pr_number: 7, branch_name: "syrus/owned", repository_id: 1 }

    expect(AbandonedJobCleanup.applicable?(Job.new(**base, kind: "issue"))).to be(true)
    expect(AbandonedJobCleanup.applicable?(Job.new(**base, kind: "external_pr"))).to be(false)
    expect(AbandonedJobCleanup.applicable?(Job.new(**base, kind: "issue", pr_repository_id: 2))).to be(false)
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
    deletion = stub_remote(repository, job.branch_name)

    WorkflowWorkspacePruneJob.new.perform

    expect(deletion).to have_been_requested
    expect(job.reload.branch_deleted_at).to be_present
    expect(job.branch_deleted_sha).to eq("abc123")
  end
end
