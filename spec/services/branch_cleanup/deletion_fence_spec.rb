require "rails_helper"

RSpec.describe BranchCleanup::DeletionFence do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user:, owner: "acme", name: "widgets") }
  let(:job) do
    Factories.job_with_run(user:, repository:, branch_name: "syrus/restore-me").tap do |record|
      record.runs.update_all(head_sha: "head-sha")
      record.workflows.update_all(state: "failed")
      record.update_columns(state: "closed", branch_deleted_at: 1.minute.ago)
    end
  end
  let(:client) { GithubClient.for_user(user, repository:) }
  let(:refs) { "https://api.github.com/repos/acme/widgets/git/refs" }
  let(:head) { "#{refs}/heads/syrus/restore-me" }
  let(:restore) { stub_request(:post, refs).with(body: { ref: "refs/heads/syrus/restore-me", sha: "head-sha" }) }

  before do
    stub_request(:get, head).to_return_json(body: { object: { sha: nil } })
    restore.to_return_json(status: 201, body: { object: { sha: "head-sha" } })
  end

  it "claims and resolves a specialized lifecycle deletion" do
    deletion = stub_request(:delete, head).to_return(status: 204)
    job.update_columns(branch_deleted_at: nil, branch_deleted_sha: nil)

    expect(described_class.delete!(job:, client:)).to be(true)

    expect(deletion).to have_been_requested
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
    stub_request(:get, head).to_return(status: 404)

    expect(described_class.delete!(job:, client:)).to be(true)

    expect(a_request(:delete, head)).not_to have_been_made
    expect(job.reload.branch_deleted_at).to be_present
  end

  it "restores a deleted branch at the recorded head before returning" do
    expect(described_class.ensure_present!(job:, client:)).to eq(:restored)

    expect(restore).to have_been_requested
    expect(job.reload.branch_deleted_at).to be_nil
  end

  it "refuses to release work when a concurrent actor recreated the branch at another SHA" do
    stub_request(:post, refs).to_return(status: 422)
    stub_request(:get, head).to_return_json(body: { object: { sha: "unexpected-sha" } })

    expect { described_class.ensure_present!(job:, client:) }
      .to raise_error(described_class::UnexpectedBranchHead)
    expect(job.reload).to have_attributes(branch_deleted_at: be_present)
  end

  it "recovers an expired claim when the remote ref still exists" do
    job.update_columns(
      branch_deleted_at: nil,
      branch_deletion_claimed_at: 6.minutes.ago,
      branch_deletion_claimed_sha: "head-sha"
    )
    stub_request(:get, head).to_return_json(body: { object: { sha: "head-sha" } })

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
    stub_request(:get, head).to_return_json(body: { object: { sha: "unexpected-sha" } })

    expect { described_class.ensure_present!(job:, client:) }
      .to raise_error(described_class::UnexpectedBranchHead)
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
    expect(restore).to have_been_requested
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
    expect(restore).to have_been_requested
  end

  it "restores a deleted prerequisite before recording a dependency on its branch" do
    dependent = Factories.job_record(user:, repository:, branch_name: "syrus/dependent")

    JobDependency.create!(job: dependent, depends_on_job: job, source: "manual", satisfaction_mode: "success")

    expect(job.reload.branch_deleted_at).to be_nil
    expect(restore).to have_been_requested
  end
end
