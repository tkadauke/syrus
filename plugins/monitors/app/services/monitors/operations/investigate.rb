module Monitors
  module Operations
    # Starts the investigation of an open incident (DOC-49 section 10 step 4)
    # when the alert policy has not: an investigation-only Job whose input is the
    # whole failing run. At most one investigation exists per incident, and a
    # failed one is never started again.
    class Investigate < Base
      def check
        resolved = resolve(:incident_lookup)
        return resolved unless resolved.ok?

        incident = resolved.value.first
        checked = starter.check(incident)
        return checked unless checked.ok?

        Result.ok({ operation: "investigate", incident: { id: incident.id, monitor_id: incident.monitor_id, step_id: incident.step_id, outcome_code: incident.outcome_code } })
      end

      def execute
        resolved = resolve(:incident_lookup)
        return resolved unless resolved.ok?

        started = starter.call(resolved.value.first, started_by: "operator", actor: actor)
        return started unless started.ok?

        investigation = started.value
        Result.ok(Executed.new(record: investigation, facts: { investigation_id: investigation.id, job_id: investigation.job_id, state: investigation.state }))
      end

      private

      def starter = @starter ||= Investigations::Starter.new
    end
  end
end
