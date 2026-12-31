require "rails_helper"

RSpec.describe "loop MCP tools", :full_chat_access do
  let_it_be(:user) { Factories.user }
  let_it_be(:chat) { ChatSession.create!(user: user) }
  let(:context) { { chat_session: chat } }

  it "starts, lists, pauses, resumes, and stops a chat-scoped loop" do
    started = Mcp::Tools::StartLoopTool.call(prompt: "Check work", server_context: context)
    loop_id = JSON.parse(started.content.first.fetch(:text)).dig("loop", "id")

    expect(Mcp::Tools::ListLoopsTool.call(server_context: context)).not_to be_error
    expect(Mcp::Tools::PauseLoopTool.call(loop_id: loop_id, server_context: context)).not_to be_error
    expect(chat.chat_loops.find(loop_id)).to be_paused
    expect(Mcp::Tools::ResumeLoopTool.call(loop_id: loop_id, server_context: context)).not_to be_error
    expect(Mcp::Tools::StopLoopTool.call(loop_id: loop_id, reason: "done", server_context: context)).not_to be_error
    expect(chat.chat_loops.find(loop_id)).to be_stopped
  end

  it "rejects a loop id from another chat" do
    other = ChatSession.create!(user: user)
    foreign_loop = other.chat_loops.create!(user: user, prompt: "foreign", cadence: "immediate", status: "active", expires_at: 1.day.from_now)

    expect(Mcp::Tools::StopLoopTool.call(loop_id: foreign_loop.id, server_context: context)).to be_error
  end

  it "keeps an immediate prompt that begins with an interval-shaped token intact" do
    result = Mcp::Tools::StartLoopTool.call(prompt: "5m review the report", server_context: context)
    loop_id = JSON.parse(result.content.first.fetch(:text)).dig("loop", "id")

    expect(chat.chat_loops.find(loop_id)).to have_attributes(
      cadence: "immediate",
      interval_seconds: nil,
      prompt: "5m review the report"
    )
  end
end
