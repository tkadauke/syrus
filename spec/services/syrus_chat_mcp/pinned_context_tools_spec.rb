require "rails_helper"

RSpec.describe "Mcp::Tools pinned context tools", :full_chat_access do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def server
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [
        Mcp::Tools::UpdatePinnedContextTool,
        Mcp::Tools::RemovePinnedContextTool
      ],
      server_context: { chat_session: chat_session }
    )
  end

  def call_tool(name, arguments = {})
    raw = server.handle_json({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: name, arguments: arguments }
    }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def payload(response)
    JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
  end

  it "updates the chat pinned context and broadcasts the header" do
    allow(AppEvents).to receive(:broadcast).and_call_original

    response = call_tool("update_pinned_context", content: "Keep OAuth callback state in mind.")

    expect(response.dig(:result, :isError)).to be_falsey
    expect(payload(response)).to include(
      pinned_context: "Keep OAuth callback state in mind.",
      message: "Pinned context updated."
    )
    expect(chat_session.reload.pinned_context).to eq("Keep OAuth callback state in mind.")
    expect(AppEvents).to have_received(:broadcast).with(hash_including(
      user:, resource: "chat", id: chat_session.id,
      payload: hash_including(action: "update_header", chat: hash_including(pinned_context: chat_session.pinned_context))
    )).at_least(:once)
  end

  it "rejects blank pinned context" do
    response = call_tool("update_pinned_context", content: " ")

    expect(response.dig(:result, :isError)).to be true
    expect(response.dig(:result, :content, 0, :text)).to include("content is required")
    expect(chat_session.reload.pinned_context).to be_nil
  end

  it "removes the chat pinned context and broadcasts the header" do
    chat_session.update!(pinned_context: "Temporary context")
    allow(AppEvents).to receive(:broadcast).and_call_original

    response = call_tool("remove_pinned_context")

    expect(response.dig(:result, :isError)).to be_falsey
    expect(payload(response)).to include(
      chat_id: chat_session.id,
      pinned_context: nil,
      removed_pinned_context: "Temporary context",
      message: "Pinned context removed."
    )
    expect(chat_session.reload.pinned_context).to be_nil
    expect(AppEvents).to have_received(:broadcast).with(hash_including(
      user:, resource: "chat", id: chat_session.id,
      payload: hash_including(action: "update_header", chat: hash_including(pinned_context: chat_session.pinned_context))
    )).at_least(:once)
  end
end
