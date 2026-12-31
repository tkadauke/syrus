require "rails_helper"
require_relative "../../support/muse_spec_support"

RSpec.describe ChatSessionRehydrator::Muse do
  include MuseSpecSupport

  before do
    muse_plugin.update!(enabled: true)
  end

  let(:user) { Factories.user }
  let(:prompt) { "hello" }
  let(:chat) { ChatSessions::Creator.new(user:, provider: "muse", prompt:).call.chat_session }

  it "rehydrates canonical chat messages into Muse event JSONL" do
    muse_message(chat:, role: "assistant", content: [
      { "type" => "text", "text" => "I'll check." },
      { "type" => "thinking", "thinking" => "private" }
    ])
    muse_tool_exchange(chat:, id: "toolu_1", name: "syrus-chat-sidecar.read_job",
      input: { "job_id" => 123 }, result: { "state" => "open" })

    jsonl = described_class.new(chat, session_id: "muse-session", cwd: "/tmp/workspace").call
    lines = jsonl.lines.map { |line| JSON.parse(line) }

    expect(lines.map { |line| line.fetch("payload_type") }).to eq([
      "run.session.created",
      "turn.input.user",
      "assistant.message",
      "tool.call",
      "tool.result"
    ])
    expect(lines.first.fetch("payload")).to include("session_id" => "muse-session", "cwd" => "/tmp/workspace")
    expect(lines.third.fetch("payload")).to eq("text" => "I'll check.")
    expect(lines.fourth.fetch("payload")).to include(
      "id" => "toolu_1",
      "server" => "syrus-chat-sidecar",
      "name" => "read_job",
      "input" => { "job_id" => 123 }
    )
    expect(ClaudeTranscript.new(jsonl).summary.session_id).to eq("muse-session")
    expect(ClaudeTranscript.new(jsonl).summary.tool_call_counts).to include("syrus-chat-sidecar.read_job" => 1)
  end

  it "does not rehydrate deleted messages" do
    message = muse_message(chat:, role: "user", content: { "text" => "deleted secret" })
    message.soft_delete_by!(user)

    jsonl = described_class.new(chat, session_id: "muse-session", cwd: "/tmp/workspace").call

    expect(jsonl).to include(prompt)
    expect(jsonl).not_to include("deleted secret")
  end
end
