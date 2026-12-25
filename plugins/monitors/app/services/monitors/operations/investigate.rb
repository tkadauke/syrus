module Monitors
  module Operations
    # Starts the one investigation of an open incident, by hand: from the
    # incident's button or from monitor_investigate. The alert policy starts the
    # same investigation through the same Starter, so there is one way to start
    # one. An incident that already has an investigation, or whose target links
    # no repository to file Jobs on, is refused with a typed reason.
    class Investigate < Base
      def check
        resolved = resolve(:incident_lookup)
        return resolved unless resolved.ok?

        incident = resolved.value.first
        refusal = refusal_for(incident)
        return Result.refused(refusal) if refusal

        Result.ok(
          operation: "investigate",
          incident: { id: incident.id, monitor_id: incident.monitor_id, step_id: incident.step_id, outcome_code: incident.outcome_code },
          repository: incident.monitor.target.repository.slug
        )
      end

      def execute
        resolved = resolve(:incident_lookup)
        return resolved unless resolved.ok?

        started = Investigations::Starter.new.start(resolved.value.first, started_by: "operator")
        return started unless started.ok?

        Result.ok(Executed.new(record: started.value, facts: { investigation_id: started.value.id, job_id: started.value.job_id }))
      end

      private

      def refusal_for(incident)
        return Refusal.new(:incident_not_open, state: incident.state) unless incident.open?

        existing = Investigation.find_by(incident_id: incident.id)
        return Refusal.new(:investigation_already_started, investigation_id: existing.id) if existing
        return Refusal.new(:target_repository_unlinked, target_id: incident.monitor.target_id) if incident.monitor.target.repository.nil?

        nil
      end
    end
  end
end
