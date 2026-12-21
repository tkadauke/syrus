require "rails_helper"

# The fixture covers every wakeup state and every boolean input read by the
# recurring sweep and locked fire job. WakeupTurn is the delivery boundary;
# its return value is varied while the real job owns state transitions.
RSpec.describe "Chat wakeup delivery model conformance" do
  include ActiveJob::TestHelper

  def create_wakeup(chat:, user:, status:, fire_at:)
    ChatWakeup.create!(
      chat_session: chat,
      user: user,
      prompt: "Check the pending work.",
      fire_at: fire_at,
      state: status
    )
  end

  def cancel_wakeup_through_tool(chat, wakeup)
    server = MCP::Server.new(
      name: "formal-wakeup-conformance",
      tools: [ Mcp::Tools::CancelWakeupTool ],
      server_context: { chat_session: chat }
    )
    server.handle_json(
      { jsonrpc: "2.0", id: 1, method: "tools/call",
        params: { name: "cancel_wakeup", arguments: { wakeup_id: wakeup.id } } }.to_json
    )
  end

  FormalConformance.cases("wakeup_delivery").each do |example|
    status, due, deleted, turn_in_flight, agent_busy, delivery_succeeds,
      sweep_enqueues, status_after_fire, fire_requeues, status_after_cancel,
      status_after_chat_delete =
      example.values_at(
        "status", "due", "deleted", "turn_in_flight", "agent_busy", "delivery_succeeds",
        "sweep_enqueues", "status_after_fire", "fire_requeues", "status_after_cancel",
        "status_after_chat_delete"
      )

    it "matches status=#{status}, due=#{due}, deleted=#{deleted}, turn_in_flight=#{turn_in_flight}, agent_busy=#{agent_busy}, delivery=#{delivery_succeeds}" do
      now = Time.zone.parse("2026-12-21 12:00:00 UTC")
      user = Factories.user
      chat = ChatSession.create!(user: user, turn_in_flight: turn_in_flight)
      if agent_busy
        SpawnedProcess.create!(
          chat_session: chat,
          kind: "agent",
          command: "codex exec",
          hostname: "worker-1",
          pid: 1234,
          started_at: now
        )
      end
      wakeup = create_wakeup(chat: chat, user: user, status: status, fire_at: due ? now : now + 1.minute)
      chat.update_column(:deleted_at, now) if deleted
      clear_enqueued_jobs

      ChatWakeupSweepJob.perform_now(now: now)
      expect(ChatWakeupFireJob).to(have_been_enqueued.with(wakeup.id).once) if sweep_enqueues
      expect(ChatWakeupFireJob).not_to have_been_enqueued.with(wakeup.id) unless sweep_enqueues

      clear_enqueued_jobs
      turn = instance_double(ChatSession::WakeupTurn, run: delivery_succeeds ? Object.new : nil)
      allow(ChatSession::WakeupTurn).to receive(:new).with(wakeup).and_return(turn)
      ChatWakeupFireJob.perform_now(wakeup.id)

      expect(wakeup.reload.state).to eq(status_after_fire)
      if fire_requeues
        expect(ChatWakeupFireJob).to have_been_enqueued.with(wakeup.id).once
      else
        expect(ChatWakeupFireJob).not_to have_been_enqueued.with(wakeup.id)
      end

      cancel_chat = ChatSession.create!(user: user)
      explicitly_cancelled = create_wakeup(
        chat: cancel_chat, user: user, status: status, fire_at: now + 1.minute
      )
      cancel_wakeup_through_tool(cancel_chat, explicitly_cancelled)
      expect(explicitly_cancelled.reload.state).to eq(status_after_cancel)

      delete_chat = ChatSession.create!(user: user)
      deletion_cancelled = create_wakeup(
        chat: delete_chat, user: user, status: status, fire_at: now + 1.minute
      )
      delete_chat.soft_delete_by!(user)
      expect(deletion_cancelled.reload.state).to eq(status_after_chat_delete)
    end
  end
end
