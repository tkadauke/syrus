module Monitors
  # The failures panel of a monitor page: the open failures, and the most
  # recent closed ones. Every field is a stored value; nothing is read from a
  # message.
  class MonitorFailures
    PAST_LIMIT = 20

    def initialize(monitor)
      @monitor = monitor
    end

    def call(failure_id: nil)
      past = scope.closed.order(closed_at: :desc, id: :desc).limit(PAST_LIMIT).to_a
      linked_id = parse_linked_id(failure_id.to_s)
      if linked_id && past.none? { |row| row.id == linked_id }
        linked = scope.closed.find_by(id: linked_id)
        past << linked if linked
      end
      {
        available: true,
        open: scope.opened.order(opened_at: :desc, id: :desc).map { |failure| self.class.entry(failure) },
        past: past.map { |failure| self.class.entry(failure) }
      }
    end

    def self.entry(failure)
      {
        id: failure.id,
        action_focus: ActionProvider.alert_choice(failure).except(:label),
        failure_id: failure.id,
        incident_id: failure.id,
        state: failure.state,
        step_id: failure.step_id,
        outcome_code: failure.outcome_code,
        failure_count: failure.failure_count,
        consecutive_passes: failure.consecutive_passes,
        close_after_passes: Failure::CLOSE_AFTER_PASSES,
        first_run_id: failure.first_run_id,
        last_run_id: failure.last_run_id,
        opened_at: failure.opened_at&.iso8601,
        last_failure_at: failure.last_failure_at&.iso8601,
        closed_at: failure.closed_at&.iso8601,
        acknowledged: failure.acknowledged?,
        acknowledged_at: failure.acknowledged_at&.iso8601,
        acknowledged_by_id: failure.acknowledged_by_id,
        acknowledgement_reason: failure.acknowledgement_reason,
        deploys: DeploysBetween.for_incident(failure),
        investigation: InvestigationView.call(failure.investigation),
        can_investigate: InvestigationView.startable?(failure)
      }
    end

    private

    def parse_linked_id(value)
      return unless value.bytesize.between?(1, 18)

      id = Integer(value, 10, exception: false)
      id if id&.positive? && id.to_s == value
    end

    def scope = Failure.where(monitor_id: @monitor.id).includes(:investigation, monitor: [ :target, :template ])
  end
end
