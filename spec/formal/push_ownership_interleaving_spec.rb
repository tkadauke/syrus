require "rails_helper"

RSpec.describe "Push ownership interleavings", :ci_only do
  self.use_transactional_tests = false

  before do
    skip "SQLite does not implement row-level SELECT FOR UPDATE locking" unless mysql?

    @user = Factories.user(email_address: "push-ownership-race@example.com", github_token: "ghp_test")
    @repository = Factories.repository(user: @user)
    @chat_session = ChatSession.create!(user: @user, repository: @repository, mode: "coding")
    @branch = "syrus/issue-42-owned"
    @chat_session.update!(coding_checkout_branch: @branch)
    @job = Factories.job(repository: @repository, branch_name: @branch)
    @job.update_columns(state: "coding", linked_chat_id: @chat_session.id)
  end

  after do
    next unless mysql?

    @job&.destroy!
    @chat_session&.destroy!
    @repository&.destroy!
    complete_memory_offboarding!(@user) if @user
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "keeps a Coding Mode claim live until the claimed branch push finishes" do
    race_push_against(@job) { |job| job.update!(linked_chat_id: nil, state: "implemented") }
    expect(@job.reload).to have_attributes(linked_chat_id: nil, state: "implemented")
  end

  it "keeps the chat's recorded branch stable until its branch push finishes" do
    race_push_against(@chat_session) { |chat| chat.update!(coding_checkout_branch: "syrus/issue-43-next") }
    expect(@chat_session.reload.coding_checkout_branch).to eq("syrus/issue-43-next")
  end

  it "keeps the default-branch classification stable until the branch push finishes" do
    race_push_against(@repository) { |repository| repository.update!(default_branch: @branch) }
    expect(@repository.reload.default_branch).to eq(@branch)
  end

  def race_push_against(record, &mutate)
    path = ChatWorkspace.repo_path_for(@chat_session, @repository)
    FileUtils.mkdir_p(path.join(".git"))
    git = GitRunner.new
    allow(ChatWorkspace).to receive(:git_value).and_return(@branch)
    allow(ChatWorkspace).to receive(:uncommitted_changes?).and_return(false)
    pushing = Queue.new
    release = Queue.new
    allow(git).to receive(:run) do |command, *args, **|
      case command
      when "branch" then @branch
      when "push"
        expect(args).to include("HEAD:refs/heads/#{@branch}")
        pushing << true
        release.pop
        ""
      else ""
      end
    end

    run_concurrent_writers([
      lambda do |_barrier|
        workspace = ChatWorkspace.new(ChatSession.find(@chat_session.id), git:)
        workspace.reclaim_coding_checkout!(Repository.find(@repository.id))
      ensure
        pushing.close
      end,
      lambda do |_barrier|
        expect(pushing.pop).to be(true), "checkout reclamation never reached the branch push"
        # Probe from another connection while Git is paused. NOWAIT reports
        # contention directly, even if the writer has just been scheduled.
        expect {
          record.class.transaction { record.class.lock("FOR UPDATE NOWAIT").find(record.id) }
        }.to raise_error(ActiveRecord::StatementInvalid) do |error|
          expect(error.cause.error_number).to be_in([ 3572, 1205 ]) # MySQL NOWAIT or MariaDB lock timeout
        end
        release << true
        mutate.call(record.class.find(record.id))
      ensure
        release.close
      end
    ], timeout: 60)
  end

  def mysql?
    ActiveRecord::Base.connection.adapter_name == "Mysql2"
  end
end
