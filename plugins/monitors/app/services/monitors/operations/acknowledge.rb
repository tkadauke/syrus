module Monitors
  module Operations
    class Acknowledge < Base
      def check
        resolved = resolve(:incident_lookup)
        return resolved unless resolved.ok?

        incident = resolved.value.first
        result = rules.check_acknowledge_incident(incident, reason: params["reason"], actor: actor)
        return result unless result.ok?

        Result.ok({ operation: "acknowledge", incident: { id: incident.id, monitor_id: incident.monitor_id, step_id: incident.step_id, outcome_code: incident.outcome_code }, reason: params["reason"].to_s.strip })
      end

      def execute
        resolved = resolve(:incident_lookup)
        return resolved unless resolved.ok?

        result = rules.acknowledge_incident(resolved.value.first, reason: params["reason"], actor: actor)
        result.ok? ? Result.ok(Executed.new(record: result.value, facts: {})) : result
      end
    end
  end
end
