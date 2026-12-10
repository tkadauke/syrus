require "rails_helper"

RSpec.describe Mcp::Tools::RepoInfoTool do
  let(:user) { Factories.user(github_token: "ghp_test_token") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "trunk", trigger_label: "syrus") }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }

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
    allow(RepositoryInfo).to receive(:call).with(repository: repository, chat_session: chat_session).and_return(
      RepositoryInfo::Result.new(
        remote_default_branch: "main",
        canonical_slug: "acme/widgets",
        provenance: { repository: "attached_repository", default_branch: "attached_repository", recent_commits: "github", branches: "github" },
        incomplete_fields: [],
      recent_commits: [
        { sha: "abc123", subject: "Polish the tablets" }
      ],
      branches: [
        { name: "trunk", sha: "abc123" },
        { name: "syrus/issue-1", sha: "def456" }
      ]
      )
    )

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
    allow(RepositoryInfo).to receive(:call).and_return(
      RepositoryInfo::Result.new(
        recent_commits: [],
        branches: [],
        remote_default_branch: nil,
        canonical_slug: nil,
        provenance: { repository: "attached_repository", default_branch: "attached_repository", recent_commits: "unavailable", branches: "unavailable" },
        incomplete_fields: [
          { field: "recent_commits", code: "installation_missing", message: "Grant the installation access and retry." },
          { field: "branches", code: "installation_missing", message: "Grant the installation access and retry." }
        ]
      )
    )

    response = call_tool
    payload = response_payload(response).fetch(:repository)

    expect(response[:result][:isError]).to be_falsey
    expect(payload).to include(slug: "acme/widgets", default_branch: "trunk")
    expect(payload[:incomplete_fields]).to include(include(code: "installation_missing"))
  end
end
