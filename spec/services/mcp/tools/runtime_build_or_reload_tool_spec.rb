require "rails_helper"

RSpec.describe Mcp::Tools::RuntimeBuildOrReloadTool, full_chat_access: :all do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }
  let(:session) do
    RuntimeSession.create!(repository: repository, chat_session: chat_session, workspace_ref: "a", provider_key: "stub", display_name: "Stub", state: "failed", last_error: "previous failure")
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
    JSON.parse(response.content.first[:text], symbolize_names: true)
  end

  def acquire_build(owner: "agent", owner_ref: "coding_mode_chat:#{chat_session.id}", mode: "build")
    RuntimeControlLease.acquire!(runtime_session: session, owner:, owner_ref:, mode:, reason: "reload")
  end

  it "delegates to the provider and marks the session running again" do
    lease = acquire_build
    response = call(session_id: session.id, options: { force: true })

    expect(response).not_to be_error
    expect(payload(response)).to include(reloaded: true, control_lease: include(id: lease.id, mode: "build", state: "released"))
    session.reload
    expect(session.state).to eq("running")
    expect(session.last_error).to be_nil
    expect(session.metadata).to include("reloaded" => true)
  end

  it "marks the session failed with the error when the provider raises" do
    acquire_build
    allow_any_instance_of(stub_runtime_provider_class).to receive(:build_or_reload).and_raise("dev server crashed")

    response = call(session_id: session.id)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("dev server crashed")
    session.reload
    expect(session.state).to eq("failed")
    expect(session.last_error).to include("dev server crashed")
  end

  it "retains the provider exception when the resource dies during build" do
    session.update!(state: "running", last_error: nil)
    acquire_build
    probes = 0
    allow_any_instance_of(stub_runtime_provider_class).to receive(:build_or_reload)
      .and_raise(Errno::ECONNREFUSED, "dev server refused the connection")
    allow_any_instance_of(stub_runtime_provider_class).to receive(:session_live?) do
      probes += 1
      probes == 1
    end

    response = call(session_id: session.id)

    expect(response).to be_error
    expect(probes).to eq(2)
    expect(session.reload.metadata.fetch("runtime_liveness")).to include(
      "status" => "dead", "error_class" => "Errno::ECONNREFUSED", "message" => a_string_including("refused the connection")
    )
  end

  it "records a bounded timeout and releases the associated build lease" do
    stub_const("RuntimeSessions::Operation::DEFAULT_TIMEOUT", 0.01.seconds)
    release = Queue.new
    lease = acquire_build
    allow_any_instance_of(stub_runtime_provider_class).to receive(:build_or_reload) do
      release.pop
      { reloaded: true }
    end

    response = call(session_id: session.id)

    expect(response).to be_error
    expect(session.reload).to have_attributes(state: "building")
    expect(session.current_runtime_operation).to include("kind" => "build", "state" => "active", "outcome" => "provider_still_running", "lease_id" => lease.id)
    expect(lease.reload.state).to eq("released")
  ensure
    release << true if release
  end

  it "returns an active persisted build without probing provider liveness" do
    acquire_build
    session.update!(state: "building", last_error: nil, metadata: {
      "runtime_operation" => {
        "id" => "active-build", "kind" => "build", "state" => "active",
        "deadline_at" => 1.minute.from_now.iso8601, "heartbeat_at" => Time.current.iso8601
      }
    })
    expect_any_instance_of(stub_runtime_provider_class).not_to receive(:session_live?)
    expect_any_instance_of(stub_runtime_provider_class).not_to receive(:build_or_reload)

    response = call(session_id: session.id)

    expect(response).not_to be_error
    expect(payload(response)).to include(state: "building", last_error: nil)
    expect(payload(response)[:operation]).to include(id: "active-build", state: "active")
  end

  it "rejects an expired build lease without calling the provider" do
    lease = acquire_build
    lease.update_column(:expires_at, 1.minute.ago)
    expect_any_instance_of(stub_runtime_provider_class).not_to receive(:build_or_reload)

    response = call(session_id: session.id)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("lease_expired")
    expect(lease.reload.state).to eq("expired")
  end

  it "rejects missing, wrong-owner, and wrong-mode leases without provider mutation" do
    expect_any_instance_of(stub_runtime_provider_class).not_to receive(:build_or_reload)
    expect(call(session_id: session.id).content.first[:text]).to include("lease_required")

    user_lease = acquire_build(owner: "user", owner_ref: "operator:#{user.id}")
    expect(call(session_id: session.id).content.first[:text]).to include("lease_wrong_owner")
    user_lease.release!

    lifecycle_lease = acquire_build(mode: "lifecycle")
    expect(call(session_id: session.id).content.first[:text]).to include("lease_wrong_mode")
    lifecycle_lease.release!
  end

  it "honors operator revocation before provider mutation" do
    acquire_build
    RuntimeControlLease.abort_agent_control!(runtime_session: session, reason: "operator abort")
    expect_any_instance_of(stub_runtime_provider_class).not_to receive(:build_or_reload)

    expect(call(session_id: session.id).content.first[:text]).to include("lease_required")
  end

  it "rejects operator revocation racing between authorization and operation start" do
    lease = acquire_build
    authorized = Queue.new
    resume_tool = Queue.new
    allow(RuntimeControlLease).to receive(:require_agent_control!).and_wrap_original do |original, **arguments|
      original.call(**arguments).tap do
        authorized << true
        resume_tool.pop
      end
    end
    expect_any_instance_of(stub_runtime_provider_class).not_to receive(:build_or_reload)

    response = nil
    caller = Thread.new { response = call(session_id: session.id) }
    authorized.pop
    RuntimeControlLease.abort_agent_control!(runtime_session: session, reason: "operator abort")
    resume_tool << true
    caller.join

    expect(response).to be_error
    expect(response.content.first[:text]).to include("lease_required")
    expect(lease.reload.state).to eq("cancelled")
    expect(session.reload.state).to eq("failed")
    expect(session.current_runtime_operation).to be_nil
  ensure
    resume_tool << true if caller&.alive?
    caller&.join
  end

  it "rejects operator revocation after operation creation but before provider invocation" do
    lease = acquire_build
    provider_dispatch = Queue.new
    resume_provider = Queue.new
    allow_any_instance_of(RuntimeSessions::Operation).to receive(:call_provider_with_control).and_wrap_original do |original, &block|
      provider_dispatch << true
      resume_provider.pop
      original.call(&block)
    end
    expect_any_instance_of(stub_runtime_provider_class).not_to receive(:build_or_reload)

    response = nil
    caller = Thread.new { response = call(session_id: session.id) }
    provider_dispatch.pop
    RuntimeControlLease.abort_agent_control!(runtime_session: session, reason: "operator abort")
    resume_provider << true
    caller.join

    expect(response).to be_error
    expect(response.content.first[:text]).to include("lease_required")
    expect(lease.reload.state).to eq("cancelled")
    expect(session.reload.state).to eq("failed")
    expect(session.current_runtime_operation).to include("outcome" => "failed", "lease_id" => lease.id)
  ensure
    resume_provider << true if caller&.alive?
    caller&.join
  end

  it "makes operator abort wait for a provider mutation that already won dispatch" do
    acquire_build
    provider_started = Queue.new
    finish_provider = Queue.new
    events = Queue.new
    allow_any_instance_of(stub_runtime_provider_class).to receive(:build_or_reload) do
      events << :provider_started
      provider_started << true
      finish_provider.pop
      events << :provider_finished
      { reloaded: true }
    end

    response = nil
    caller = Thread.new { response = call(session_id: session.id) }
    provider_started.pop
    aborter = Thread.new do
      RuntimeControlLease.abort_agent_control!(runtime_session: session, reason: "operator abort")
      events << :abort_returned
    end
    expect(aborter.join(0.05)).to be_nil
    finish_provider << true
    caller.join
    aborter.join

    expect(response).not_to be_error
    expect(3.times.map { events.pop }).to eq(%i[provider_started provider_finished abort_returned])
  ensure
    finish_provider << true if caller&.alive?
    caller&.join
    aborter&.join
  end

  it "returns an error for an unknown session" do
    response = call(session_id: 999_999_999)

    expect(response).to be_error
  end
end
