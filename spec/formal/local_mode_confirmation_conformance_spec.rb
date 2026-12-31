require "rails_helper"

RSpec.describe "LocalModeConfirmation Lean conformance" do
  let_it_be(:owner) { Factories.user }
  let_it_be(:participant) { Factories.user }
  let_it_be(:chat) { ChatSession.create!(user: owner, mode: "local", conversation_kind: "group") }

  it "matches every daemon, workspace, turn, and owner-author fixture" do
    # Act as the daemon on the other side of the channel so execution can
    # finish synchronously, and check which calls reached it.
    allow(ActionCable.server).to receive(:broadcast).and_wrap_original do |original, stream, event, **options|
      if event.is_a?(Hash) && event[:type] == "dispatch" && event[:tool_call_id]
        call = LocalToolCall.find(event[:tool_call_id])
        call.complete!(result: { "ok" => true }) if call.chat_session_id == chat.id
      end
      original.call(stream, event, **options)
    end
    FormalConformance.cases("local_mode_confirmation").each do |example|
      confirmed_message = chat.messages.create!(role: "user", content: { "text" => "confirm" }, sender_user: owner)
      current_author = example.fetch("owner_started") ? owner : participant
      confirmed_message.update!(sender_user: current_author)

      confirmed_session = chat.create_local_daemon_session!(
        user: owner, auth_token: SecureRandom.hex(16), connection_id: "confirmed",
        daemon_workspace_root: "/confirmed", daemon_repo: "owner/repo", daemon_branch: "main"
      )
      payload = Mcp::Tools::LocalToolDispatch.approval_payload(
        "run_command", { "command" => "true" },
        daemon_session: confirmed_session, turn_message: confirmed_message
      )
      payload["daemon_connection_id"] = "other" unless example.fetch("daemon_matches")
      payload["workspace_root"] = "/other" unless example.fetch("workspace_matches")
      payload["turn_message_id"] = -1 unless example.fetch("turn_message_matches")
      payload["turn_author_id"] = owner.id + participant.id + 1 unless example.fetch("turn_author_matches")
      action = chat.pending_actions.create!(
        action: "local_tool_call", requested_by: "agent",
        payload: payload
      )

      command = PendingActions::LocalToolCall.new(action)
      owner_turn = Mcp::Tools::LocalToolDispatch.owner_started_turn?(
        chat, { current_message: confirmed_message }
      )
      if example.fetch("executes")
        command.execute
        expect(confirmed_session.tool_calls.sole).to have_attributes(state: "completed", tool_name: "run_command")
      else
        expect { command.execute }.to raise_error(ArgumentError), -> { "fixture mismatch: #{example.inspect}" }
        expect(confirmed_session.tool_calls).to be_empty
      end
      expect(owner_turn).to eq(example.fetch("owner_started"))
      action.destroy!
      confirmed_session.destroy!
      confirmed_message.destroy!
    end
  end
end
