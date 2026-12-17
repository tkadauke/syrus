require "rails_helper"

RSpec.describe Mcp::Tools::RuntimeSnapshotTool, full_chat_access: :all do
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

  it "delegates to the provider's snapshot capability" do
    session
    body = payload(call(options: { target: "e1" }))

    expect(body).to eq(snapshot: true, options: { target: "e1" })
  end

  it "returns an error when there is no active session" do
    response = call

    expect(response).to be_error
    expect(response.content.first[:text]).to include("call runtime_start first")
  end

  describe "late provider results after a terminal lifecycle decision" do
    it "does not call the provider for a failed session and reports the causal failure" do
      session.update!(state: "failed", last_error: "provider startup exceeded its deadline")
      expect_any_instance_of(stub_runtime_provider_class).not_to receive(:snapshot)

      response = call(session_id: session.id)

      expect(response).to be_error
      text = response.content.first[:text]
      expect(text).to include("failed", "provider startup exceeded its deadline")
    end

    it "quarantines a snapshot that succeeds after the session turned terminal" do
      session
      allow_any_instance_of(stub_runtime_provider_class).to receive(:snapshot) do
        session.update!(state: "failed", last_error: "operation abandoned")
        { dom: "<form>sign in</form>" }
      end

      response = call(session_id: session.id)

      expect(response).to be_error
      expect(response.content.first[:text]).not_to include("sign in")
      expect(response.content.first[:text]).to include("operation abandoned")
      expect(session.reload.state).to eq("failed")
      expect(session.last_error).to eq("operation abandoned")
      log = session.runtime_operation_logs.last
      expect(log["message"]).to include("quarantined", "session_terminal")
      expect(log.to_s).not_to include("sign in")
    end

    it "quarantines a result when the operation generation changed mid-call" do
      session.update!(metadata: { "runtime_operation" => { "id" => "old", "state" => "active" } })
      allow_any_instance_of(stub_runtime_provider_class).to receive(:snapshot) do
        session.update!(metadata: { "runtime_operation" => { "id" => "new", "state" => "active" } })
        { snapshot: "late" }
      end

      response = call(session_id: session.id)

      expect(response).to be_error
      expect(response.content.first[:text]).to include("operation_generation_changed")
      expect(session.reload.state).to eq("running")
    end

    it "keeps returning the same authoritative state on repeated requests" do
      session.update!(state: "stopped")
      2.times do
        response = call(session_id: session.id)
        expect(response).to be_error
        expect(response.content.first[:text]).to include("stopped")
      end
    end
  end
end
