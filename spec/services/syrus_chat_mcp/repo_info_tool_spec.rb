require "rails_helper"

RSpec.describe Mcp::Tools::RepoInfoTool do
  let_it_be(:user) { Factories.user(github_token: "ghp_test_token") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "trunk", trigger_label: "syrus") }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def server
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [ described_class ],
      server_context: { chat_session: chat_session }
    )
  end

  def call_tool(arguments = {})
    raw = server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "repo_info", arguments: arguments } }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def response_payload(response)
    JSON.parse(response.fetch(:result).fetch(:content).first.fetch(:text), symbolize_names: true)
  end

  it "returns authoritative attached metadata and explicitly sourced remote fields" do
    api = "https://api.github.com/repos/#{repository.slug}"
    stub_request(:get, api).to_return_json(body: { full_name: repository.slug, default_branch: "main" })
    stub_request(:get, "#{api}/commits").with(query: hash_including("sha" => "trunk"))
      .to_return_json(body: [ { sha: "abc123", commit: { message: "Polish the tablets" } } ])
    stub_request(:get, "#{api}/branches").with(query: hash_including({})).to_return_json(body: [
      { name: "trunk", commit: { sha: "abc123" } },
      { name: "syrus/issue-1", commit: { sha: "def456" } }
    ])

    response = call_tool
    payload = response_payload(response).fetch(:repository)

    expect(response[:result][:isError]).to be_falsey
    expect(payload).to include(
      id: repository.id,
      slug: "acme/widgets",
      url: "https://github.com/acme/widgets",
      default_branch: "trunk",
      remote_default_branch: "main",
      trigger_label: "syrus",
      agent_provider: "claude"
    )
    expect(payload[:recent_commits]).to contain_exactly(include(sha: "abc123", subject: "Polish the tablets"))
    expect(payload[:branches]).to contain_exactly(include(name: "trunk", sha: "abc123"), include(name: "syrus/issue-1", sha: "def456"))
  end

  it "returns bounded attached metadata when remote fields are unavailable" do
    installation = Factories.installation(user:, repository_selection: "selected", selected_repository_ids: [ 123 ],
      cached_token: "ghs_test", cached_token_expires_at: 1.hour.from_now)
    repository.update!(installation:, github_repository_id: 456)
    stub_request(:get, %r{\Ahttps://api\.github\.com/(?:repos/acme/widgets|repositories/456)(?:[/?].*)?\z})
      .to_return_json(status: 404, body: { message: "Not Found" })

    response = call_tool
    payload = response_payload(response).fetch(:repository)

    expect(response[:result][:isError]).to be_falsey
    expect(payload).to include(slug: "acme/widgets", default_branch: "trunk")
    expect(payload[:incomplete_fields]).to include(include(code: "installation_missing"))
  end
end
