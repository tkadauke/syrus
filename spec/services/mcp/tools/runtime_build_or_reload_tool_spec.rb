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

  it "delegates to the provider and marks the session running again" do
    response = call(session_id: session.id, options: { force: true })

    expect(response).not_to be_error
    expect(payload(response)).to eq(reloaded: true)
    session.reload
    expect(session.state).to eq("running")
    expect(session.last_error).to be_nil
    expect(session.metadata).to include("reloaded" => true)
  end

  it "marks the session failed with the error when the provider raises" do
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
    lease = RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "build", reason: "reload")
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

  it "reconciles an expired persisted build, releases its lease, and retries" do
    lease = RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "build", reason: "reload")
    lease.update_column(:expires_at, 1.minute.ago)
    session.update!(state: "building", metadata: {
      "runtime_operation" => {
        "id" => "abandoned-op", "kind" => "build", "state" => "active",
        "deadline_at" => 1.minute.ago.iso8601, "lease_id" => lease.id
      }
    })

    response = call(session_id: session.id)

    expect(response).not_to be_error
    expect(lease.reload.state).to eq("released")
    expect(session.reload).to have_attributes(state: "running", last_error: nil)
    expect(session.runtime_operation_logs.map { |entry| entry.fetch("message") }).to include(a_string_including("exceeded its durable deadline"))
    expect(session.current_runtime_operation).to include("kind" => "build", "outcome" => "succeeded")
  end

  it "returns an error for an unknown session" do
    response = call(session_id: 999_999_999)

    expect(response).to be_error
  end
end
