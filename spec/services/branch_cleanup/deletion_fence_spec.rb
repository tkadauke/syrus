require "rails_helper"

RSpec.describe BranchCleanup::DeletionFence do
  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) { Factories.repository(user:, owner: "acme", name: "widgets") }
  let(:job) do
    Factories.job(user:, repository:, branch_name: "syrus/restore-me").tap do |record|
      record.runs.update_all(head_sha: "head-sha")
      record.workflows.update_all(state: "failed")
      record.update_columns(state: "closed", branch_deleted_at: 1.minute.ago)
    end
  end
  let(:client) { instance_double(GithubClient, branch_head_sha: nil, create_branch_at_sha: true) }

  before { allow(GithubClient).to receive(:for).and_return(client) }

  it "claims and resolves a specialized lifecycle deletion" do
    allow(client).to receive(:delete_branch).and_return(true)
    job.update_columns(branch_deleted_at: nil, branch_deleted_sha: nil)

    expect(described_class.delete!(job:, client:)).to be(true)

    expect(client).to have_received(:delete_branch).with(repository.slug, job.branch_name)
    expect(job.reload).to have_attributes(
      branch_deleted_at: be_present,
      branch_deleted_sha: "head-sha",
      branch_deletion_claimed_at: nil,
      branch_deletion_claimed_sha: nil
    )
  end

  it "records an already-missing branch without requiring SHA evidence" do
    job.runs.update_all(head_sha: nil)
    job.update_columns(branch_deleted_at: nil, branch_deleted_sha: nil)
    allow(client).to receive(:branch_head_sha).and_raise(Octokit::NotFound)
    allow(client).to receive(:delete_branch)

    expect(described_class.delete!(job:, client:)).to be(true)

    expect(client).not_to have_received(:delete_branch)
    expect(job.reload.branch_deleted_at).to be_present
  end

  it "restores a deleted branch at the recorded head before returning" do
    expect(described_class.ensure_present!(job:, client:)).to eq(:restored)

    expect(client).to have_received(:create_branch_at_sha).with(repository.slug, job.branch_name, "head-sha")
    expect(job.reload.branch_deleted_at).to be_nil
  end

  it "refuses to release work when a concurrent actor recreated the branch at another SHA" do
    allow(client).to receive(:create_branch_at_sha).and_raise(Octokit::UnprocessableEntity)
    allow(client).to receive(:branch_head_sha).and_return("unexpected-sha")

    expect { described_class.ensure_present!(job:, client:) }
      .to raise_error(described_class::UnexpectedBranchHead, /expected head-sha, found unexpected-sha/)
    expect(job.reload).to have_attributes(branch_deleted_at: be_present)
  end

  it "recovers an expired claim when the remote ref still exists" do
    job.update_columns(
      branch_deleted_at: nil,
      branch_deletion_claimed_at: 6.minutes.ago,
      branch_deletion_claimed_sha: "head-sha"
    )
    allow(client).to receive(:branch_head_sha).and_return("head-sha")

    expect(described_class.ensure_present!(job:, client:)).to eq(:ready)
    expect(job.reload).to have_attributes(
      branch_deleted_at: nil,
      branch_deletion_claimed_at: nil,
      branch_deletion_claimed_sha: nil
    )
  end

  it "preserves an expired claim when the remote ref is at another SHA" do
    claimed_at = 6.minutes.ago
    job.update_columns(
      branch_deleted_at: nil,
      branch_deletion_claimed_at: claimed_at,
      branch_deletion_claimed_sha: "head-sha"
    )
    claimed_at = job.reload.branch_deletion_claimed_at
    allow(client).to receive(:branch_head_sha).and_return("unexpected-sha")

    expect { described_class.ensure_present!(job:, client:) }
      .to raise_error(described_class::UnexpectedBranchHead, /expected head-sha, found unexpected-sha/)
    expect(job.reload).to have_attributes(
      branch_deleted_at: nil,
      branch_deletion_claimed_at: claimed_at,
      branch_deletion_claimed_sha: "head-sha"
    )
  end

  it "recovers an expired claim by restoring a ref that the crashed deleter removed" do
    job.update_columns(
      branch_deleted_at: nil,
      branch_deletion_claimed_at: 6.minutes.ago,
      branch_deletion_claimed_sha: "head-sha"
    )

    expect(described_class.ensure_present!(job:, client:)).to eq(:restored)
    expect(client).to have_received(:create_branch_at_sha).with(repository.slug, job.branch_name, "head-sha")
    expect(job.reload).to have_attributes(
      branch_deleted_at: nil,
      branch_deletion_claimed_at: nil,
      branch_deletion_claimed_sha: nil
    )
  end

  it "restores a deleted parent before stacking a child on its branch" do
    child = Factories.job_record(user:, repository:, parent_job: job, branch_name: "syrus/child")

    expect(child.parent_job).to eq(job)
    expect(job.reload.branch_deleted_at).to be_nil
    expect(client).to have_received(:create_branch_at_sha).with(repository.slug, job.branch_name, "head-sha")
  end

  it "restores a deleted prerequisite before recording a dependency on its branch" do
    dependent = Factories.job_record(user:, repository:, branch_name: "syrus/dependent")

    JobDependency.create!(job: dependent, depends_on_job: job, source: "manual", satisfaction_mode: "success")

    expect(job.reload.branch_deleted_at).to be_nil
    expect(client).to have_received(:create_branch_at_sha).with(repository.slug, job.branch_name, "head-sha")
  end
end
