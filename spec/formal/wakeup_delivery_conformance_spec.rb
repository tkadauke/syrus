require "rails_helper"

# The fixture covers every wakeup state and every boolean input read by the
# recurring sweep and locked fire job. WakeupTurn is the delivery boundary;
# its return value is varied while the real job owns state transitions.
RSpec.describe "Chat wakeup delivery model conformance" do
  include ActiveJob::TestHelper

  FormalConformance.cases("wakeup_delivery").each do |example|
    status, due, deleted, turn_in_flight, agent_busy, delivery_succeeds,
      sweep_enqueues, status_after_fire, fire_requeues =
      example.values_at(
        "status", "due", "deleted", "turn_in_flight", "agent_busy", "delivery_succeeds",
        "sweep_enqueues", "status_after_fire", "fire_requeues"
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
      wakeup = ChatWakeup.create!(
        chat_session: chat,
        user: user,
        prompt: "Check the pending work.",
        fire_at: due ? now : now + 1.minute,
        state: status
      )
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
    end
  end
end
