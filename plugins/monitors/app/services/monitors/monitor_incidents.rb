module Monitors
  # The incidents panel of a monitor page: the open incidents, and the most
  # recent closed ones. Every field is a stored value; nothing is read from a
  # message.
  class MonitorIncidents
    PAST_LIMIT = 20

    def initialize(monitor)
      @monitor = monitor
    end

    def call
      {
        available: true,
        open: scope.opened.order(opened_at: :desc, id: :desc).map { |incident| self.class.entry(incident) },
        past: scope.closed.order(closed_at: :desc, id: :desc).limit(PAST_LIMIT).map { |incident| self.class.entry(incident) }
      }
    end

    def self.entry(incident)
      {
        id: incident.id,
        state: incident.state,
        step_id: incident.step_id,
        outcome_code: incident.outcome_code,
        failure_count: incident.failure_count,
        consecutive_passes: incident.consecutive_passes,
        close_after_passes: Incident::CLOSE_AFTER_PASSES,
        first_run_id: incident.first_run_id,
        last_run_id: incident.last_run_id,
        opened_at: incident.opened_at&.iso8601,
        last_failure_at: incident.last_failure_at&.iso8601,
        closed_at: incident.closed_at&.iso8601,
        acknowledged: incident.acknowledged?,
        acknowledged_at: incident.acknowledged_at&.iso8601,
        acknowledged_by_id: incident.acknowledged_by_id,
        acknowledgement_reason: incident.acknowledgement_reason,
        deploys: DeploysBetween.for_incident(incident),
        investigation: InvestigationView.call(incident.investigation),
        can_investigate: InvestigationView.startable?(incident)
      }
    end

    private

    def scope = Incident.where(monitor_id: @monitor.id).includes(:investigation, monitor: :target)
  end
end
