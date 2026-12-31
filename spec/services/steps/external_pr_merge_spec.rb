require "rails_helper"
require "ostruct"

RSpec.describe Steps::ExternalPrMerge do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", auto_merge_enabled: true) }
  # external_pr Jobs must be created in :implemented state (validated on create).
  # Factories.job_record always overrides state to "closed" then update_columns,
  # so we use Job.create! directly for external_pr kind.
  let_it_be(:job) do
    Job.create!(
      user: user,
      owner_user: user,
      repository: repository,
      kind: "external_pr",
      issue_number: nil,
      external_pr_number: 99,
      state: "implemented"
    )
  end
  let(:workflow) { Workflows::ExternalPrMerge.instantiate(job: job) }
  let(:step) { workflow.steps.last }
  let(:run) { Factories.run(job: job, step: step, trigger_kind: "external_pr_merge") }
  let(:client) { GithubClient.new(user: job.user, repository: repository, access_token: "token") }

  def pr(state: "open", mergeable_state: "clean", merged: false, head_sha: "abc123", base_sha: "base", head_ref: "contributor-branch", head_repo: "acme/widgets")
    OpenStruct.new(
      state: state,
      mergeable_state: mergeable_state,
      merged: merged,
      labels: [],
      head: OpenStruct.new(sha: head_sha, ref: head_ref, repo: OpenStruct.new(full_name: head_repo)),
      base: OpenStruct.new(ref: "main", sha: base_sha)
    )
  end

  before do
    # The merge lock key reads the delivery policy through git, which these
    # examples stub call-by-call; the lock itself is covered by merge_lock_spec.
    allow(WorkDefinitions).to receive(:merge_lock_key_for).and_return(nil)
    job.approve!(via: "operator")
    job.start_landing!
    job.save!
    workflow.start!
    workflow.save!
    step.start!
    step.save!
    run.start!
    run.save!

    allow(GithubClient).to receive(:for).and_call_original
    allow(GithubClient).to receive(:for).with(hash_including(repository: repository)).and_return(client)
    allow(client).to receive(:pull_request).and_return(pr)
    # The mergeability preflight records the base the landing graders ran on;
    # the merge step refuses to merge without it (NY10).
    job.update_columns(mergeability_base_sha: "base")
    allow(client).to receive(:branch_head_sha).and_return("base")
    workflow.set_artifact!("external_pr_head_sha", "abc123")
  end

  it "merges the external PR via GitHub and closes the job" do
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))

    described_class.new(run).call

    expect(client).to have_received(:merge_pull_request)
      .with("acme/widgets", 99, hash_including(merge_method: "rebase", sha: "abc123"))
    apply_pending_job_closures!
    expect(job.reload).to be_closed
    expect(job.closure_reason).to eq("external_pr_merged")
  end

  it "includes the repository slug and PR number in the commit title" do
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))

    described_class.new(run).call

    expect(client).to have_received(:merge_pull_request)
      .with(anything, anything, hash_including(commit_title: include("acme/widgets#99")))
  end

  it "pushes same-repository repair commits to the external PR head before merging" do
    workflow.set_artifact!("external_pr_head_repo", "acme/widgets")
    workflow.set_artifact!("external_pr_head_ref", "contributor-branch")
    workflow.set_artifact!("external_pr_head_sha", "abc123")
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))
    allow(client).to receive(:access_token).and_return("ghs_test")
    push_url = "https://x-access-token:ghs_test@github.com/acme/widgets.git"

    workspace = instance_double(WorkflowWorkspace, setup: true, path: Pathname.new("/tmp/external-pr-workspace"))
    rev_git = instance_double(GitRunner)
    push_git = instance_double(GitRunner)
    allow(GitRunner).to receive(:new).and_return(rev_git, push_git)
    allow(rev_git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/external-pr-workspace").and_return("def456\n")
    allow(push_git).to receive(:run)
    allow_any_instance_of(described_class).to receive(:workspace).and_return(workspace)

    described_class.new(run).call

    expect(push_git).to have_received(:run)
      .with(
        "push",
        "--force-with-lease=refs/heads/contributor-branch:abc123",
        push_url,
        "HEAD:refs/heads/contributor-branch",
        chdir: "/tmp/external-pr-workspace"
      )
    expect(client).to have_received(:merge_pull_request)
      .with("acme/widgets", 99, hash_including(sha: "def456"))
  end

  it "passes the graded external PR head SHA to GitHub so stale heads are rejected" do
    allow(client).to receive(:merge_pull_request) do
      allow(client).to receive(:pull_request).and_return(pr(head_sha: "moved"))
      raise Octokit::UnprocessableEntity.new(status: 422, body: { message: "Unrelated text" })
    end

    freeze_time do
      expect {
        described_class.new(run).call
      }.to have_enqueued_job(LandingQueueProcessorJob)
        .at(LandingQueueProcessor::MERGEABILITY_RECHECK_DELAY.from_now)
    end

    expect(client).to have_received(:merge_pull_request)
      .with("acme/widgets", 99, hash_including(sha: "abc123"))
    expect(job.reload).to be_approved
    expect(workflow.reload).to be_cancelled
  end

  it "defers and requeues landing when the external PR base moved after validation" do
    job.update!(mergeability_base_ref: "main", mergeability_base_sha: "validated-base")
    workflow.job.reload
    allow(client).to receive(:pull_request).and_return(pr(base_sha: "current-base"))
    allow(client).to receive(:branch_head_sha).with("acme/widgets", "main").and_return("current-base")
    allow(client).to receive(:merge_pull_request)

    freeze_time do
      expect {
        described_class.new(run).call
      }.to have_enqueued_job(LandingQueueProcessorJob)
        .at(LandingQueueProcessor::MERGEABILITY_RECHECK_DELAY.from_now)
    end

    expect(client).not_to have_received(:merge_pull_request)
    expect(job.reload).to be_approved
    expect(workflow.reload).to be_cancelled
    expect(workflow.artifact("landing_base_moved")).to include(
      "validated_base_sha" => "validated-base",
      "current_base_sha" => "current-base",
      "base_ref" => "main"
    )
  end

  # Regression: with trust_clean_rebase_grade on, a clean rebase onto a moved
  # base still threw the grade away, so every landing that another landing
  # beat to the merge graded again from scratch.
  it "merges on the carried grade when a trusted clean rebase lands on a moved base" do
    repository.update!(trust_clean_rebase_grade: true)
    job.update!(mergeability_base_ref: "main", mergeability_base_sha: "validated-base")
    workflow.job.reload
    workflow.set_artifact!("external_pr_head_ref", "contributor-branch")
    workflow.set_artifact!(
      LandingValidationCache::ARTIFACT_KEY,
      {
        "required_graders_passed" => true,
        "head_sha" => "abc123",
        "base_sha" => "validated-base",
        "base_ref" => "main",
        "grader_fingerprint" => "grader-fp",
        "changed_files_fingerprint" => "files-fp",
        "checked_at" => Time.current.iso8601
      }
    )
    rebase_result = AutoRebase::Result.new(
      true, "rebased", "advanced abc1234 → def5678",
      changed: true, pre_sha: "abc123", post_sha: "def5678", base_sha: "current-base"
    )
    allow(AutoRebase).to receive(:new).and_return(instance_double(AutoRebase, call: rebase_result))
    allow(client).to receive(:pull_request).and_return(pr(head_sha: "abc123", base_sha: "current-base"))
    allow(client).to receive(:branch_head_sha).with("acme/widgets", "main").and_return("current-base")
    stub_repository_tree_sha("def5678", "tree5678")
    stub_repository_tree_sha("current-base", "current-base-tree")
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))

    expect {
      described_class.new(run).call
    }.not_to have_enqueued_job(LandingQueueProcessorJob)

    expect(client).to have_received(:merge_pull_request)
      .with("acme/widgets", 99, hash_including(merge_method: "rebase", sha: "def5678"))
    expect(workflow.artifact(LandingValidationCache::ARTIFACT_KEY)).to include(
      "head_sha" => "def5678",
      "base_sha" => "current-base",
      "validation_source" => "final_clean_rebase"
    )
  end

  it "rebases and keeps merging a same-repository external PR when the moved base has the graded base's tree" do
    repository.update!(trust_clean_rebase_grade: true)
    stub_repository_tree_sha("current-base", "same-base-tree")
    job.update!(mergeability_base_ref: "main", mergeability_base_sha: "validated-base")
    workflow.job.reload
    workflow.set_artifact!("external_pr_head_ref", "contributor-branch")
    workflow.set_artifact!(
      LandingValidationCache::ARTIFACT_KEY,
      {
        "required_graders_passed" => true,
        "head_sha" => "abc123",
        "base_sha" => "validated-base",
        "base_tree_sha" => "same-base-tree",
        "base_ref" => "main",
        "grader_fingerprint" => "grader-fp",
        "changed_files_fingerprint" => "files-fp",
        "checked_at" => Time.current.iso8601
      }
    )
    rebase_result = AutoRebase::Result.new(
      true,
      "rebased",
      "advanced abc1234 → def5678",
      changed: true,
      pre_sha: "abc123",
      post_sha: "def5678",
      base_sha: "current-base"
    )
    allow(AutoRebase).to receive(:new).and_return(instance_double(AutoRebase, call: rebase_result))
    allow(client).to receive(:pull_request).and_return(pr(head_sha: "abc123", base_sha: "current-base"))
    allow(client).to receive(:branch_head_sha).with("acme/widgets", "main").and_return("current-base")
    stub_repository_tree_sha("def5678", "tree5678")
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))

    expect {
      described_class.new(run).call
    }.not_to have_enqueued_job(LandingQueueProcessorJob)

    expect(AutoRebase).to have_received(:new).with(job, base_branch: "main", branch_name: "contributor-branch")
    expect(client).to have_received(:merge_pull_request)
      .with("acme/widgets", 99, hash_including(merge_method: "rebase", sha: "def5678"))
    apply_pending_job_closures!
    expect(job.reload).to be_closed
    expect(workflow.artifact("external_pr_head_sha")).to eq("def5678")
    expect(workflow.artifact(LandingValidationCache::ARTIFACT_KEY)).to include(
      "head_sha" => "def5678",
      "base_sha" => "current-base",
      "validation_source" => "final_clean_rebase"
    )
  end

  it "does not stale-push the workflow workspace after a trusted clean base-move rebase already published the head" do
    repository.update!(trust_clean_rebase_grade: true)
    job.update!(mergeability_base_ref: "main", mergeability_base_sha: "validated-base")
    workflow.job.reload
    workflow.set_artifact!("external_pr_head_repo", "acme/widgets")
    workflow.set_artifact!("external_pr_head_ref", "contributor-branch")
    # A grade the rebase may carry: the moved base has the graded base's tree.
    workflow.set_artifact!(
      LandingValidationCache::ARTIFACT_KEY,
      {
        "required_graders_passed" => true, "head_sha" => "abc123",
        "base_sha" => "validated-base", "base_tree_sha" => "same-base-tree", "base_ref" => "main",
        "grader_fingerprint" => "grader-fp", "changed_files_fingerprint" => "files-fp",
        "checked_at" => Time.current.iso8601
      }
    )
    stub_repository_tree_sha("current-base", "same-base-tree")
    rebase_result = AutoRebase::Result.new(
      true,
      "rebased",
      "advanced abc1234 → def5678",
      changed: true,
      pre_sha: "abc123",
      post_sha: "def5678",
      base_sha: "current-base"
    )
    allow(AutoRebase).to receive(:new).and_return(instance_double(AutoRebase, call: rebase_result))
    allow(client).to receive(:pull_request).and_return(pr(head_sha: "abc123", base_sha: "current-base"))
    allow(client).to receive(:branch_head_sha).with("acme/widgets", "main").and_return("current-base")
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))

    workspace = instance_double(WorkflowWorkspace, setup: true, path: Pathname.new("/tmp/external-pr-workspace"))
    rev_git = instance_double(GitRunner)
    push_git = instance_double(GitRunner)
    allow(GitRunner).to receive(:new).and_return(rev_git, push_git)
    allow(rev_git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/external-pr-workspace").and_return("abc123\n")
    allow(push_git).to receive(:run)
    allow_any_instance_of(described_class).to receive(:workspace).and_return(workspace)

    described_class.new(run).call

    expect(push_git).not_to have_received(:run)
    expect(client).to have_received(:merge_pull_request)
      .with("acme/widgets", 99, hash_including(merge_method: "rebase", sha: "def5678"))
    apply_pending_job_closures!
    expect(job.reload).to be_closed
    expect(workflow.artifact("external_pr_head_sha")).to eq("def5678")
  end

  it "rebases and retries the repair-commit push when the remote branch advanced during landing" do
    workflow.set_artifact!("external_pr_head_repo", "acme/widgets")
    workflow.set_artifact!("external_pr_head_ref", "contributor-branch")
    workflow.set_artifact!("external_pr_head_sha", "abc123")
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))
    allow(client).to receive(:access_token).and_return("ghs_test")
    push_url = "https://x-access-token:ghs_test@github.com/acme/widgets.git"

    workspace = instance_double(WorkflowWorkspace, setup: true, path: Pathname.new("/tmp/external-pr-workspace"))
    rev_git = instance_double(GitRunner)
    push_git = instance_double(GitRunner)
    remote_rev_git = instance_double(GitRunner)
    rebased_rev_git = instance_double(GitRunner)
    allow(GitRunner).to receive(:new).and_return(rev_git, push_git, remote_rev_git, rebased_rev_git)
    allow_any_instance_of(described_class).to receive(:workspace).and_return(workspace)

    allow(rev_git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/external-pr-workspace").and_return("def456\n")
    allow(remote_rev_git).to receive(:run).with(
      "rev-parse", "refs/remotes/origin/contributor-branch",
      chdir: "/tmp/external-pr-workspace"
    ).and_return("remote789\n")
    allow(rebased_rev_git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/external-pr-workspace").and_return("def999\n")

    reject_error = GitRunner::GitError.new(
      [ "push", push_url, "HEAD:refs/heads/contributor-branch" ], 1,
      "! [rejected] HEAD -> contributor-branch (fetch first)", kind: :push_rejected
    )

    expect(push_git).to receive(:run).with(
      "push", "--force-with-lease=refs/heads/contributor-branch:abc123",
      push_url, "HEAD:refs/heads/contributor-branch",
      chdir: "/tmp/external-pr-workspace"
    ).ordered.and_raise(reject_error)
    expect(push_git).to receive(:run).with(
      "fetch", push_url, "+refs/heads/contributor-branch:refs/remotes/origin/contributor-branch",
      chdir: "/tmp/external-pr-workspace"
    ).ordered
    expect(push_git).to receive(:run).with(
      "rebase", "refs/remotes/origin/contributor-branch",
      chdir: "/tmp/external-pr-workspace"
    ).ordered
    expect(push_git).to receive(:run).with(
      "push", "--force-with-lease=refs/heads/contributor-branch:remote789",
      push_url, "HEAD:refs/heads/contributor-branch",
      chdir: "/tmp/external-pr-workspace"
    ).ordered

    described_class.new(run).call

    expect(client).to have_received(:merge_pull_request)
      .with("acme/widgets", 99, hash_including(sha: "def999"))
    apply_pending_job_closures!
    expect(job.reload).to be_closed
    expect(job.closure_reason).to eq("external_pr_merged")
  end

  it "raises a branch-diverged failure when the rebase after a rejected repair-commit push conflicts" do
    workflow.set_artifact!("external_pr_head_repo", "acme/widgets")
    workflow.set_artifact!("external_pr_head_ref", "contributor-branch")
    workflow.set_artifact!("external_pr_head_sha", "abc123")
    allow(client).to receive(:access_token).and_return("ghs_test")
    push_url = "https://x-access-token:ghs_test@github.com/acme/widgets.git"

    workspace = instance_double(WorkflowWorkspace, setup: true, path: Pathname.new("/tmp/external-pr-workspace"))
    rev_git = instance_double(GitRunner)
    push_git = instance_double(GitRunner)
    remote_rev_git = instance_double(GitRunner)
    allow(GitRunner).to receive(:new).and_return(rev_git, push_git, remote_rev_git)
    allow_any_instance_of(described_class).to receive(:workspace).and_return(workspace)

    allow(rev_git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/external-pr-workspace").and_return("def456\n")
    allow(remote_rev_git).to receive(:run).with(
      "rev-parse", "refs/remotes/origin/contributor-branch",
      chdir: "/tmp/external-pr-workspace"
    ).and_return("remote789\n")

    reject_error = GitRunner::GitError.new(
      [ "push", push_url, "HEAD:refs/heads/contributor-branch" ], 1,
      "! [rejected] HEAD -> contributor-branch (fetch first)", kind: :push_rejected
    )
    rebase_conflict_error = GitRunner::GitError.new(
      [ "rebase", "refs/remotes/origin/contributor-branch" ], 1,
      "CONFLICT (content): Merge conflict in lib/example.rb"
    )

    allow(push_git).to receive(:run).with(
      "push", "--force-with-lease=refs/heads/contributor-branch:abc123",
      push_url, "HEAD:refs/heads/contributor-branch",
      chdir: "/tmp/external-pr-workspace"
    ).and_raise(reject_error)
    allow(push_git).to receive(:run).with(
      "fetch", push_url, "+refs/heads/contributor-branch:refs/remotes/origin/contributor-branch",
      chdir: "/tmp/external-pr-workspace"
    )
    allow(push_git).to receive(:run).with(
      "rebase", "refs/remotes/origin/contributor-branch",
      chdir: "/tmp/external-pr-workspace"
    ).and_raise(rebase_conflict_error)
    allow(push_git).to receive(:run).with("rebase", "--abort", chdir: "/tmp/external-pr-workspace")

    expect {
      described_class.new(run).call
    }.to raise_error(Steps::ExternalPrMerge::RemoteBranchAdvancedRebaseConflict)

    expect(step.reload.details).to include(
      "failure_code" => "remote_branch_advanced_rebase_conflict",
      "problem_code" => "branch_diverged"
    )
  end

  it "raises StepFailed instead of merging when the prepared head SHA is missing" do
    workflow.set_artifact!("external_pr_head_sha", nil)
    allow(client).to receive(:merge_pull_request)

    expect {
      described_class.new(run).call
    }.to raise_error(Steps::Base::StepFailed, /missing prepared external PR head SHA/)

    expect(client).not_to have_received(:merge_pull_request)
  end

  it "raises StepFailed when GitHub does not confirm the merge" do
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: false))

    expect {
      described_class.new(run).call
    }.to raise_error(Steps::Base::StepFailed, /did not report PR #99 as merged/)
  end

  it "cancels the workflow and closes the job as merged when the PR is already merged" do
    allow(client).to receive(:pull_request).and_return(pr(state: "closed", merged: true))

    described_class.new(run).call

    expect(workflow.reload).to be_cancelled
    apply_pending_job_closures!
    expect(job.reload).to be_closed
    expect(job.closure_reason).to eq("external_pr_merged")
  end

  it "cancels the workflow and closes the job as closed when the PR was closed without merging" do
    allow(client).to receive(:pull_request).and_return(pr(state: "closed", merged: false))

    described_class.new(run).call

    expect(workflow.reload).to be_cancelled
    apply_pending_job_closures!
    expect(job.reload).to be_closed
    expect(job.closure_reason).to eq("external_pr_closed")
  end

  it "defers landing and cancels the workflow on transient GitHub errors" do
    allow(client).to receive(:merge_pull_request)
      .and_raise(Octokit::ServiceUnavailable.new(status: 503, body: "unavailable"))

    described_class.new(run).call

    expect(job.reload).to be_approved
    expect(workflow.reload).to be_cancelled
  end

  it "raises StepFailed on a non-retryable GitHub API error" do
    allow(client).to receive(:merge_pull_request)
      .and_raise(Octokit::UnprocessableEntity.new(status: 422, body: { message: "Merge conflict" }))

    expect {
      described_class.new(run).call
    }.to raise_error(Steps::Base::StepFailed) { |error| expect(error.cause).to be_a(Octokit::UnprocessableEntity) }
  end

  it "fails when a race-sounding refusal arrives but the PR head and state are unchanged" do
    allow(client).to receive(:merge_pull_request).and_raise(
      Octokit::UnprocessableEntity.new(status: 422, body: { message: "Head branch was modified. Review and try the merge again." })
    )

    expect { described_class.new(run).call }.to raise_error(Steps::Base::StepFailed) { |error| expect(error.cause).to be_a(Octokit::UnprocessableEntity) }
  end

  it "raises StepFailed on MethodNotAllowed (e.g. repo doesn't support rebase merges)" do
    allow(client).to receive(:merge_pull_request)
      .and_raise(Octokit::MethodNotAllowed.new(status: 405, body: { message: "Rebase merging not allowed" }))

    expect {
      described_class.new(run).call
    }.to raise_error(Steps::Base::StepFailed) { |error| expect(error.cause).to be_a(Octokit::MethodNotAllowed) }
  end
end
