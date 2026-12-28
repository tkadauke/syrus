require "rails_helper"

RSpec.describe "Branch deletion fence interleavings", :ci_only do
  self.use_transactional_tests = false

  before do
    skip "SQLite does not implement row-level SELECT FOR UPDATE locking" unless mysql?

    @user = Factories.user(email_address: "branch-fence-race@example.com", github_token: "ghp_test")
    @repository = Factories.repository(user: @user)
    @job = Factories.job(user: @user, repository: @repository, branch_name: "syrus/fenced-branch")
    @job.runs.update_all(head_sha: "head-sha")
    @job.workflows.update_all(state: "failed")
    @job.update_column(:state, "closed")
  end

  after do
    next unless mysql?

    Job.find_by(id: @child_id)&.destroy!
    @job&.destroy!
    @repository&.destroy!
    complete_memory_offboarding!(@user) if @user
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "restores the recorded head before concurrent work may use a deleted branch" do
    remote = { sha: "head-sha" }
    mutex = Mutex.new
    client = instance_double(GithubClient)
    allow(client).to receive(:branch_head_sha) { mutex.synchronize { remote[:sha] } }
    allow(client).to receive(:delete_branch) do
      mutex.synchronize { remote[:sha] = nil }
      true
    end
    allow(client).to receive(:create_branch_at_sha) do |_slug, _branch, sha|
      mutex.synchronize { remote[:sha] = sha }
      true
    end
    allow(GithubClient).to receive(:for).and_return(client)

    outcomes = Queue.new
    run_concurrent_writers([
      ->(barrier) {
        allow(client).to receive(:list_open_pull_requests) do
          barrier.wait(:after_safety_check)
          []
        end
        result = BranchCleanup::Reconciler.new(
          repository: @repository, user: @user, branch_name: @job.branch_name,
          recorded_sha: @job.head_sha, require_recorded_sha: true, owner_job: Job.find(@job.id)
        ).call
        outcomes << result.status
      },
      ->(barrier) {
        barrier.wait(:after_safety_check)
        child = Factories.job_record(
          user: User.find(@user.id), repository: Repository.find(@repository.id),
          issue_number: 43, parent_job: Job.find(@job.id), branch_name: "syrus/fenced-child"
        )
        @child_id = child.id
        outcomes << :stacked
      }
    ])

    expect(2.times.map { outcomes.pop }).to contain_exactly(:deleted, :stacked)
    expect(mutex.synchronize { remote[:sha] }).to eq("head-sha")
    expect(@job.reload).to have_attributes(branch_deleted_at: nil, branch_deletion_claimed_at: nil)
  end

  def mysql?
    ActiveRecord::Base.connection.adapter_name == "Mysql2"
  end
end
