class ChatScopedEventEvaluatorJob < ApplicationJob
  queue_as :chat

  limits_concurrency to: 1, group: ChatTurnJob::CONCURRENCY_GROUP, key: ->(_event_id, chat_session_id = nil) {
    "chat:#{chat_session_id || ChatScopedEvent.find_by(id: _event_id)&.chat_session_id}"
  }, duration: 15.minutes

  def perform(chat_scoped_event_id, chat_session_id = nil)
    event = ChatScopedEvent.includes(:chat_session).find_by(id: chat_scoped_event_id)
    return unless event
    return if chat_session_id.present? && event.chat_session_id != chat_session_id.to_i
    return if event.chat_session.deleted?
    return if event.terminal_delivery?
    return if event.deterministic?

    result = ChatEventEvaluator.new(event: event, chat_session: event.chat_session).call
    ChatScopedEventWakeup.new(event: event.reload, evaluator_result: result).call
  rescue ChatProviders::ConfigurationError => error
    provider = event&.chat_session&.chat_provider
    event&.record_terminal_provider_failure!(provider: provider, error: error)
    Rails.logger.error(
      "[ChatScopedEventEvaluatorJob] terminal provider configuration failure " \
      "chat_session_id=#{event&.chat_session_id.inspect} chat_scoped_event_id=#{event&.id.inspect} " \
      "provider=#{provider.inspect}: #{error.class}: #{error.message}"
    )
  end
end
