module Monitors
  # What the six confirmation cards of the write tools share. The tool checked
  # the change before offering the card; confirming runs the same operation
  # again, so a change that became impossible meanwhile is refused by the rule
  # service with the same typed reason, never saved by accident.
  #
  # An including pending action names its tool in `action_key` (the key a
  # plugin card must carry to skip the generic ask) and its operation in
  # `operation_class`.
  module PendingChange
    def authorize_execution!
      raise ArgumentError, Refusal.new(:administrator_required).message unless user.admin?
    end

    def execute
      authorize_execution!
      progress!(execution_label)
      result = operation.execute
      raise ArgumentError, result.refusals.map(&:message).to_sentence unless result.ok?

      executed = result.value
      action.update!(payload: payload.merge("outcome" => executed.facts.deep_stringify_keys))
      executed.record
    end

    def validate_payload(errors)
      errors.add(:payload, "arguments are required") unless payload["arguments"].is_a?(Hash)
    end

    def action_detail = payload["summary"].to_s

    def presentation_label = payload["summary"].presence || self.class.action_key.to_s.humanize

    def presentation_detail = payload["detail"].presence

    # The card keeps showing what the change did after it ran.
    def self.included(base)
      base.extend(ClassMethods)
    end

    module ClassMethods
      def preload_tool_card_outcomes(actions) = actions.to_h { |action| [ action.id, new(action).tool_card_outcome ] }.compact

      def include_terminal_tool_card_outcome? = true
    end

    def tool_card_outcome
      outcome = payload["outcome"]
      outcome.is_a?(Hash) ? outcome.symbolize_keys : nil
    end

    private

    def operation = self.class.operation_class.new(payload.fetch("arguments"), actor: user)
  end
end
