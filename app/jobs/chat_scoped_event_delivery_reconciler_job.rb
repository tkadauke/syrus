class ChatScopedEventDeliveryReconcilerJob < ApplicationJob
  queue_as :low_priority_maintenance

  def perform
    ChatScopedEvent.includes(:chat_wakeup, chat_session: :user)
      .where(delivery_kind: "deterministic", delivery_state: %w[pending enqueued failed])
      .where("created_at >= ?", 7.days.ago)
      .order(:id)
      .limit(100)
      .find_each { |event| ChatDeterministicEventDelivery.enqueue!(event) }
  end
end
