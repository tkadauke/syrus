module Monitors
  # What the editor reads and what a save answers. The answer to a save says
  # whether the new version is current or held for approval, so the UI never
  # has to infer it.
  class EditorState
    def initialize(monitor)
      @monitor = monitor
    end

    def call
      version = @monitor.current_version
      held = @monitor.versions.pending.order(:number).last
      {
        monitor: {
          id: @monitor.id,
          action_target: ActionProvider.identity(@monitor),
          name: @monitor.name,
          target_id: @monitor.target_id,
          interval_minutes: @monitor.interval_minutes,
          after_deploy: @monitor.after_deploy,
          alert_policy: @monitor.alert_policy,
          notification_channels: Array(@monitor.notification_channels),
          product_regression_handling: @monitor.product_regression_handling
        },
        definition: version&.definition,
        version_number: version&.number,
        pending_version_number: held&.number
      }
    end

    # The answer to creating or changing a monitor (RuleService::UpdateOutcome).
    def self.outcome(outcome)
      version = outcome.version
      {
        monitor_id: outcome.monitor.id,
        version: version && version_json(version),
        held_for_approval: outcome.held_for_approval?,
        changes: outcome.diff ? outcome.diff.to_summary : []
      }
    end

    # The answer to an approval or a rejection.
    def self.decision(version)
      { monitor_id: version.monitor_id, version: version_json(version.reload) }
    end

    def self.version_json(version)
      {
        number: version.number,
        approval_state: version.approval_state,
        pending: version.pending?,
        loosening: version.loosening,
        current: version.current?
      }
    end
  end
end
