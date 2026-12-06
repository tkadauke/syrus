require "rails_helper"

# These examples exercise the tool class directly; permission enforcement is
# covered at the MCP dispatch layer, so installing every chat permission rule
# here only adds unrelated setup work.
RSpec.describe Mcp::Tools::RuntimeLaunchTool do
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

  def call(server_context: { chat_session: chat_session }, **arguments)
    described_class.call(server_context: server_context, **arguments)
  end

  def payload(response)
    JSON.parse(response.content.first[:text], symbolize_names: true)
  end

  it "delegates to the provider with the given options" do
    session
    response = call(options: { path: "/dashboard" })

    expect(response).not_to be_error
    expect(payload(response)).to eq(launched: true, options: { path: "/dashboard" })
  end

  it "defaults to the chat's primary active session" do
    session
    expect(payload(call)).to eq(launched: true, options: {})
  end

  it "returns an error when the provider raises" do
    session
    allow_any_instance_of(stub_runtime_provider_class).to receive(:launch).and_raise("no dev server running")

    response = call(session_id: session.id)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("no dev server running")
  end

  it "durably reconciles a dead provider before launching" do
    session
    allow_any_instance_of(stub_runtime_provider_class).to receive(:session_live?).and_return(false)
    expect_any_instance_of(stub_runtime_provider_class).not_to receive(:launch)

    response = call(session_id: session.id)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("no longer live", "runtime_start")
    expect(session.reload).to have_attributes(state: "failed")
  end

  it "keeps transient probe failures retryable" do
    session
    allow_any_instance_of(stub_runtime_provider_class).to receive(:session_live?)
      .and_raise(Errno::ECONNRESET, "relay reset")

    response = call(session_id: session.id)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("could not verify", "retry the action")
    expect(session.reload).to have_attributes(state: "running", last_error: nil)
  end

  it "retains the original action exception when the provider dies after its probe" do
    session
    probes = 0
    allow_any_instance_of(stub_runtime_provider_class).to receive(:session_live?) do
      probes += 1
      probes == 1
    end
    allow_any_instance_of(stub_runtime_provider_class).to receive(:launch)
      .and_raise(Errno::ECONNREFUSED, "dev server refused the connection")

    response = call(session_id: session.id)

    expect(response).to be_error
    expect(session.reload).to have_attributes(state: "failed")
    expect(session.last_error).to include("Errno::ECONNREFUSED", "dev server refused the connection")
    expect(session.metadata.fetch("runtime_liveness")).to include(
      "status" => "dead", "error_class" => "Errno::ECONNREFUSED"
    )
  end
end
