module Monitors
  module Investigations
    # Hands an investigation to the operator as a decision. An `inconclusive`
    # verdict and a failed investigation each go here, once: the escalation is
    # stamped before anything is sent, so a retried callback or a second process
    # cannot tell the operator twice, and nothing is retried. The investigation
    # itself is never restarted.
    class Escalation
      REASONS = %w[inconclusive failed].freeze

      def call(investigation, reason)
        reason = reason.to_s
        raise ArgumentError, "unknown escalation reason #{reason.inspect}" unless REASONS.include?(reason)

        stamped = Investigation.where(id: investigation.id, escalated_at: nil)
          .update_all(escalated_at: Time.current, escalation_reason: reason, updated_at: Time.current) == 1
        investigation.reload
        Alerts.investigation_escalated(investigation) if stamped
        stamped
      rescue StandardError => error
        Rails.logger.error("[Monitors::Investigations] escalation of #{investigation.id}: #{error.class}: #{error.message}")
        false
      end
    end
  end
end
