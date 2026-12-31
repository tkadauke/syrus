require "rails_helper"

RSpec.describe Mcp::Tools::ListOpenPrsTool do
  let_it_be(:user) { Factories.user(github_token: "ghp_test_token") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def server
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [ described_class ],
      server_context: { chat_session: chat_session }
    )
  end

  def jsonrpc(method, id: 1, params: {})
    raw = server.handle_json({ jsonrpc: "2.0", id: id, method: method, params: params }.to_json)
    raw && JSON.parse(raw, symbolize_names: true)
  end

  def response_payload(response)
    JSON.parse(response.fetch(:result).fetch(:content).first.fetch(:text), symbolize_names: true)
  end

  it "lists GitHub PRs with refs, mergeability, draft state, and creation time through JSON-RPC" do
    stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls")
      .with(query: hash_including("state" => "open"))
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: [
          { number: 7, title: "Sharpen widget", created_at: "2026-05-03T09:00:00Z" }
        ].to_json
      )
    stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls/7")
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: {
          number: 7,
          title: "Sharpen widget",
          html_url: "https://github.com/acme/widgets/pull/7",
          head: { ref: "feature/sharp#edge case", repo: { html_url: "https://github.com/acme/widgets" } },
          base: { ref: "main", repo: { html_url: "https://github.com/acme/widgets" } },
          mergeable: true,
          draft: false,
          created_at: "2026-05-03T09:00:00Z",
          updated_at: "2026-05-10T09:00:00Z"
        }.to_json
      )

    response = jsonrpc("tools/call", params: {
      name: "list_open_prs",
      arguments: { state: "open", limit: 5 }
    })

    expect(response[:result][:isError]).to be_falsey
    expect(response_payload(response)[:pull_requests]).to eq([
      {
        number: 7,
        title: "Sharpen widget",
        url: "https://github.com/acme/widgets/pull/7",
        head_ref: "feature/sharp#edge case",
        head_url: "https://github.com/acme/widgets/tree/feature%2Fsharp%23edge%20case",
        base_ref: "main",
        base_url: "https://github.com/acme/widgets/tree/main",
        mergeable: true,
        draft: false,
        created_at: "2026-05-03T09:00:00Z",
        updated_at: "2026-05-10T09:00:00Z"
      }
    ])
  end

  it "distinguishes merged PRs from merely closed PRs" do
    stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls")
      .with(query: hash_including("state" => "closed"))
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: [
          { number: 8, title: "Merged one", merged_at: "2026-05-05T09:00:00Z" },
          { number: 9, title: "Closed one", merged_at: nil }
        ].to_json
      )
    stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls/8")
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: {
          number: 8,
          title: "Merged one",
          html_url: "https://github.com/acme/widgets/pull/8",
          head: { ref: "feature/merged", repo: { html_url: "https://github.com/acme/widgets" } },
          base: { ref: "main", repo: { html_url: "https://github.com/acme/widgets" } },
          mergeable: true,
          draft: false,
          created_at: "2026-05-04T09:00:00Z",
          updated_at: "2026-05-05T09:00:00Z",
          merged_at: "2026-05-05T09:00:00Z"
        }.to_json
      )

    response = jsonrpc("tools/call", params: {
      name: "list_open_prs",
      arguments: { state: "merged", limit: 10 }
    })

    expect(response[:result][:isError]).to be_falsey
    expect(response_payload(response)[:pull_requests]).to eq([
      {
        number: 8,
        title: "Merged one",
        url: "https://github.com/acme/widgets/pull/8",
        head_ref: "feature/merged",
        head_url: "https://github.com/acme/widgets/tree/feature%2Fmerged",
        base_ref: "main",
        base_url: "https://github.com/acme/widgets/tree/main",
        mergeable: true,
        draft: false,
        created_at: "2026-05-04T09:00:00Z",
        updated_at: "2026-05-05T09:00:00Z"
      }
    ])
    expect(a_request(:get, "https://api.github.com/repos/acme/widgets/pulls/9")).not_to have_been_made
  end
end
