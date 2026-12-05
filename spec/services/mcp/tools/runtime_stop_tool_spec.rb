require "rails_helper"

RSpec.describe Mcp::Tools::RuntimeStopTool, full_chat_access: :all do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }
  let(:session) do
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
    JSON.parse(response.content.first[:text], symbolize_names: true)
  end

  def acquire_lifecycle(owner: "agent", owner_ref: "coding_mode_chat:#{chat_session.id}")
    RuntimeControlLease.acquire!(runtime_session: session, owner:, owner_ref:, mode: "lifecycle", reason: "stop")
  end

  it "stops the session via the provider and marks it stopped" do
    lease = acquire_lifecycle
    body = payload(call)

    expect(body[:state]).to eq("stopped")
    expect(body[:control_lease]).to include(id: lease.id, mode: "lifecycle", state: "released")
    expect(session.reload.state).to eq("stopped")
  end

  it "records the error and returns invalid when the provider raises" do
    acquire_lifecycle
    allow_any_instance_of(stub_runtime_provider_class).to receive(:stop_session).and_raise("cannot stop")
    session

    response = call

    expect(response).to be_error
    expect(response.content.first[:text]).to include("cannot stop")
    expect(session.reload.last_error).to include("cannot stop")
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
end
