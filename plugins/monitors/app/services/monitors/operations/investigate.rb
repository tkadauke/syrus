module Monitors
  module Operations
    # Starts the one investigation of an open failure, by hand: from the
    # failure's button or from monitor_investigate. The alert policy starts the
    # same investigation through the same Starter, so there is one way to start
    # one. A failure that already has an investigation, or whose target links
    # no repository to file Jobs on, is refused with a typed reason.
    class Investigate < FailureAction
      def check
        resolved = failure_lookup
        return resolved unless resolved.ok?

        failure = resolved.value
        refusal = refusal_for(failure)
        return Result.refused(refusal) if refusal

        preview(failure, operation: "investigate", repository: failure.monitor.target.repository.slug)
      end

      def execute
        resolved = failure_lookup
        return resolved unless resolved.ok?

        started = Investigations::Starter.new.start(resolved.value, started_by: "operator")
        return started unless started.ok?

        Result.ok(Executed.new(record: started.value, facts: { failure_id: started.value.failure_id, investigation_id: started.value.id, job_id: started.value.job_id }))
      end

      private

      def refusal_for(failure)
        return Refusal.new(:incident_not_open, state: failure.state) unless failure.open?

        existing = Investigation.find_by(incident_id: failure.id)
        return Refusal.new(:investigation_already_started, investigation_id: existing.id) if existing
        return Refusal.new(:target_repository_unlinked, target_id: failure.monitor.target_id) if failure.monitor.target.repository.nil?

        nil
      end
    end
  end
end
