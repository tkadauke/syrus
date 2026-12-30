module Monitors
  module Operations
    class FailureAction < Base
      # Keep a checked card executable by a worker from before the rename.
      def initialize(...)
        super
        params["incident_id"] = params["failure_id"] if params.key?("failure_id") && !params.key?("incident_id")
      end

      private

      def failure_lookup = FailureLookup.call(params)

      def preview(failure, **facts)
        entry = { id: failure.id, failure_id: failure.id, monitor_id: failure.monitor_id,
                  step_id: failure.step_id, outcome_code: failure.outcome_code }
        Result.ok(facts.merge(failure_id: failure.id, failure: entry, incident: entry))
      end
    end
  end
end
