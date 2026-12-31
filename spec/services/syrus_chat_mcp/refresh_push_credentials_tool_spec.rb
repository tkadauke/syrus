require "rails_helper"

RSpec.describe Mcp::Tools::RefreshPushCredentialsTool, full_chat_access: :all do
  let_it_be(:_bootstrap_admin) { Factories.user(admin: true) }
  let_it_be(:user) { Factories.user(github_token: "ghp_replacement") }
  let_it_be(:repository) { Factories.repository(user:) }
  let_it_be(:chat) { ChatSession.create!(user:, repository:, mode: "coding", coding_checkout_branch: "work") }
  let(:url) { "https://api.github.com/repos/#{repository.slug}" }

  def call_tool
    server = MCP::Server.new(name: "syrus-chat-sidecar", tools: [ described_class ], server_context: { chat_session: chat })
    JSON.parse(server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call",
      params: { name: "refresh_push_credentials", arguments: {} } }.to_json)).fetch("result")
  end

  before do
    allow(Feature).to receive(:coding_mode_enabled?).and_return(true)
  end

  it "renews the installation token used by the next push without disclosing credentials" do
    installation = Factories.installation(user:, cached_token: "old-secret", cached_token_expires_at: 1.hour.from_now)
    repository.update!(installation:)
    settings = AppSetting.current
    settings.update!(github_app_id: "123", github_app_private_key_pem: OpenSSL::PKey::RSA.generate(2048).to_pem)
    stub_request(:post, "https://api.github.com/app/installations/#{installation.github_installation_id}/access_tokens")
      .to_return_json(status: 201, body: { token: "new-secret", expires_at: 1.hour.from_now.iso8601 })
    check = stub_request(:get, url).with(headers: { "Authorization" => "token new-secret" })
      .to_return_json(body: { full_name: repository.slug, default_branch: "main" })

    result = call_tool
    expect(installation.reload.cached_token).to eq("new-secret")
    expect(check).to have_been_requested
    expect(result.to_json).not_to include("secret")
    expect(JSON.parse(result.fetch("content").first.fetch("text"))).to include("refreshed" => true)
  end

  it "rechecks a replacement PAT and sanitizes provider errors" do
    check = stub_request(:get, url).with(headers: { "Authorization" => "token ghp_replacement" })
      .to_return_json(status: 401, body: { message: "secret" })
    result = call_tool
    expect(check).to have_been_requested
    expect(result["isError"]).to be(true)
    expect(result.to_json).not_to include("secret")
  end

  it "requires repository write access before touching the credential" do
    repository.repository_memberships.find_by!(user:).update!(role: "read")
    expect(call_tool["isError"]).to be(true)
    expect(a_request(:any, %r{\Ahttps://api\.github\.com/})).not_to have_been_made
  end

  it "requires an attached checkout" do
    chat.update!(coding_checkout_branch: nil)
    expect(call_tool["isError"]).to be(true)
    expect(a_request(:any, %r{\Ahttps://api\.github\.com/})).not_to have_been_made
  end
end
