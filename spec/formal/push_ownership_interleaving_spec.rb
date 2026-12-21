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
    events = Queue.new

    run_concurrent_writers([
      ->(barrier) {
        workspace = ChatWorkspace.allocate
        workspace.instance_variable_set(:@chat_session, ChatSession.find(@chat_session.id))
        workspace.send(:with_chat_push_ownership!, @repository, @branch) do
          barrier.wait(:claim_checked)
          events << :push_finished
        end
      },
      ->(barrier) {
        barrier.wait(:claim_checked)
        Job.find(@job.id).update!(linked_chat_id: nil, state: "implemented")
        events << :claim_released
      }
    ])

    expect(2.times.map { events.pop }).to eq(%i[push_finished claim_released])
    expect(@job.reload).to have_attributes(linked_chat_id: nil, state: "implemented")
  end

  it "keeps the chat's recorded branch stable until its branch push finishes" do
    events = Queue.new

    run_concurrent_writers([
      ->(barrier) {
        workspace = ChatWorkspace.allocate
        workspace.instance_variable_set(:@chat_session, ChatSession.find(@chat_session.id))
        workspace.send(:with_chat_push_ownership!, @repository, @branch) do
          barrier.wait(:branch_checked)
          events << :push_finished
        end
      },
      ->(barrier) {
        barrier.wait(:branch_checked)
        ChatSession.find(@chat_session.id).update!(coding_checkout_branch: "syrus/issue-43-next")
        events << :branch_reassigned
      }
    ])

    expect(2.times.map { events.pop }).to eq(%i[push_finished branch_reassigned])
    expect(@chat_session.reload.coding_checkout_branch).to eq("syrus/issue-43-next")
  end

  it "keeps the default-branch classification stable until the branch push finishes" do
    events = Queue.new
    branch = @branch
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
            events << :push_finished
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
        Repository.find(@repository.id).update!(default_branch: @branch)
        events << :default_reassigned
      }
    ])

    expect(2.times.map { events.pop }).to eq(%i[push_finished default_reassigned])
    expect(@repository.reload.default_branch).to eq(@branch)
  end

  def mysql?
    ActiveRecord::Base.connection.adapter_name == "Mysql2"
  end
end
