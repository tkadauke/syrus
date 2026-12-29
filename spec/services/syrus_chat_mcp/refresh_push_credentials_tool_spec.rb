require "rails_helper"

RSpec.describe Mcp::Tools::RefreshPushCredentialsTool, full_chat_access: :all do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:chat) { ChatSession.create!(user:, repository:, mode: "coding", coding_checkout_branch: "work") }
  let(:client) { instance_double(GithubClient) }

  def call_tool
    server = MCP::Server.new(name: "syrus-chat-sidecar", tools: [ described_class ], server_context: { chat_session: chat })
    JSON.parse(server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call",
      params: { name: "refresh_push_credentials", arguments: {} } }.to_json)).fetch("result")
  end

  before do
    allow(Feature).to receive(:coding_mode_enabled?).and_return(true)
    allow(GithubClient).to receive(:for).with(repository:, user:).and_return(client)
  end

  it "renews the installation token used by the next push without disclosing credentials" do
    installation = instance_double(Installation)
    allow(GithubClient).to receive(:active_installation_for).with(repository:, user:).and_return(installation)
    expect(installation).to receive(:renew_push_token!).ordered
    expect(client).to receive(:repository_info).with(repository.slug).ordered.and_return("secret")
    result = call_tool
    expect(result.to_json).not_to include("secret")
    expect(JSON.parse(result.fetch("content").first.fetch("text"))).to include("refreshed" => true)
  end

  it "rechecks a replacement PAT and sanitizes provider errors" do
    allow(GithubClient).to receive(:active_installation_for).and_return(nil)
    expect(client).to receive(:repository_info).and_raise(GithubCredentialsUnavailable, "secret")
    result = call_tool
    expect(result["isError"]).to be(true)
    expect(result.to_json).not_to include("secret")
  end

  it "requires repository write access before touching the credential" do
    allow_any_instance_of(RepositoryPolicy).to receive(:write?).and_return(false)
    expect(GithubClient).not_to receive(:for)
    expect(call_tool["isError"]).to be(true)
  end

  it "requires an attached checkout" do
    chat.update!(coding_checkout_branch: nil)
    expect(GithubClient).not_to receive(:for)
    expect(call_tool["isError"]).to be(true)
  end
end
