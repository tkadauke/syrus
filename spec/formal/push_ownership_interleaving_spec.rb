require "rails_helper"

RSpec.describe "Push ownership interleavings", :ci_only do
  self.use_transactional_tests = false

  before do
    skip "SQLite does not implement row-level SELECT FOR UPDATE locking" unless mysql?

    @user = Factories.user(email_address: "push-ownership-race@example.com")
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
    mutation_attempted = Queue.new
    mutation_completed = Queue.new

    run_concurrent_writers([
      ->(barrier) {
        workspace = ChatWorkspace.allocate
        workspace.instance_variable_set(:@chat_session, ChatSession.find(@chat_session.id))
        workspace.send(:with_chat_push_ownership!, @repository, @branch) do
          barrier.wait(:claim_checked)
          expect_writer_blocked!(mutation_attempted, mutation_completed)
        end
      },
      ->(barrier) {
        barrier.wait(:claim_checked)
        job = Job.find(@job.id)
        mutation_attempted << true
        job.update!(linked_chat_id: nil, state: "implemented")
        mutation_completed << :claim_released
      }
    ])

    expect(mutation_completed.pop(true)).to eq(:claim_released)
    expect(@job.reload).to have_attributes(linked_chat_id: nil, state: "implemented")
  end

  it "keeps the chat's recorded branch stable until its branch push finishes" do
    mutation_attempted = Queue.new
    mutation_completed = Queue.new

    run_concurrent_writers([
      ->(barrier) {
        workspace = ChatWorkspace.allocate
        workspace.instance_variable_set(:@chat_session, ChatSession.find(@chat_session.id))
        workspace.send(:with_chat_push_ownership!, @repository, @branch) do
          barrier.wait(:branch_checked)
          expect_writer_blocked!(mutation_attempted, mutation_completed)
        end
      },
      ->(barrier) {
        barrier.wait(:branch_checked)
        chat_session = ChatSession.find(@chat_session.id)
        mutation_attempted << true
        chat_session.update!(coding_checkout_branch: "syrus/issue-43-next")
        mutation_completed << :branch_reassigned
      }
    ])

    expect(mutation_completed.pop(true)).to eq(:branch_reassigned)
    expect(@chat_session.reload.coding_checkout_branch).to eq("syrus/issue-43-next")
  end

  it "keeps the default-branch classification stable until the branch push finishes" do
    mutation_attempted = Queue.new
    mutation_completed = Queue.new
    branch = @branch
    assert_blocked = -> { expect_writer_blocked!(mutation_attempted, mutation_completed) }
    workspace_class = Class.new(ChatWorkspace)
    workspace_class.define_singleton_method(:git_value) { |_path, *_args| branch }
    workspace_class.define_singleton_method(:uncommitted_changes?) { |_path| false }

    run_concurrent_writers([
      ->(barrier) {
        git = GitRunner.new
        git.define_singleton_method(:run) do |*args, **_options|
          if args.first == "branch"
            "#{branch}\n"
          elsif args.first == "push"
            barrier.wait(:default_checked)
            assert_blocked.call
            ""
          else
            ""
          end
        end
        workspace = workspace_class.allocate
        workspace.instance_variable_set(:@chat_session, ChatSession.find(@chat_session.id))
        workspace.instance_variable_set(:@git, git)
        workspace.instance_variable_set(:@env, {})
        workspace.define_singleton_method(:authenticated_url) { |_repository| "https://push.example/repo.git" }
        workspace.define_singleton_method(:remote_wip_tag_exists?) { |_repository| false }

        workspace.send(:backup_coding_checkout!, Repository.find(@repository.id), Pathname("/workspace"), @branch)
      },
      ->(barrier) {
        barrier.wait(:default_checked)
        repository = Repository.find(@repository.id)
        mutation_attempted << true
        repository.update!(default_branch: @branch)
        mutation_completed << :default_reassigned
      }
    ])

    expect(mutation_completed.pop(true)).to eq(:default_reassigned)
    expect(@repository.reload.default_branch).to eq(@branch)
  end

  def expect_writer_blocked!(attempted, completed)
    attempted.pop
    expect { Timeout.timeout(0.2) { completed.pop } }.to raise_error(Timeout::Error)
  end

  def mysql?
    ActiveRecord::Base.connection.adapter_name == "Mysql2"
  end
end
