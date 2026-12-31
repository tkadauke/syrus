require "rails_helper"

RSpec.describe Mcp::Tools::RuntimeStartTool, full_chat_access: :all do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }

  before do
    enable_coding_mode!
    register_stub_runtime_provider!
    allow(ChatWorkspace).to receive(:repo_path_for).and_call_original
    allow(ChatWorkspace).to receive(:refresh_runtime_source!).and_call_original
    allow(ChatWorkspace).to receive(:materialize_repository!).and_return(nil)
  end

  after { Syrus::PluginRegistry.reset! }

  def call(server_context: { chat_session: chat_session }, **arguments)
    described_class.call(server_context: server_context, **arguments)
  end

  def payload(response)
    JSON.parse(response.content.first[:text], symbolize_names: true)
  end

  def with_workspace
    Dir.mktmpdir do |dir|
      allow(ChatWorkspace).to receive(:repo_path_for).with(chat_session, repository).and_return(Pathname.new(dir))
      allow(ChatWorkspace).to receive(:refresh_runtime_source!).with(chat_session, repository).and_return(
        workspace_path: dir, source_revision: "current-sha", source_target_ref: "main", source_target_revision: "current-sha"
      )
      yield dir
    end
  end

  def stub_source_refresh(target_repository, workspace)
    allow(ChatWorkspace).to receive(:refresh_runtime_source!).with(chat_session, target_repository).and_return(
      workspace_path: workspace, source_revision: "current-sha",
      source_target_ref: target_repository.default_branch, source_target_revision: "current-sha"
    )
  end

  def acquire_lifecycle(session)
    RuntimeControlLease.acquire!(
      runtime_session: session, owner: "agent", owner_ref: "coding_mode_chat:#{chat_session.id}",
      mode: "lifecycle", reason: "start or revalidate"
    )
  end

  it "starts a session with an explicit provider and marks it primary and running" do
    with_workspace do |dir|
      response = call(provider: "stub")
      body = payload(response)

      expect(response).not_to be_error
      expect(body).to include(provider_key: "stub", display_name: "Stub Provider", state: "running", primary: true, workspace_ref: dir)
      expect(body[:capabilities]).to eq(stream: "screenshot", input: [ "pointer" ])

      session = RuntimeSession.find(body[:id])
      expect(session.chat_session).to eq(chat_session)
      expect(session.metadata).to include("pid" => 123, "port" => 4000)
      expect(body[:metadata]).to include(
        source_revision: "current-sha", source_target_ref: "main", source_target_revision: "current-sha"
      )
    end
  end

  describe "worker placement through the runtime relay" do
    let(:requirement) { { "os" => "macos", "runtime" => "ios_simulator" } }

    before do
      reqs = requirement
      allow(stub_runtime_provider_class).to receive(:worker_requirements).and_return(reqs)
    end

    def connect_worker(key, capabilities)
      link = RuntimeRelay::Hub::Link.new(authorized_key: key, transmit: ->(_json) { }, closer: ->(_reason) { })
      link.receive(RuntimeRelay::Protocol.encode(:ctl, :hello, worker_key: key, capabilities: capabilities))
      link
    end

    it "starts on a connected worker satisfying the requirement and records it as the owner" do
      connect_worker("linux-1", { "os" => [ "linux" ] })
      connect_worker("mac-1", { "os" => [ "macos" ], "runtime" => [ "ios_simulator" ] })
      received = nil
      allow_any_instance_of(stub_runtime_provider_class).to receive(:start_session) do |_provider, _workspace, config|
        received = config[:relay_worker_key]
        { pid: 123, port: 4000 }
      end

      with_workspace do
        expect(RuntimeRelay).to receive(:with_worker_resource_lock).with("mac-1").and_call_original
        body = payload(call(provider: "stub"))

        expect(body).to include(state: "running")
        expect(received).to eq("mac-1")
        expect(RuntimeSession.find(body[:id]).relay_worker_key).to eq("mac-1")
      end
    end

    it "fails clearly when no connected worker satisfies the requirement" do
      connect_worker("linux-1", { "os" => [ "linux" ] })

      with_workspace do
        response = call(provider: "stub")

        expect(response).to be_error
        expect(response.content.first[:text]).to include("no connected runtime relay worker satisfies")
      end
    end

    # Review steps tell missing relay infrastructure apart from a runtime that
    # failed to start, so the error has its own class.
    it "raises the no-capable-worker error when placing a session" do
      connect_worker("linux-1", { "os" => [ "linux" ] })
      session = RuntimeSession.create!(
        repository: repository, provider_key: "stub", display_name: "Stub", workspace_ref: "/tmp/x",
        capabilities: {}, state: "starting", metadata: {}
      )

      expect { RuntimeRelay.assign_relay_worker!(session, stub_runtime_provider_class, repository, {}) }
        .to raise_error(RuntimeRelay::NoCapableWorker, /no connected runtime relay worker satisfies/)
      expect(RuntimeRelay::NoCapableWorker.ancestors).to include(RuntimeSessionProviders::ConfigurationError)
    end
  end

  it "auto-detects a provider when none is given" do
    with_workspace do
      body = payload(call)

      expect(body[:provider_key]).to eq("stub")
    end
  end

  it "auto-detects from current source instead of an existing stale product runtime checkout" do
    product_repository = Factories.repository(user: user, owner: "acme", name: "product")
    chat_session.chat_attachments.create!(attachable: product_repository)

    Dir.mktmpdir do |source_workspace|
      runtime_workspace = File.join(source_workspace, "stale-runtime-checkout")
      FileUtils.mkdir_p(runtime_workspace)
      allow(ChatWorkspace).to receive(:repo_path_for)
        .with(chat_session, product_repository).and_return(Pathname.new(source_workspace))
      allow(ChatWorkspace).to receive(:runtime_workspace_path_for)
        .with(chat_session, product_repository).and_return(Pathname.new(runtime_workspace))
      stub_source_refresh(product_repository, runtime_workspace)
      expect(stub_runtime_provider_class).to receive(:detect)
        .with(product_repository, hash_including(workspace_path: source_workspace)).and_return(true)
      expect_any_instance_of(stub_runtime_provider_class).to receive(:start_session)
        .with(runtime_workspace, hash_including(workspace_path: runtime_workspace)).and_call_original

      body = payload(call(repository_slug: product_repository.slug))

      expect(body).to include(provider_key: "stub", state: "running", workspace_ref: runtime_workspace)
    end
  end

  it "starts against an explicitly selected attached repository and persists its runtime workspace" do
    product_repository = Factories.repository(user: user, owner: "acme", name: "product")
    chat_session.chat_attachments.create!(attachable: product_repository)

    Dir.mktmpdir do |runtime_workspace|
      allow(ChatWorkspace).to receive(:runtime_workspace_for!)
        .with(chat_session, product_repository).and_return(Pathname.new(runtime_workspace))
      allow(ChatWorkspace).to receive(:runtime_workspace_path_for)
        .with(chat_session, product_repository).and_return(Pathname.new(runtime_workspace))
      allow(ChatWorkspace).to receive(:refresh_runtime_source!)
        .with(chat_session, product_repository).and_return(
          workspace_path: runtime_workspace, source_revision: "product-sha",
          source_target_ref: "main", source_target_revision: "product-sha"
        )
      expect(ChatWorkspace).to receive(:materialize_repository!).with(chat_session, product_repository)
      expect_any_instance_of(stub_runtime_provider_class).to receive(:start_session)
        .with(runtime_workspace, hash_including(chat_session: chat_session, workspace_path: runtime_workspace))
        .and_call_original

      body = payload(call(provider: "stub", repository_slug: product_repository.slug))
      session = RuntimeSession.find(body[:id])

      expect(session.repository).to eq(product_repository)
      expect(session.workspace_ref).to eq(runtime_workspace)
    end
  end

  it "defaults to the sole attached repository" do
    with_workspace do
      body = payload(call(provider: "stub"))

      expect(RuntimeSession.find(body[:id]).repository).to eq(repository)
    end
  end

  it "requires a repository target when multiple repositories are attached" do
    other_repository = Factories.repository(user: user, owner: "acme", name: "other")
    chat_session.chat_attachments.create!(attachable: other_repository)

    response = call(provider: "stub")

    expect(response).to be_error
    expect(response.content.first[:text]).to include("multiple repositories are attached")
    expect(response.content.first[:text]).to include(repository.slug, other_repository.slug)
    expect(RuntimeSession.count).to eq(0)
  end

  it "accepts an attached repository id" do
    other_repository = Factories.repository(user: user, owner: "acme", name: "other")
    chat_session.chat_attachments.create!(attachable: other_repository)

    Dir.mktmpdir do |runtime_workspace|
      allow(ChatWorkspace).to receive(:runtime_workspace_for!)
        .with(chat_session, other_repository).and_return(Pathname.new(runtime_workspace))
      allow(ChatWorkspace).to receive(:runtime_workspace_path_for)
        .with(chat_session, other_repository).and_return(Pathname.new(runtime_workspace))
      stub_source_refresh(other_repository, runtime_workspace)

      body = payload(call(provider: "stub", repository_id: other_repository.id))

      expect(RuntimeSession.find(body[:id]).repository).to eq(other_repository)
    end
  end

  it "converges repeated slug and id starts on the same live repository session" do
    product_repository = Factories.repository(user: user, owner: "acme", name: "product")
    chat_session.chat_attachments.create!(attachable: product_repository)

    Dir.mktmpdir do |runtime_workspace|
      allow(ChatWorkspace).to receive(:runtime_workspace_for!)
        .with(chat_session, product_repository).and_return(Pathname.new(runtime_workspace))
      allow(ChatWorkspace).to receive(:runtime_workspace_path_for)
        .with(chat_session, product_repository).and_return(Pathname.new(runtime_workspace))
      stub_source_refresh(product_repository, runtime_workspace)
      expect_any_instance_of(stub_runtime_provider_class).to receive(:start_session).once.and_call_original

      first = payload(call(provider: "stub", repository_slug: product_repository.slug))
      session = RuntimeSession.find(first[:id])
      acquire_lifecycle(session)
      second = payload(call(provider: "stub", repository_id: product_repository.id))

      expect(second[:id]).to eq(first[:id])
      expect(RuntimeSession.where(repository: product_repository, provider_key: "stub").count).to eq(1)
      expect(session.reload).to have_attributes(workspace_ref: runtime_workspace, state: "running")
      expect(second[:metadata]).to include(port: 4000)
    end
  end

  it "rejects an accessible repository that is not attached" do
    unattached_repository = Factories.repository(user: user, owner: "acme", name: "unattached")

    response = call(provider: "stub", repository_id: unattached_repository.id)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("not attached")
  end

  it "rejects an attached repository that is inaccessible to the current user" do
    foreign_repository = Factories.repository(user: Factories.user, owner: "private", name: "foreign")
    chat_session.chat_attachments.create!(attachable: foreign_repository)

    response = call(provider: "stub", repository_id: foreign_repository.id)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("not attached", "not accessible")
  end

  it "rejects filesystem paths as repository slugs" do
    response = call(provider: "stub", repository_slug: "/tmp/product")

    expect(response).to be_error
    expect(response.content.first[:text]).to include("owner/name form")
  end

  it "rejects conflicting repository selectors" do
    response = call(provider: "stub", repository_id: repository.id, repository_slug: repository.slug)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("either `repository_id` or `repository_slug`")
  end

  it "uses the given name over the provider's display name" do
    with_workspace do
      body = payload(call(provider: "stub", name: "My Dev Server"))

      expect(body[:display_name]).to eq("My Dev Server")
    end
  end

  it "lets two attached repositories host separate sessions without changing the primary" do
    other_repository = Factories.repository(user: user, owner: "acme", name: "other")
    chat_session.chat_attachments.create!(attachable: other_repository)

    Dir.mktmpdir do |workspace|
      allow(ChatWorkspace).to receive(:runtime_workspace_for!).and_return(Pathname.new(workspace))
      allow(ChatWorkspace).to receive(:runtime_workspace_path_for).and_return(Pathname.new(workspace))
      stub_source_refresh(repository, workspace)
      stub_source_refresh(other_repository, workspace)
      first = payload(call(provider: "stub", repository_id: repository.id))
      second = payload(call(provider: "stub", repository_id: other_repository.id))

      expect(first[:primary]).to be true
      expect(second[:primary]).to be false
      expect(RuntimeSession.find(first[:id]).repository).to eq(repository)
      expect(RuntimeSession.find(second[:id]).repository).to eq(other_repository)
    end
  end

  it "returns an error for an unknown provider" do
    with_workspace do
      response = call(provider: "nonexistent")

      expect(response).to be_error
      expect(response.content.first[:text]).to include("Unknown runtime session provider")
    end
  end

  it "returns an error when no provider can be detected and none is given" do
    Dir.mktmpdir do |dir|
      allow(ChatWorkspace).to receive(:repo_path_for).with(chat_session, repository).and_return(Pathname.new(dir))
      allow(stub_runtime_provider_class).to receive(:detect).and_return(false)

      response = call

      expect(response).to be_error
      expect(response.content.first[:text]).to include("no runtime session provider detected")
    end
  end

  it "returns an actionable error when repository workspace materialization fails" do
    allow(ChatWorkspace).to receive(:repo_path_for).with(chat_session, repository).and_return(Pathname.new("/nonexistent/path"))
    allow(ChatWorkspace).to receive(:materialize_repository!).with(chat_session, repository)
      .and_raise(RuntimeSessionProviders::ConfigurationError, "could not clone product repository")

    response = call(provider: "stub")

    expect(response).to be_error
    expect(response.content.first[:text]).to include(
      "failed to prepare repository workspace for runtime",
      "could not clone product repository"
    )
  end

  it "marks the session failed when the provider raises while starting" do
    with_workspace do
      allow_any_instance_of(stub_runtime_provider_class).to receive(:start_session).and_raise("boom")

      response = call(provider: "stub")

      expect(response).to be_error
      expect(response.content.first[:text]).to include("boom")
      expect(RuntimeSession.last.state).to eq("failed")
      expect(RuntimeSession.last.last_error).to include("boom")
    end
  end

  it "bounds a caller timeout while fencing retries until the provider completes" do
    stub_const("RuntimeSessions::Operation::DEFAULT_TIMEOUT", 0.01.seconds)
    release = Queue.new

    with_workspace do
      allow_any_instance_of(stub_runtime_provider_class).to receive(:start_session) do
        release.pop
        { pid: 456, port: 4001 }
      end

      response = call(provider: "stub")
      session = RuntimeSession.last

      expect(response).not_to be_error
      expect(payload(response)).to include(
        id: session.id,
        state: "starting",
        operation: include(kind: "startup", state: "active", outcome: "provider_still_running"),
        next_action: {
          tool: "runtime_status",
          arguments: { session_id: session.id },
          instruction: a_string_including("until its state becomes running or failed")
        }
      )
      expect(session.reload).to have_attributes(state: "starting")
      expect(session.last_error).to be_nil
      expect(session.current_runtime_operation).to include("state" => "active", "outcome" => "provider_still_running")
      expect(Time.iso8601(session.current_runtime_operation.fetch("caller_timeout_at"))).to be <
        Time.iso8601(session.current_runtime_operation.fetch("deadline_at"))
      expect(session.runtime_operation_logs.map { |entry| entry.fetch("message") }).to include(a_string_including("started"), a_string_including("timed out"))

      retry_response = call(provider: "stub")
      expect(retry_response).not_to be_error
      expect(payload(retry_response)).to include(id: session.id, state: "starting")

      release << true
      Timeout.timeout(60) { sleep 0.01 until session.reload.current_runtime_operation["outcome"] == "late_succeeded" }
      expect(session).to have_attributes(state: "running", last_error: nil)
      expect(session.metadata).to include("pid" => 456, "port" => 4001)
    end
  end

  it "surfaces a provider failure that arrives after the caller timeout" do
    stub_const("RuntimeSessions::Operation::DEFAULT_TIMEOUT", 0.01.seconds)
    release = Queue.new

    with_workspace do
      allow_any_instance_of(stub_runtime_provider_class).to receive(:start_session) do
        release.pop
        raise RuntimeSessionProviders::ConfigurationError, "browser process exited during startup"
      end

      response = call(provider: "stub")
      session = RuntimeSession.last

      expect(response).not_to be_error
      expect(payload(response)).to include(id: session.id, state: "starting")

      release << true
      Timeout.timeout(60) { sleep 0.01 until session.reload.current_runtime_operation["outcome"] == "late_failed" }

      status = Mcp::Tools::RuntimeStatusTool.call(
        session_id: session.id, server_context: { chat_session: chat_session }
      )
      expect(status).not_to be_error
      expect(payload(status)).to include(
        id: session.id,
        state: "failed",
        last_error: a_string_including("browser process exited during startup"),
        operation: include(
          state: "completed", outcome: "late_failed",
          error: a_string_including("browser process exited during startup")
        )
      )
      expect(session.reload.runtime_operation_logs.map { |entry| entry.fetch("message") }).to include(
        a_string_including("late failed", "browser process exited during startup")
      )
    end
  end

  it "retries the existing failed session without duplicating its provider resource" do
    with_workspace do
      existing = RuntimeSession.create!(
        repository: repository, chat_session: chat_session, workspace_ref: ChatWorkspace.runtime_workspace_for!(chat_session, repository).to_s,
        provider_key: "stub", display_name: "Stub Provider", state: "failed", last_error: "timeout",
        metadata: { "source_revision" => "old-sha", "runtime_operation" => { "state" => "timed_out", "outcome" => "retryable_timeout" } }
      )
      acquire_lifecycle(existing)

      body = payload(call(provider: "stub"))

      expect(body[:id]).to eq(existing.id)
      expect(RuntimeSession.count).to eq(1)
      expect(existing.reload.state).to eq("running")
      expect(existing.metadata).to include("source_revision" => "current-sha")
    end
  end

  it "refreshes source before replacing a stopped session" do
    with_workspace do |workspace|
      stopped = RuntimeSession.create!(
        repository: repository, chat_session: chat_session, workspace_ref: workspace,
        provider_key: "stub", display_name: "Stub Provider", state: "stopped",
        metadata: { "source_revision" => "old-sha" }
      )

      body = payload(call(provider: "stub"))

      expect(body).to include(state: "running")
      expect(body[:id]).not_to eq(stopped.id)
      expect(body[:metadata]).to include(source_revision: "current-sha", source_target_ref: "main")
    end
  end

  it "restarts a live provider when refreshing advances its checkout" do
    with_workspace do |workspace|
      session = RuntimeSession.create!(
        repository: repository, chat_session: chat_session, workspace_ref: workspace,
        provider_key: "stub", display_name: "Stub Provider", state: "running",
        metadata: { "source_revision" => "old-sha" }
      )
      acquire_lifecycle(session)
      provider = stub_runtime_provider_class.new
      allow(stub_runtime_provider_class).to receive(:new).and_return(provider)
      expect(provider).to receive(:session_live?).with(session.id).and_return(true)
      expect(provider).to receive(:stop_session).with(session.id).ordered
      expect(provider).to receive(:start_session).ordered.and_return(pid: 456, port: 4001)

      body = payload(call(provider: "stub"))

      expect(body).to include(id: session.id, state: "running")
      expect(body[:control_lease]).to include(mode: "lifecycle", state: "released")
      expect(body[:metadata]).to include(source_revision: "current-sha", pid: 456)
    end
  end

  describe "source fingerprint change detection" do
    def stub_fingerprint(workspace, fingerprint)
      allow(ChatWorkspace).to receive(:refresh_runtime_source!).with(chat_session, repository).and_return(
        workspace_path: workspace, source_revision: "current-sha", source_fingerprint: fingerprint,
        source_target_ref: "main", source_target_revision: "current-sha"
      )
    end

    def live_session(workspace, metadata)
      RuntimeSession.create!(
        repository: repository, chat_session: chat_session, workspace_ref: workspace,
        provider_key: "stub", display_name: "Stub Provider", state: "running", metadata: metadata
      ).tap { |session| acquire_lifecycle(session) }
    end

    it "restarts a live provider when only the fingerprint changed (an uncommitted edit; HEAD is the same)" do
      with_workspace do |workspace|
        stub_fingerprint(workspace, "fp-after-edit")
        session = live_session(workspace, "source_revision" => "current-sha", "source_fingerprint" => "fp-before-edit")
        provider = stub_runtime_provider_class.new
        allow(stub_runtime_provider_class).to receive(:new).and_return(provider)
        expect(provider).to receive(:session_live?).with(session.id).and_return(true)
        expect(provider).to receive(:stop_session).with(session.id).ordered
        expect(provider).to receive(:start_session).ordered.and_return(pid: 456, port: 4001)

        body = payload(call(provider: "stub"))

        expect(body[:metadata]).to include(source_fingerprint: "fp-after-edit", source_revision: "current-sha")
      end
    end

    it "keeps a live provider running when the fingerprint is unchanged" do
      with_workspace do |workspace|
        stub_fingerprint(workspace, "fp-same")
        live_session(workspace, "source_revision" => "current-sha", "source_fingerprint" => "fp-same")
        provider = stub_runtime_provider_class.new
        allow(stub_runtime_provider_class).to receive(:new).and_return(provider)
        allow(provider).to receive(:session_live?).and_return(true)
        expect(provider).not_to receive(:stop_session)
        expect(provider).not_to receive(:start_session)

        expect(payload(call(provider: "stub"))).to include(state: "running")
      end
    end

    it "falls back to the revision for a session started before fingerprints existed" do
      with_workspace do |workspace|
        stub_fingerprint(workspace, "fp-new")
        live_session(workspace, "source_revision" => "old-sha")
        provider = stub_runtime_provider_class.new
        allow(stub_runtime_provider_class).to receive(:new).and_return(provider)
        allow(provider).to receive(:session_live?).and_return(true)
        expect(provider).to receive(:stop_session).ordered
        expect(provider).to receive(:start_session).ordered.and_return(pid: 1)

        payload(call(provider: "stub"))
      end
    end
  end

  it "fails startup actionably when source refresh fails" do
    with_workspace do
      allow(ChatWorkspace).to receive(:refresh_runtime_source!)
        .and_raise(RuntimeSessionProviders::ConfigurationError, "could not fetch main")
      expect_any_instance_of(stub_runtime_provider_class).not_to receive(:start_session)

      response = call(provider: "stub")

      expect(response).to be_error
      expect(response.content.first[:text]).to include("could not fetch main")
      expect(RuntimeSession.last).to have_attributes(state: "failed")
      expect(RuntimeSession.last.last_error).to include("could not fetch main")
    end
  end

  it "reports an already-active persisted startup instead of duplicating it after a caller timeout" do
    with_workspace do |workspace|
      session = RuntimeSession.create!(
        repository: repository, chat_session: chat_session, workspace_ref: workspace,
        provider_key: "stub", display_name: "Stub Provider", state: "starting",
        metadata: { "runtime_operation" => { "id" => "op-1", "kind" => "startup", "state" => "active", "deadline_at" => 1.minute.from_now.iso8601 } }
      )
      expect_any_instance_of(stub_runtime_provider_class).not_to receive(:start_session)

      response = call(provider: "stub")
      body = payload(response)

      expect(response).not_to be_error
      expect(body).to include(id: session.id, state: "starting")
      expect(body[:operation]).to include(id: "op-1", kind: "startup", state: "active")
      expect(body[:next_action]).to include(tool: "runtime_status", arguments: { session_id: session.id })
      expect(RuntimeSession.count).to eq(1)
    end
  end

  it "returns the polling action when a concurrent initial start wins operation serialization" do
    with_workspace do
      allow_any_instance_of(RuntimeSessions::Operation).to receive(:call) do
        session = RuntimeSession.last
        session.update!(metadata: {
          "runtime_operation" => {
            "id" => "winning-operation", "kind" => "startup", "state" => "active",
            "deadline_at" => 1.minute.from_now.iso8601
          }
        })
        raise RuntimeSessions::Operation::AlreadyActive
      end

      response = call(provider: "stub")
      body = payload(response)

      expect(response).not_to be_error
      expect(body).to include(id: RuntimeSession.last.id, state: "starting")
      expect(body[:operation]).to include(id: "winning-operation", kind: "startup", state: "active")
      expect(body[:next_action]).to include(
        tool: "runtime_status", arguments: { session_id: RuntimeSession.last.id }
      )
    end
  end

  # Starting reused any session that was not stopped, a running one included,
  # and started its provider again.
  it "reuses a genuinely live running session without starting its provider again" do
    with_workspace do |workspace|
      session = RuntimeSession.create!(
        repository: repository, chat_session: chat_session, workspace_ref: workspace,
        provider_key: "stub", display_name: "Stub Provider", state: "running",
        metadata: { "runtime_operation" => { "id" => "op-done", "kind" => "startup", "state" => "completed", "outcome" => "succeeded" } }
      )
      acquire_lifecycle(session)
      expect_any_instance_of(stub_runtime_provider_class).not_to receive(:start_session)

      body = payload(call(provider: "stub"))

      expect(body).to include(id: session.id, state: "running")
      expect(session.reload.current_runtime_operation).to include("kind" => "startup", "outcome" => "succeeded")
    end
  end


  it "requires lifecycle control before mutating an existing session" do
    with_workspace do |workspace|
      session = RuntimeSession.create!(
        repository: repository, chat_session: chat_session, workspace_ref: workspace,
        provider_key: "stub", display_name: "Stub Provider", state: "running"
      )
      expect_any_instance_of(stub_runtime_provider_class).not_to receive(:session_live?)
      expect_any_instance_of(stub_runtime_provider_class).not_to receive(:start_session)

      response = call(provider: "stub")

      expect(response).to be_error
      expect(response.content.first[:text]).to include("lease_required")
      expect(session.reload.state).to eq("running")
    end
  end

  it "uses Job-owned lifecycle control when a background run restarts its session" do
    with_workspace do |workspace|
      owner = Factories.job_record(repository: repository, user: user, state: "running")
      session = RuntimeSession.create!(
        repository: repository, chat_session: chat_session, job: owner, workspace_ref: workspace,
        provider_key: "stub", display_name: "Stub Provider", state: "running"
      )
      lease = RuntimeControlLease.acquire!(
        runtime_session: session, owner: "agent", owner_ref: "job:#{owner.id}",
        mode: "lifecycle", reason: "restart"
      )
      allow(described_class).to receive(:runtime_context_from).and_return([ chat_session, owner, nil ])
      allow(described_class).to receive(:runtime_workspace_path).and_return(workspace)
      allow(described_class).to receive(:refresh_runtime_source).and_return(
        workspace_path: workspace, source_revision: "current-sha",
        source_target_ref: "main", source_target_revision: "current-sha"
      )

      response = call(provider: "stub")

      expect(response).not_to be_error
      expect(payload(response)[:control_lease]).to include(id: lease.id, state: "released")
    end
  end

  it "honors operator revocation before restarting an existing session" do
    with_workspace do |workspace|
      session = RuntimeSession.create!(
        repository: repository, chat_session: chat_session, workspace_ref: workspace,
        provider_key: "stub", display_name: "Stub Provider", state: "running"
      )
      acquire_lifecycle(session)
      RuntimeControlLease.abort_agent_control!(runtime_session: session, reason: "operator abort")
      expect_any_instance_of(stub_runtime_provider_class).not_to receive(:session_live?)
      expect_any_instance_of(stub_runtime_provider_class).not_to receive(:start_session)

      expect(call(provider: "stub").content.first[:text]).to include("lease_required")
    end
  end

  it "fails and recovers a running record whose provider session is missing" do
    with_workspace do |workspace|
      session = RuntimeSession.create!(
        repository: repository, chat_session: chat_session, workspace_ref: workspace,
        provider_key: "stub", display_name: "Stub Provider", state: "running",
        metadata: { "pid" => 999, "source_revision" => "old-sha", "runtime_operation" => { "id" => "old-start", "kind" => "startup", "state" => "completed" } }
      )
      acquire_lifecycle(session)
      provider = stub_runtime_provider_class.new
      allow(stub_runtime_provider_class).to receive(:new).and_return(provider)
      expect(provider).to receive(:session_live?).with(session.id).at_least(:once).and_return(false, true)
      allow(provider).to receive(:stop_session).with(session.id)
      expect(provider).to receive(:start_session).once
        .with(workspace, hash_including(runtime_session: session))
        .and_return(pid: 123, port: 4000)
      expect(provider).to receive(:launch).with(session.id, { path: "/" })
        .and_return(launched: true, url: "http://127.0.0.1:4000/")
      expect(provider).to receive(:inspect).with(session.id, {})
        .and_return(tree: [ { role: "main", name: "Syrus" } ])

      body = payload(call(provider: "stub"))
      launch = payload(Mcp::Tools::RuntimeLaunchTool.call(
        session_id: session.id, options: { path: "/" }, server_context: { chat_session: chat_session }
      ))
      inspection = payload(Mcp::Tools::RuntimeInspectTool.call(
        session_id: session.id, server_context: { chat_session: chat_session }
      ))

      expect(body).to include(id: session.id, state: "running")
      expect(body[:metadata]).to include(pid: 123, port: 4000)
      expect(launch).to include(launched: true)
      expect(inspection).to include(tree: [ { role: "main", name: "Syrus" } ])
      messages = session.reload.runtime_operation_logs.map { |entry| entry.fetch("message") }
      expect(messages).to include(a_string_including("startup provider operation succeeded"))
    end
  end

  # A provider answers "not live" for a resource it could not reach as well as
  # for one that is gone: the terminal relay refusing a connection, or a busy
  # dev server missing the one-second connect timeout. Recovery then started a
  # replacement beside the old process, still running and still owned by the
  # session, so the session had two provider processes (F167). The old
  # resource is stopped before the replacement starts.
  it "stops the stale provider resource before starting its replacement" do
    with_workspace do |workspace|
      session = RuntimeSession.create!(
        repository: repository, chat_session: chat_session, workspace_ref: workspace,
        provider_key: "stub", display_name: "Stub Provider", state: "running",
        metadata: { "pid" => 999, "runtime_operation" => { "id" => "old-start", "kind" => "startup", "state" => "completed" } }
      )
      acquire_lifecycle(session)
      provider = stub_runtime_provider_class.new
      allow(stub_runtime_provider_class).to receive(:new).and_return(provider)
      allow(provider).to receive(:session_live?).with(session.id).and_return(false)
      expect(provider).to receive(:stop_session).with(session.id).ordered
      expect(provider).to receive(:start_session).ordered.and_return(pid: 123, port: 4000)

      expect(payload(call(provider: "stub"))).to include(id: session.id, state: "running")
    end
  end

  it "still starts a replacement when stopping the stale resource fails" do
    with_workspace do |workspace|
      session = RuntimeSession.create!(
        repository: repository, chat_session: chat_session, workspace_ref: workspace,
        provider_key: "stub", display_name: "Stub Provider", state: "running",
        metadata: { "pid" => 999, "runtime_operation" => { "id" => "old-start", "kind" => "startup", "state" => "completed" } }
      )
      acquire_lifecycle(session)
      provider = stub_runtime_provider_class.new
      allow(stub_runtime_provider_class).to receive(:new).and_return(provider)
      allow(provider).to receive(:session_live?).with(session.id).and_return(false)
      allow(provider).to receive(:stop_session).and_raise(ActiveRecord::RecordNotFound)
      expect(provider).to receive(:start_session).once.and_return(pid: 123, port: 4000)

      expect(payload(call(provider: "stub"))).to include(id: session.id, state: "running")
    end
  end

  # Two starts both saw no active operation before either began one; the
  # second overwrote the first's operation and started the provider twice
  # (F147). Beginning an operation is checked under the session lock.
  it "does not begin a second startup while one is active" do
    with_workspace do |workspace|
      session = RuntimeSession.create!(
        repository: repository, chat_session: chat_session, workspace_ref: workspace,
        provider_key: "stub", display_name: "Stub Provider", state: "starting",
        metadata: { "runtime_operation" => { "id" => "op-1", "kind" => "startup", "state" => "active", "deadline_at" => 1.minute.from_now.iso8601 } }
      )
      # The unlocked check ran before the other start began its operation.
      allow(RuntimeSessions::Operation).to receive(:reconcile_expired!).and_return(nil)
      expect_any_instance_of(stub_runtime_provider_class).not_to receive(:start_session)

      response = call(provider: "stub")

      expect(response).not_to be_error
      expect(session.reload.current_runtime_operation).to include("id" => "op-1", "state" => "active")
    end
  end

  it "does not probe or recover a stale running session twice while another start is active" do
    with_workspace do |workspace|
      session = RuntimeSession.create!(
        repository: repository, chat_session: chat_session, workspace_ref: workspace,
        provider_key: "stub", display_name: "Stub Provider", state: "running",
        metadata: { "runtime_operation" => { "id" => "recovering", "kind" => "startup", "state" => "active", "deadline_at" => 1.minute.from_now.iso8601 } }
      )
      provider = stub_runtime_provider_class.new
      allow(stub_runtime_provider_class).to receive(:new).and_return(provider)
      expect(provider).not_to receive(:session_live?)
      expect(provider).not_to receive(:start_session)

      response = call(provider: "stub")

      expect(response).to be_error
      expect(response.content.first[:text]).to include("revalidation is already in progress")
      expect(session.reload.current_runtime_operation).to include("id" => "recovering", "state" => "active")
    end
  end

  it "does not return a running session when another start wins the revalidation race" do
    with_workspace do |workspace|
      session = RuntimeSession.create!(
        repository: repository, chat_session: chat_session, workspace_ref: workspace,
        provider_key: "stub", display_name: "Stub Provider", state: "running",
        metadata: { "runtime_operation" => { "id" => "recovering", "kind" => "startup", "state" => "active", "deadline_at" => 1.minute.from_now.iso8601 } }
      )
      # Both callers observed no active operation before the winner persisted
      # its startup operation under the session lock.
      allow(RuntimeSessions::Operation).to receive(:reconcile_expired!).and_return(nil)
      expect_any_instance_of(stub_runtime_provider_class).not_to receive(:session_live?)
      expect_any_instance_of(stub_runtime_provider_class).not_to receive(:start_session)

      response = call(provider: "stub")

      expect(response).to be_error
      expect(response.content.first[:text]).to include("revalidation is already in progress")
      expect(session.reload.current_runtime_operation).to include("id" => "recovering", "state" => "active")
    end
  end

  it "reconciles an expired persisted startup and retries the existing session" do
    with_workspace do |workspace|
      session = RuntimeSession.create!(
        repository: repository, chat_session: chat_session, workspace_ref: workspace,
        provider_key: "stub", display_name: "Stub Provider", state: "starting",
        metadata: { "runtime_operation" => { "id" => "abandoned-op", "kind" => "startup", "state" => "active", "deadline_at" => 3.minutes.ago.iso8601 } }
      )
      acquire_lifecycle(session)
      allow(RuntimeSessions::LivenessReconciler).to receive(:probe).with(session).and_return(:inconclusive)

      provider = stub_runtime_provider_class.new
      allow(stub_runtime_provider_class).to receive(:new).and_return(provider)
      expect(provider).to receive(:stop_session).with(session.id).ordered
      expect(provider).to receive(:start_session).ordered.and_return(pid: 123, port: 4000)

      body = payload(call(provider: "stub"))

      expect(body).to include(id: session.id, state: "running")
      expect(RuntimeSession.count).to eq(1)
      expect(session.reload.runtime_operation_logs.map { |entry| entry.fetch("message") }).to include(a_string_including("exceeded its durable deadline"))
      expect(session.runtime_operation_logs.map { |entry| entry.fetch("message") }).to include(a_string_including("cleaned up any resource"))
      expect(session.current_runtime_operation).to include("kind" => "startup", "outcome" => "succeeded")
    end
  end

  it "cleans up a resource left by failed supersession cleanup before retrying" do
    with_workspace do |workspace|
      session = RuntimeSession.create!(
        repository: repository, chat_session: chat_session, workspace_ref: workspace,
        provider_key: "stub", display_name: "Stub Provider", state: "failed",
        metadata: {
          "runtime_operation" => {
            "id" => "failed-cleanup", "kind" => "stop", "state" => "completed",
            "outcome" => "superseded_cleanup_failed"
          }
        }
      )
      acquire_lifecycle(session)
      provider = stub_runtime_provider_class.new
      allow(stub_runtime_provider_class).to receive(:new).and_return(provider)
      expect(provider).to receive(:stop_session).with(session.id).ordered
      expect(provider).to receive(:start_session).ordered.and_return(pid: 123, port: 4000)

      expect(payload(call(provider: "stub"))).to include(id: session.id, state: "running")
      expect(session.reload.runtime_operation_logs.map { |entry| entry.fetch("message") }).to include(
        a_string_including("cleaned up any resource left")
      )
    end
  end

  it "returns an error when Coding Mode is disabled" do
    enable_coding_mode!(enabled: false)

    response = call(provider: "stub")

    expect(response).to be_error
    expect(response.content.first[:text]).to include("not enabled")
  end
end
