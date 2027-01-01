module Invariants
  class OverdueChatWakeups < Base
    DEFAULTS = { grace: 30.minutes }.freeze

    def violations
      return [] unless scope.all?

      ChatWakeup.pending.where("fire_at < ?", now - options.fetch(:grace)).order(:id).map do |wakeup|
        details = { chat_session_id: wakeup.chat_session_id, fire_at: iso(wakeup.fire_at), fire_retry_at: iso(wakeup.fire_retry_at) }
        violation(
          severity: :warning,
          subject_type: "ChatWakeup",
          subject_id: wakeup.id,
          since: wakeup.fire_at,
          message_params: details.merge(wakeup_id: wakeup.id, fire_retry_at: details[:fire_retry_at] || "—"),
          affected_ids: { chat_session_ids: [ wakeup.chat_session_id ], chat_wakeup_ids: [ wakeup.id ] },
          details: details
        )
      end
    end
  end
end
