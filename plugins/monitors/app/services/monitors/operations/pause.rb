module Monitors
  module Operations
    # Disables a monitor, or one step of it, with a reason and an optional
    # expiry. A step disabled without an expiry loosens the check, so the new
    # version is held for approval like any other loosening change.
    class Pause < Base
      def check
        resolved = resolve(:monitor_lookup, :expiry_lookup)
        return resolved unless resolved.ok?

        monitor, expiry = resolved.value
        result = step_id ? rules.check_set_step_enabled(monitor, step_id: step_id, enabled: false, reason: params["reason"].to_s, until_time: expiry, actor: actor) :
                           rules.check_set_monitor_enabled(monitor, enabled: false, reason: params["reason"].to_s, until_time: expiry)
        return result unless result.ok?

        facts = step_id ? version_facts(result.value) : { held_for_approval: false, loosening: false }
        Result.ok({ operation: "pause", monitor: { id: monitor.id, name: monitor.name }, step_id: step_id, until: expiry&.utc&.iso8601 }.merge(facts))
      end

      def execute
        resolved = resolve(:monitor_lookup, :expiry_lookup)
        return resolved unless resolved.ok?

        monitor, expiry = resolved.value
        if step_id
          result = rules.set_step_enabled(monitor, step_id: step_id, enabled: false, reason: params["reason"].to_s, until_time: expiry, actor: actor)
        else
          result = rules.set_monitor_enabled(monitor, enabled: false, reason: params["reason"].to_s, until_time: expiry)
          rules.cancel_runs_of(monitor, reason: "operator_request") if result.ok?
        end
        return result unless result.ok?

        Result.ok(Executed.new(record: monitor, facts: step_id ? version_facts(result.value) : {}))
      end
    end
  end
end
