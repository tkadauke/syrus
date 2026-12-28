require "json"

class ChatDeterministicEventDelivery
  def self.enqueue!(event) = new(event).enqueue!

  def initialize(event)
    @event = event
  end

  def enqueue!
    wakeup = nil
    ChatScopedEvent.transaction do
      event = ChatScopedEvent.lock.find(@event.id)
      chat_session = associated_record(:chat_session, event.chat_session_id) || event.chat_session
      wakeup = if event.has_attribute?(:chat_wakeup_id) && event.chat_wakeup_id
        associated_record(:chat_wakeup, event.chat_wakeup_id) || event.chat_wakeup
      end
      return wakeup if event.terminal_delivery?
      return wakeup if event.delivery_state == "enqueued" && wakeup&.pending?
      return wakeup if event.delivery_state == "enqueued" && wakeup&.fired? && event.updated_at > 30.minutes.ago
      return wakeup if event.delivery_state == "enqueued" && (chat_session.turn_in_flight? || chat_session.agent_busy?)
      if chat_session.deleted?
        event.mark_dismissed!(reason: "Originating chat was deleted.")
        return
      end

      wakeup = chat_session.wakeups.create!(
        user: chat_session.user,
        prompt: prompt_for(event),
        fire_at: Time.current,
        metadata: {
          "source" => "deterministic_job_outcome",
          "kind" => "deterministic_job_outcome",
          "scoped_event_id" => event.id,
          "scoped_event" => event.payload.merge("scoped_event_id" => event.id)
        }
      )
      attrs = { delivery_state: "enqueued" }
      attrs[:delivery_error] = nil if event.has_attribute?(:delivery_error)
      attrs[:chat_wakeup_id] = wakeup.id if event.has_attribute?(:chat_wakeup_id)
      event.update!(attrs)
    end
    wakeup
  rescue StandardError => error
    record_delivery_failure!(error)
    raise
  end

  private

  def associated_record(name, expected_id)
    association = @event.association(name)
    return unless association.loaded?

    record = association.target
    record if record&.id == expected_id
  end

  def record_delivery_failure!(error)
    return unless @event.persisted? && @event.has_attribute?(:delivery_error)

    ChatScopedEvent.transaction(requires_new: true) do
      event = ChatScopedEvent.lock.find_by(id: @event.id)
      next unless event
      next unless event.delivery_state.in?(%w[pending failed])
      next if event.has_attribute?(:chat_wakeup_id) && event.chat_wakeup_id.present?

      event.mark_delivery_failed!(error)
    end
  rescue StandardError => recording_error
    Rails.logger.error(
      "[ChatDeterministicEventDelivery] could not record failure for event #{@event.id}: " \
      "#{recording_error.class}: #{recording_error.message}"
    )
  end

  def prompt_for(event)
    <<~PROMPT.strip
      A meaningful outcome occurred for work associated with a confirmed proposal in this chat.

      Inspect the current referenced Job, Epic, or landing unit and related state before deciding what is useful. Then either respond or act normally, or call dismiss_chat_event with a concise reason when the full conversation shows that no operator-facing response or action is useful. Do not dismiss before inspecting current state.

      Triggering event:
      #{JSON.pretty_generate(event.payload)}
    PROMPT
  end
end
