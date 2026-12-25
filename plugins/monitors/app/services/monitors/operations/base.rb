module Monitors
  # What an MCP tool does, apart from the transport. One class per tool: each
  # takes the tool's structured arguments, answers #check without changing
  # anything, and does the work in #execute. A tool that needs a confirmation
  # card checks first and offers the card only when the check is ok; when the
  # operator confirms, the pending action runs #execute again, so a change that
  # became impossible meanwhile is refused by the same rule service.
  #
  # Every answer is a Result: a value, or typed Refusals. Nothing here reads a
  # message.
  module Operations
    class Base
      # What #execute produced: the record to show as the result, and the facts
      # about it a card reports.
      Executed = Data.define(:record, :facts)

      attr_reader :params, :actor

      def initialize(params, actor:, rules: RuleService.new)
        @params = (params.respond_to?(:to_unsafe_h) ? params.to_unsafe_h : params.to_h).deep_stringify_keys
        @actor = actor
        @rules = rules
      end

      # The facts a card or an answer shows about the change, as a Hash; or the
      # refusals. Saves and starts nothing.
      def check = raise(NotImplementedError)

      # Does the work through the rule service. The value is what it created.
      def execute = raise(NotImplementedError)

      private

      attr_reader :rules

      def refused(code, **fields) = Result.refused(Refusal.new(code, **fields))

      def monitor_lookup
        found = Monitor.includes(:target, :current_version).find_by(id: params["monitor_id"])
        found ? Result.ok(found) : Result.refused(Refusal.new(:monitor_unknown, path: [ "monitor_id" ], id: params["monitor_id"].to_s))
      end

      def target_lookup
        found = Target.find_by(id: params["target_id"])
        found ? Result.ok(found) : Result.refused(Refusal.new(:target_unknown, path: [ "target_id" ], id: params["target_id"].to_s))
      end

      def incident_lookup
        found = Incident.find_by(id: params["incident_id"])
        found ? Result.ok(found) : Result.refused(Refusal.new(:incident_unknown, path: [ "incident_id" ]))
      end

      # The settings object, {} when omitted; anything else but an object is
      # refused.
      def settings_lookup
        value = params["settings"]
        return Result.ok({}) if value.nil?

        value.is_a?(Hash) ? Result.ok(value.symbolize_keys) : Result.refused(Refusal.new(:settings_not_object, path: [ "settings" ]))
      end

      # An ISO 8601 time, or nil when absent.
      def expiry_lookup
        return Result.ok(nil) if params["until"].blank?

        Result.ok(Time.iso8601(params["until"].to_s))
      rescue ArgumentError
        Result.refused(Refusal.new(:disable_expiry_invalid, path: [ "until" ], value: params["until"].to_s))
      end

      # Resolves several lookups in order; the first refusal wins.
      def resolve(*lookups)
        values = []
        lookups.each do |lookup|
          answer = send(lookup)
          return answer unless answer.ok?

          values << answer.value
        end
        Result.ok(values)
      end

      def step_id = params["step_id"].presence

      def version_facts(outcome)
        version = outcome.version
        {
          version_number: version&.number,
          held_for_approval: outcome.held_for_approval?,
          loosening: version&.loosening == true,
          changes: Array(version&.changes_summary)
        }
      end
    end
  end
end
