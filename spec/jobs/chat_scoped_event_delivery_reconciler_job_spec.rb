require "rails_helper"

RSpec.describe ChatScopedEventDeliveryReconcilerJob do
  include ActiveJob::TestHelper

  let(:user) { Factories.user }
  let(:chat) { ChatSession.create!(user: user) }

  it "recreates one missing deterministic wakeup and remains idempotent" do
    event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_failed", payload: { "job_id" => 9 },
      delivery_kind: "deterministic", delivery_state: "pending", evaluator_state: "completed")

    2.times { described_class.perform_now }

    expect(event.reload).to have_attributes(delivery_state: "enqueued", chat_wakeup_id: ChatWakeup.sole.id)
    expect(ChatWakeup.count).to eq(1)
  end

  it "passes preloaded delivery associations through reconciliation" do
    event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_failed", payload: { "job_id" => 10 },
      delivery_kind: "deterministic", delivery_state: "pending", evaluator_state: "completed")
    allow(ChatDeterministicEventDelivery).to receive(:enqueue!).and_wrap_original do |method, scoped_event|
      expect(scoped_event.association(:chat_session)).to be_loaded
      expect(scoped_event.association(:chat_wakeup)).to be_loaded
      expect(scoped_event.chat_session.association(:user)).to be_loaded
      method.call(scoped_event)
    end

    described_class.perform_now

    expect(event.reload.delivery_state).to eq("enqueued")
  end

  it "leaves dismissed and visibly delivered events alone" do
    dismissed = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_failed", payload: { "job_id" => 1 },
      delivery_kind: "deterministic", delivery_state: "dismissed", evaluator_state: "completed",
      dismissed_at: Time.current, dismissal_reason: "Already known")
    delivered = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_landed", payload: { "job_id" => 1 },
      delivery_kind: "deterministic", delivery_state: "delivered", evaluator_state: "completed",
      delivered_at: Time.current)

    described_class.perform_now

    expect([ dismissed.reload.delivery_state, delivered.reload.delivery_state ]).to eq(%w[dismissed delivered])
    expect(ChatWakeup.count).to eq(0)
  end

  it "turns delivery to a deleted chat into a safe terminal dismissal" do
    event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_failed", payload: { "job_id" => 2 },
      delivery_kind: "deterministic", delivery_state: "pending", evaluator_state: "completed")
    chat.update!(deleted_at: Time.current)

    described_class.perform_now

    expect(event.reload).to have_attributes(delivery_state: "dismissed", dismissal_reason: "Originating chat was deleted.")
    expect(ChatWakeup.count).to eq(0)
  end

  it "does not overwrite a concurrent successful enqueue while recording a failure" do
    event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_failed", payload: { "job_id" => 11 },
      delivery_kind: "deterministic", delivery_state: "pending", evaluator_state: "completed")
    delivery = ChatDeterministicEventDelivery.new(event)
    allow(chat.wakeups).to receive(:create!).and_raise(ActiveRecord::ConnectionFailed, "transient failure")
    allow(delivery).to receive(:record_delivery_failure!).and_wrap_original do |method, error|
      wakeup = ChatWakeup.create!(chat_session: chat, user: user, prompt: "Concurrent delivery", fire_at: Time.current)
      event.update!(delivery_state: "enqueued", chat_wakeup: wakeup)
      method.call(error)
    end

    expect { delivery.enqueue! }.to raise_error(ActiveRecord::ConnectionFailed, "transient failure")
    expect(event.reload).to have_attributes(delivery_state: "enqueued", delivery_error: nil)

    described_class.perform_now

    expect(ChatWakeup.count).to eq(1)
  end

  it "records an uncontested enqueue failure for reconciliation" do
    event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_failed", payload: { "job_id" => 12 },
      delivery_kind: "deterministic", delivery_state: "pending", evaluator_state: "completed")
    allow(chat.wakeups).to receive(:create!).and_raise(ActiveRecord::ConnectionFailed, "transient failure")

    expect { ChatDeterministicEventDelivery.enqueue!(event) }
      .to raise_error(ActiveRecord::ConnectionFailed, "transient failure")
    expect(event.reload).to have_attributes(delivery_state: "failed", delivery_error: "transient failure")
  end
end
