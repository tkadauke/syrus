require "rails_helper"

RSpec.describe BranchCleanup::Reconciler do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:refs) { "https://api.github.com/repos/acme/widgets/git/refs" }
  let(:heads) { %r{api\.github\.com/repos/acme/widgets/git/refs/heads/} }
  let(:pulls) { %r{api\.github\.com/repos/acme/widgets/pulls(?:\?|\z)} }

  def stub_head(sha)
    stub_request(:get, heads).to_return_json(body: { object: { sha: } })
  end

  before do
    stub_head("owned-sha")
    stub_request(:get, pulls).to_return_json(body: [])
    stub_request(:delete, heads).to_return(status: 204)
  end

  def reconcile(branch: "syrus/job-bundle-1", sha: "owned-sha", **options)
    described_class.new(repository: repository, user: user, branch_name: branch, recorded_sha: sha, **options).call
  end

  it "deletes a proven Syrus-owned branch" do
    expect(reconcile.status).to eq(:deleted)
    expect(a_request(:delete, "#{refs}/heads/syrus/job-bundle-1")).to have_been_made
  end

  it "holds a durable claim while GitHub processes an owned Job deletion" do
    job = Factories.job(user:, repository:, branch_name: "syrus/claimed").tap do |record|
      record.runs.update_all(head_sha: "owned-sha")
      record.workflows.update_all(state: "failed")
      record.update_column(:state, "closed")
    end
    stub_request(:delete, heads).to_return do
      expect(job.reload).to have_attributes(
        branch_deletion_claimed_at: be_present,
        branch_deletion_claimed_sha: "owned-sha"
      )
      { status: 204 }
    end

    expect(reconcile(branch: job.branch_name, owner_job: job).status).to eq(:deleted)
    expect(job.reload).to have_attributes(
      branch_deleted_at: be_present,
      branch_deleted_sha: "owned-sha",
      branch_deletion_claimed_at: nil,
      branch_deletion_claimed_sha: nil
    )
  end

  it "protects an ingested external PR branch even when it uses the Syrus namespace" do
    job = Job.create!(
      user: user,
      owner_user: user,
      repository: repository,
      kind: "external_pr",
      external_pr_number: 17,
      external_pr_fork: false,
      issue_number: nil,
      branch_name: "syrus/contributor-branch",
      state: "implemented",
      issue_title: "Contributor change"
    )
    job.update_columns(state: "closed", finished_at: Time.current)

    expect(reconcile(branch: job.branch_name, owner_job: job).status).to eq(:protected)
    expect(a_request(:delete, heads)).not_to have_been_made
  end

  it "treats an already missing ref as reconciled" do
    stub_head(nil)
    expect(reconcile.status).to eq(:deleted)
    expect(a_request(:delete, heads)).not_to have_been_made
  end

  it "records a GitHub 404 as deleted so the branch is restored before reuse" do
    job = Factories.job(user:, repository:, branch_name: "syrus/missing").tap do |record|
      record.runs.update_all(head_sha: "owned-sha")
      record.workflows.update_all(state: "failed")
      record.update_column(:state, "closed")
    end
    stub_request(:get, heads).to_return(status: 404)

    expect(reconcile(branch: job.branch_name, owner_job: job).status).to eq(:deleted)
    expect(job.reload).to have_attributes(branch_deleted_at: be_present, branch_deleted_sha: "owned-sha")

    stub_head("owned-sha")
    restore = stub_request(:post, refs).with(body: { ref: "refs/heads/#{job.branch_name}", sha: "owned-sha" }).to_return(status: 201)
    expect(BranchCleanup::DeletionFence.ensure_present!(job:)).to eq(:restored)
    expect(restore).to have_been_requested
  end

  it "protects a ref whose SHA moved" do
    stub_head("different-sha")
    expect(reconcile.status).to eq(:protected)
    expect(a_request(:delete, heads)).not_to have_been_made
  end

  it "protects open pull request heads and bases" do
    stub_request(:get, pulls).to_return_json(body: [ { head: { ref: "other" }, base: { ref: "syrus/job-bundle-1" } } ])
    expect(reconcile.status).to eq(:protected)
  end

  it "protects branches owned by active jobs, workflows, and merge trains" do
    active_job = Factories.job_record(user: user, repository: repository, branch_name: "syrus/live", state: "running")
    expect(reconcile(branch: active_job.branch_name).status).to eq(:protected)

    closed_job = Factories.job_record(user: user, repository: repository, branch_name: "syrus/workflow", state: "running")
    Workflow.create!(job: closed_job, trigger_kind: "initial", state: "running")
    closed_job.update_column(:state, "closed")
    expect(reconcile(branch: closed_job.branch_name).status).to eq(:protected)

    artifact_job = Factories.job_record(user: user, repository: repository, branch_name: "syrus/other", state: "running")
    artifact_workflow = Workflow.create!(job: artifact_job, trigger_kind: "initial", state: "running")
    artifact_workflow.set_artifact!(WorkflowWorkspace::REQUIRED_BRANCH_ARTIFACT, "syrus/required")
    expect(reconcile(branch: "syrus/required").status).to eq(:protected)

    MergeTrain.create!(repository: repository, priority: "medium", base_branch: repository.default_branch,
      integration_branch: "syrus/train", state: "grading")
    expect(reconcile(branch: "syrus/train").status).to eq(:protected)
  end

  it "protects a closed parent branch required by open stacked work" do
    parent = Factories.job_record(user: user, repository: repository, branch_name: "syrus/parent", state: "closed")
    Factories.job_record(user: user, repository: repository, branch_name: "syrus/child", state: "running", parent_job: parent)
    expect(reconcile(branch: parent.branch_name, owner_job: parent).status).to eq(:protected)
  end

  it "leaves API failures retryable" do
    stub_request(:get, pulls).to_return(status: 500)
    expect(reconcile.status).to eq(:failed)
    expect(a_request(:delete, heads)).not_to have_been_made
  end

  it "supports non-mutating dry runs" do
    expect(reconcile(dry_run: true).status).to eq(:candidate)
    expect(a_request(:delete, heads)).not_to have_been_made
  end
end
