require "rails_helper"

RSpec.describe Mcp::Tools::RuntimeStopTool, full_chat_access: :all do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }
  let_it_be(:session) do
    RuntimeSession.create!(repository: repository, chat_session: chat_session, workspace_ref: "a", provider_key: "stub", display_name: "Stub", state: "running", primary: true)
  end

  before do
    enable_coding_mode!
    register_stub_runtime_provider!
  end

  after { Syrus::PluginRegistry.reset! }

  def call(server_context: { chat_session: chat_session }, **arguments)
    described_class.call(server_context: server_context, **arguments)
  end

  def payload(response)
    expect(response).not_to be_error, response.content.first[:text]
    JSON.parse(response.content.first[:text], symbolize_names: true)
  end

  def acquire_lifecycle(owner: "agent", owner_ref: "coding_mode_chat:#{chat_session.id}")
    RuntimeControlLease.acquire!(runtime_session: session, owner:, owner_ref:, mode: "lifecycle", reason: "stop")
  end

  it "stops the session via the provider and marks it stopped" do
    lease = acquire_lifecycle
    body = payload(call)

    expect(body[:state]).to eq("stopped")
    expect(body[:control_lease]).to include(id: lease.id, mode: "lifecycle", state: "cancelled")
    expect(session.reload.state).to eq("stopped")
  end

  it "revokes all session leases before returning stopped status and leaves release as an empty no-op" do
    input = RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", owner_ref: "coding_mode_chat:#{chat_session.id}", mode: "input")
    lifecycle = acquire_lifecycle

    body = payload(call)
    release = Mcp::Tools::RuntimeReleaseControlTool.call(session_id: session.id, server_context: { chat_session: chat_session })

    expect(body).to include(state: "stopped", active_agent_input_lease: nil)
    expect([ input.reload, lifecycle.reload ]).to all(have_attributes(state: "cancelled", released_at: be_present))
    expect(payload(release)).to eq(released: [])
  end

  it "cleans up legacy active leases when stopping an already-stopped session" do
    session.update!(state: "stopped")
    stale = session.runtime_control_leases.create!(
      owner: "agent", owner_ref: "coding_mode_chat:#{chat_session.id}", mode: "input", state: "active",
      acquired_at: Time.current, expires_at: 1.minute.from_now
    )

    expect(payload(call(session_id: session.id))).to include(state: "stopped", active_agent_input_lease: nil, control_lease: nil)
    expect(stale.reload).to have_attributes(state: "cancelled", cancel_reason: "runtime session stopped")
  end

  it "rejects lease acquisition after stop begins while allowing the successful stop to finish" do
    acquire_lifecycle
    provider = stub_runtime_provider_class.new
    started = Queue.new
    finish = Queue.new
    allow(stub_runtime_provider_class).to receive(:new).and_return(provider)
    allow(provider).to receive(:stop_session) { started << true; finish.pop; true }

    response = Queue.new
    thread = Thread.new { response << call(session_id: session.id) }
    expect(started.pop(timeout: 60)).to be(true), "provider never started"

    expect(session.reload.state).to eq("stopping")
    expect {
      RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "input")
    }.to raise_error(RuntimeControlLease::Conflict)

    finish << true
    expect(payload(response.pop)).to include(state: "stopped", active_agent_input_lease: nil)
    thread.join
  end

  it "records the error and returns invalid when the provider raises" do
    input = RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "input")
    lifecycle = acquire_lifecycle
    allow_any_instance_of(stub_runtime_provider_class).to receive(:stop_session).and_raise("cannot stop")
    session

    response = call

    expect(response).to be_error
    expect(response.content.first[:text]).to include("cannot stop")
    expect(session.reload.last_error).to include("cannot stop")
    expect(input.reload.state).to eq("active")
    expect(lifecycle.reload.state).to eq("released")
  end

  it "rejects a missing lifecycle lease without stopping the provider" do
    session
    expect_any_instance_of(stub_runtime_provider_class).not_to receive(:stop_session)

    response = call

    expect(response).to be_error
    expect(response.content.first[:text]).to include("lease_required")
    expect(session.reload.state).to eq("running")
  end

  it "honors operator revocation before stopping the provider" do
    acquire_lifecycle
    RuntimeControlLease.abort_agent_control!(runtime_session: session, reason: "operator abort")
    expect_any_instance_of(stub_runtime_provider_class).not_to receive(:stop_session)

    expect(call.content.first[:text]).to include("lease_required")
    expect(session.reload.state).to eq("running")
  end

  it "supersedes a timed-out startup and cleans up its late-created resource" do
    started = Queue.new
    release = Queue.new
    provider = stub_runtime_provider_class.new
    allow(stub_runtime_provider_class).to receive(:new).and_return(provider)
    resources = { session.id => :existing }
    allow(provider).to receive(:start_session) do
      started << true
      release.pop
      resources[session.id] = :late_start
      { pid: 456 }
    end
    allow(provider).to receive(:stop_session) { |id| resources.delete(id); true }

    startup = RuntimeSessions::Operation.new(session: session, kind: :startup, timeout: 0.01.seconds)
    startup_result = startup.call(on_superseded: ->(_value) { provider.stop_session(session.id) }) do
      provider.start_session("a", runtime_session: session)
    end
    expect(startup_result).to be_timed_out
    expect(started.pop(timeout: 60)).to be(true), "provider never started"

    input = RuntimeControlLease.acquire!(
      runtime_session: session,
      owner: "agent",
      owner_ref: "coding_mode_chat:#{chat_session.id}",
      mode: "input"
    )
    acquire_lifecycle
    response = call(session_id: session.id)
    expect(payload(response)).to include(state: "stopping")
    expect(resources).to be_empty
    expect(input.reload.state).to eq("active")
    expect(session.reload.current_runtime_operation).to include(
      "kind" => "stop", "state" => "active", "outcome" => "awaiting_superseded_completion"
    )

    expect do
      RuntimeSessions::Operation.new(session: session, kind: :startup).call { raise "must remain fenced" }
    end.to raise_error(RuntimeSessions::Operation::AlreadyActive)

    release << true
    Timeout.timeout(60) do
      sleep 0.01 until session.reload.runtime_operation_logs.any? { |entry| entry.fetch("message").include?("superseded resource cleaned up") }
    end
    expect(resources).to be_empty
    expect(session).to have_attributes(state: "stopped")
    expect(session.current_runtime_operation).to include("kind" => "stop", "outcome" => "succeeded")
    expect(input.reload).to have_attributes(state: "cancelled", cancel_reason: "runtime session stopped")
  end

  it "supersedes an in-flight build and cleans up a resource reported through a late failure" do
    release = Queue.new
    provider = stub_runtime_provider_class.new
    allow(stub_runtime_provider_class).to receive(:new).and_return(provider)
    resources = { session.id => :existing }
    resource_created = false
    allow(provider).to receive(:build_or_reload) do
      release.pop
      resources[session.id] = :late_build
      resource_created = true
      raise "late build failure"
    end
    allow(provider).to receive(:stop_session) { |id| { stopped: resources.delete(id).present? } }

    result = RuntimeSessions::Operation.new(session: session, kind: :build, timeout: 0.01.seconds).call(
      on_superseded: ->(_value) { provider.stop_session(session.id) }
    ) do
      provider.build_or_reload(session.id, {})
    end
    expect(result).to be_timed_out
    acquire_lifecycle
    expect(payload(call(session_id: session.id))).to include(state: "stopping")
    expect(resources).to be_empty

    release << true
    Timeout.timeout(60) do
      sleep 0.01 until session.reload.runtime_operation_logs.any? do |entry|
        entry.fetch("message").include?("late failure") && entry.fetch("message").include?("superseded resource cleaned up")
      end
    end
    expect(resource_created).to be(true)
    expect(resources).to be_empty
    expect(session).to have_attributes(state: "stopped", last_error: nil)
  end

  it "keeps a superseding stop durably heartbeating until the older provider call exits" do
    stub_const("RuntimeSessions::Operation::HEARTBEAT_INTERVAL", 0.01.seconds)
    release = Queue.new
    provider = stub_runtime_provider_class.new
    allow(stub_runtime_provider_class).to receive(:new).and_return(provider)

    startup = RuntimeSessions::Operation.new(session: session, kind: :startup, timeout: 0.01.seconds)
    expect(startup.call(on_superseded: ->(_value) { provider.stop_session(session.id) }) { release.pop }).to be_timed_out
    acquire_lifecycle
    expect(payload(call(session_id: session.id))).to include(state: "stopping")
    first_heartbeat = Time.iso8601(session.reload.current_runtime_operation.fetch("heartbeat_at"))

    Timeout.timeout(60) do
      sleep 0.01 until Time.iso8601(session.reload.current_runtime_operation.fetch("heartbeat_at")) > first_heartbeat
    end
    operation = session.current_runtime_operation
    operation["deadline_at"] = 1.minute.ago.iso8601
    session.update!(metadata: session.metadata.merge("runtime_operation" => operation))

    expect(RuntimeSessions::Operation.reconcile_expired!(session)).to include(
      "kind" => "stop", "state" => "active", "outcome" => "awaiting_superseded_completion"
    )
    expect(session.reload).to have_attributes(state: "stopping")

    release << true
    Timeout.timeout(60) { sleep 0.01 until session.reload.state == "stopped" }
  end

  it "does not restore an acknowledged generation when cleanup finishes before stop" do
    startup_release = Queue.new
    stop_started = Queue.new
    stop_release = Queue.new
    stop_calls = 0
    provider = stub_runtime_provider_class.new
    allow(stub_runtime_provider_class).to receive(:new).and_return(provider)
    allow(provider).to receive(:stop_session).with(session.id) do
      stop_calls += 1
      if stop_calls == 1
        stop_started << true
        stop_release.pop
      end
      true
    end

    startup = RuntimeSessions::Operation.new(session: session, kind: :startup, timeout: 0.01.seconds)
    expect(startup.call(on_superseded: ->(_value) { provider.stop_session(session.id) }) { startup_release.pop }).to be_timed_out

    acquire_lifecycle
    response = Queue.new
    stop_thread = Thread.new { response << call(session_id: session.id) }
    expect(stop_started.pop(timeout: 60)).to be(true), "provider never began stopping"
    startup_release << true
    Timeout.timeout(60) do
      sleep 0.01 until session.reload.current_runtime_operation.fetch("superseded_operation_ids") == []
    end
    stop_release << true

    expect(payload(response.pop)).to include(state: "stopped")
    stop_thread.join
    expect(session.reload.current_runtime_operation).to include(
      "state" => "completed", "outcome" => "succeeded", "superseded_operation_ids" => []
    )
  end

  it "fails closed when cleanup of a superseded provider resource fails" do
    release = Queue.new
    provider = stub_runtime_provider_class.new
    allow(stub_runtime_provider_class).to receive(:new).and_return(provider)
    allow(provider).to receive(:stop_session).with(session.id).and_return(true, RuntimeError.new("resource still live"))

    startup = RuntimeSessions::Operation.new(session: session, kind: :startup, timeout: 0.01.seconds)
    expect(startup.call(on_superseded: ->(_value) { raise provider.stop_session(session.id) }) { release.pop }).to be_timed_out
    acquire_lifecycle
    expect(payload(call(session_id: session.id))).to include(state: "stopping")

    release << true
    Timeout.timeout(60) { sleep 0.01 until session.reload.state == "failed" }
    expect(session.current_runtime_operation).to include(
      "state" => "completed", "outcome" => "superseded_cleanup_failed",
      "superseded_cleanup_error" => "RuntimeError: resource still live"
    )
    expect(session.last_error).to eq("RuntimeError: resource still live")
  end
end
