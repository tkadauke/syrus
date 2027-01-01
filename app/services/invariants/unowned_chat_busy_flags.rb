module Invariants
  # TurnFlag proves ownership, but no reconciler issue records its loss.
  class UnownedChatBusyFlags < Base
    DEFAULTS = { grace: 15.minutes }.freeze

    def violations
      return [] unless scope.all?

      # record_message_turn_state! sets last_message_at alongside the flag
      # without touching updated_at. Fall back for chats without a message.
      ChatSession.where(turn_in_flight: true, current_turn_message_id: nil)
        .where("COALESCE(last_message_at, updated_at) < ?", now - options.fetch(:grace))
        .order(:id).filter_map do |chat|
          next if ChatTurnLiveness.new(chat).other_chat_turn_job?

          since = chat.last_message_at || chat.updated_at
          violation(
            severity: :critical,
            subject_type: "ChatSession",
            subject_id: chat.id,
            since: since,
            message_params: { chat_id: chat.id, since: iso(since) },
            affected_ids: { chat_session_ids: [ chat.id ] },
            details: { chat_session_id: chat.id, last_message_at: iso(chat.last_message_at), updated_at: iso(chat.updated_at) }
          )
        end
    end
  end
end
