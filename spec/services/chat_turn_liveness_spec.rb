require "rails_helper"

RSpec.describe ChatTurnLiveness do
  it "uses the message recorded for the current turn, including a system wakeup" do
    chat = ChatSession.create!(user: Factories.user)
    chat.messages.create!(role: "user", content: { "text" => "earlier request" })
    wakeup = chat.messages.create!(role: "system", content: { "text" => "scheduled wakeup" })
    chat.begin_turn_for!(wakeup)

    expect(described_class.new(chat).turn_message).to eq(wakeup)
  end

  it "only treats an agent attributed to the chat as live" do
    chat = ChatSession.create!(user: Factories.user, workspace_path: "/tmp/liveness-chat")
    other_chat = ChatSession.create!(user: Factories.user)
    turn_message = chat.messages.create!(role: "system", content: { "text" => "wakeup" })
    chat.begin_turn_for!(turn_message)
    attributes = {
      kind: "agent", command: "codex exec", hostname: "worker-1",
      started_at: Time.current, pid: 1234
    }
    SpawnedProcess.create!(attributes.merge(
      chat_session: chat,
      workdir: "/different/workdir",
      resource_attribution: { "chat_turn_message_id" => turn_message.id }
    ))
    SpawnedProcess.create!(attributes.merge(chat_session: other_chat, workdir: chat.workspace_root.to_s))

    expect(described_class.new(chat)).to be_live_agent_process
  end

  it "does not treat an agent from an older turn in the same chat as live" do
    chat = ChatSession.create!(user: Factories.user)
    old_message = chat.messages.create!(role: "user", content: { "text" => "old" })
    turn_message = chat.messages.create!(role: "system", content: { "text" => "wakeup" })
    chat.begin_turn_for!(turn_message)
    SpawnedProcess.create!(
      chat_session: chat,
      kind: "agent",
      command: "codex exec",
      hostname: "worker-1",
      started_at: Time.current,
      pid: 1234,
      resource_attribution: { "chat_turn_message_id" => old_message.id }
    )

    expect(described_class.new(chat)).not_to be_live_agent_process
  end

  it "matches failed execution errors to multiple chat turns in one queue query" do
    # Solid Queue tables are not part of the normal single-database test schema,
    # so stub the batched queue query while exercising identity matching.
    allow(described_class).to receive(:failed_chat_turn_job_rows).and_return([
      [ { "arguments" => [ 12, 102 ] }, { "exception_class" => "OtherError" } ],
      [ { "arguments" => [ 11, 101 ] }, '{"exception_class":"SolidQueue::Processes::ProcessPrunedError"}' ]
    ])

    expect(described_class.failed_chat_turn_job_errors_for(11 => 101, 12 => 102)).to eq(
      11 => { "exception_class" => "SolidQueue::Processes::ProcessPrunedError" },
      12 => { "exception_class" => "OtherError" }
    )
  end
end
