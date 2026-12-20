require "rails_helper"

RSpec.describe "Coworker one-off background runtime concurrency", :ci_only do
  self.use_transactional_tests = false

  before do
    PluginRecord.find_or_create_by!(name: "coworkers").update!(enabled: true, disableable: true)
    enable_coding_mode!
    register_stub_runtime_provider!
    @owner = Factories.user
    @home_repository = Factories.repository(user: @owner, owner: "acme", name: "coworker-home")
    @product_repository = Factories.repository(user: @owner, owner: "acme", name: "product")
    @coworker = Coworkers::Coworker.create!(
      owner_user: @owner, name: "Maya", handle: "maya-runtime-race",
      workspace_repo: @home_repository.remote_url
    )
    @main_chat = ChatSession.create!(user: @owner, repository: @home_repository, title: "Maya")
    @side_chat = ChatSession.create!(user: @owner, repository: @home_repository, title: "Product QA")
    @side_chat.chat_attachments.create!(attachable: @product_repository)
    Coworkers::Chat.create!(coworker: @coworker, chat_session: @main_chat, role: "main")
    Coworkers::Chat.create!(coworker: @coworker, chat_session: @side_chat, role: "side")
    @job = Job.create!(
      user: @owner, repository: @home_repository, kind: "coworker_task", priority: "low",
      origin: "coworkers", origin_id: @coworker.id.to_s,
      issue_title: "Test the product", issue_body: "Start its runtime."
    )
    @workflow = Coworkers::Workflow.instantiate(job: @job, artifacts: {
      Coworkers::BackgroundRunDestination::ARTIFACT => @side_chat.id
    })
    @run = Run.create!(
      job: @job, user: @owner, step: @workflow.steps.find_by!(kind: "coworker_run"),
      trigger_kind: "coworker_run", agent_provider: "codex"
    )
    allow_runtime_start
    @data_root = Pathname.new(Dir.mktmpdir("coworker-runtime-race"))
    allow(ChatWorkspace).to receive(:data_root).and_return(@data_root)
  end

  after do
    Syrus::PluginRegistry.reset!
    FileUtils.rm_rf(@data_root) if @data_root
    PermissionRule.where(owner_user_id: @owner.id).delete_all if @owner&.persisted?
    @job&.destroy! if @job&.persisted?
    @main_chat&.destroy! if @main_chat&.persisted?
    @side_chat&.destroy! if @side_chat&.persisted?
    @coworker&.destroy! if @coworker&.persisted?
    # Destroying a coworker retires its handle rather than freeing it, and
    # this spec runs outside a transaction: without this the next run cannot
    # claim the handle again.
    Handle.where(handle: "maya-runtime-race").delete_all
    @product_repository&.destroy! if @product_repository&.persisted?
    @home_repository&.destroy! if @home_repository&.persisted?
    complete_memory_offboarding!(@owner) if @owner&.persisted?
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "converges overlapping starts on one checkout, session, and provider resource" do
    workspace = ChatWorkspace.repo_path_for(@side_chat, @product_repository)
    lock_path = ChatWorkspace.path_for(@side_chat).join(".locks", "repository-#{@product_repository.id}.lock")
    FileUtils.mkdir_p(lock_path.dirname)
    coordinator_lock = File.open(lock_path, File::RDWR | File::CREAT, 0o600)
    coordinator_lock.flock(File::LOCK_EX)
    lock_attempted = Queue.new
    lock_barrier_mutex = Mutex.new
    lock_barrier = ConditionVariable.new
    lock_attempt_count = 0
    provider_entered = Queue.new
    provider_calls = Queue.new
    release_provider = Queue.new
    results = Queue.new
    errors = Queue.new

    original_file_open = File.method(:open)
    allow(File).to receive(:open).and_call_original
    allow(File).to receive(:open).with(lock_path, File::RDWR | File::CREAT, 0o600) do |*arguments, &block|
      original_file_open.call(*arguments) do |lock|
        lock_proxy = Object.new
        lock_proxy.define_singleton_method(:flock) do |operation|
          if operation == File::LOCK_EX
            lock_barrier_mutex.synchronize do
              lock_attempt_count += 1
              lock_attempted << true
              if lock_attempt_count == 2
                coordinator_lock.flock(File::LOCK_UN)
                lock_barrier.broadcast
              else
                lock_barrier.wait(lock_barrier_mutex)
              end
            end
          end
          lock.flock(operation)
        end
        block.call(lock_proxy)
      end
    end
    allow(ChatWorkspace).to receive(:attach_repository!).with(@side_chat, @product_repository) do
      FileUtils.mkdir_p(workspace.join(".git"))
      workspace
    end
    allow(ChatWorkspace).to receive(:runtime_workspace_path_for)
      .with(@side_chat, @product_repository, ownership_scope: @job).and_return(workspace)
    allow(ChatWorkspace).to receive(:refresh_runtime_source!)
      .with(@side_chat, @product_repository, ownership_scope: @job).and_return(
        workspace_path: workspace.to_s, source_revision: "product-sha",
        source_target_ref: "main", source_target_revision: "product-sha"
      )
    allow_any_instance_of(stub_runtime_provider_class).to receive(:start_session) do
      provider_calls << true
      provider_entered << true
      release_provider.pop
      { workspace_ref: workspace.to_s, pid: 123, port: 4000 }
    end

    ready = Queue.new
    start = Queue.new
    threads = 2.times.map do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          start.pop
          response = Mcp::Tools::RuntimeStartTool.call(
            provider: "stub", repository_slug: @product_repository.slug,
            server_context: { run_id: @run.id }
          )
          results << response
        rescue StandardError => error
          errors << error
        end
      end
    end
    threads.size.times { ready.pop }
    threads.size.times { start << true }
    2.times { Timeout.timeout(5) { lock_attempted.pop } }
    Timeout.timeout(5) do
      sleep 0.01 while provider_entered.empty? && errors.empty?
    end
    raise errors.pop unless errors.empty?
    provider_entered.pop
    coordinator_lock.close

    # The overlapping caller observes the durable in-progress session while
    # the first provider start is deliberately held at the synchronization point.
    first_response = Timeout.timeout(5) { results.pop }
    release_provider << true
    threads.each(&:join)
    raise errors.pop unless errors.empty?
    responses = [ first_response, results.pop ]

    payloads = responses.map do |response|
      expect(response).not_to be_error
      JSON.parse(response.content.first.fetch(:text))
    end
    expect(payloads.map { |payload| payload.fetch("id") }.uniq.one?).to be(true)
    expect(@side_chat.runtime_sessions.reload).to contain_exactly(
      have_attributes(repository: @product_repository, workspace_ref: workspace.to_s)
    )
    expect(@main_chat.runtime_sessions).to be_empty
    expect(ChatWorkspace).to have_received(:attach_repository!).once
    expect(provider_calls.size).to eq(1)
    expect(workspace.join(".git")).to be_directory
  ensure
    coordinator_lock&.flock(File::LOCK_UN) unless coordinator_lock&.closed?
    coordinator_lock&.close unless coordinator_lock&.closed?
  end

  private

  def allow_runtime_start
    descriptor = McpToolRegistry.entries(surface: :coworker)
      .find { |entry| entry.tool == Mcp::Tools::RuntimeStartTool }.descriptor
    PermissionRule.create!(
      owner_user: @owner, created_by_user: @owner, updated_by_user: @owner,
      subject_selector_type: "agent", subject_selector_id: @coworker.id.to_s,
      subject_role_keys: [], capability: descriptor.capability, operation: descriptor.operation,
      resource_type: descriptor.resource_scope.type.to_s, resource_scope: {}, constraints: {},
      policy: "allow", policy_layer: "agent", source: "operator", provenance: {}
    )
  end
end
