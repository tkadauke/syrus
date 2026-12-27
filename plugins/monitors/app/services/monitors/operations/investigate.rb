module Monitors
  module Operations
    # An investigation is a Job, and Jobs for incidents arrive with the
    # investigations work; until then every request is refused with a typed
    # reason, after the incident has been checked.
    class Investigate < Base
      def check
        resolved = resolve(:incident_lookup)
        return resolved unless resolved.ok?

        incident = resolved.value.first
        return refused(:incident_not_open, state: incident.state) unless incident.open?

        refused(:investigation_unavailable)
      end

      def execute = check
    end
  end
end
