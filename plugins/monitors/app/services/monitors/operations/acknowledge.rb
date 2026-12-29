module Monitors
  module Operations
    class Acknowledge < FailureAction
      def check
        resolved = failure_lookup
        return resolved unless resolved.ok?

        failure = resolved.value
        result = rules.check_acknowledge_failure(failure, reason: params["reason"], actor: actor)
        return result unless result.ok?

        preview(failure, operation: "acknowledge", reason: params["reason"].to_s.strip)
      end

      def execute
        resolved = failure_lookup
        return resolved unless resolved.ok?

        result = rules.acknowledge_failure(resolved.value, reason: params["reason"], actor: actor)
        result.ok? ? Result.ok(Executed.new(record: result.value, facts: { failure_id: result.value.id })) : result
      end
    end
  end
end
