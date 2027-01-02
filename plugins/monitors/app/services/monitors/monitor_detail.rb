module Monitors
  # What the monitor page shows about one monitor: its current steps with
  # their assertions, schedule, alert policy, enabled state and the incidents
  # panel. History and versions are separate reads (RunHistory, VersionList).
  class MonitorDetail
    def initialize(monitor, now: Time.current)
      @monitor = monitor
      @now = now
    end

    def call(failure_id: nil)
      summary = MonitorSummaries.new([ @monitor ], now: @now).call.fetch(@monitor.id)
      failures = MonitorFailures.new(@monitor).call(failure_id: failure_id)
      {
        monitor: settings(summary),
        steps: steps(definition["steps"]),
        teardown: steps(definition["teardown"]),
        pending_versions: @monitor.versions.pending.count,
        deploys: recent_deploys,
        deploys_since_last_pass: deploys_since_last_pass,
        failures: failures,
        incidents: failures
      }
    end

    RECENT_DEPLOYS = 10

    private

    def recent_deploys
      DeployEvent.where(target_id: @monitor.target_id).order(occurred_at: :desc, id: :desc).limit(RECENT_DEPLOYS).map(&:to_entry)
    end

    # The deploys after the monitor's last passing run, shown while it is not
    # passing: what changed since the check last agreed with the app.
    def deploys_since_last_pass
      last_pass = Run.history.where(monitor_id: @monitor.id, state: "passed").order(started_at: :desc, id: :desc).first
      DeploysBetween.events(@monitor.target_id, last_pass&.started_at, @now)
    end

    def definition = @monitor.definition || {}

    def settings(summary)
      version = @monitor.current_version
      {
        id: @monitor.id,
        action_target: ActionProvider.identity(@monitor),
        name: @monitor.name,
        state: summary.state,
        enabled: @monitor.enabled?(@now),
        disabled_reason: @monitor.enabled?(@now) ? nil : @monitor.disabled_reason,
        disabled_until: @monitor.enabled?(@now) ? nil : @monitor.disabled_until&.iso8601,
        target: { id: @monitor.target_id, name: @monitor.target.name, base_url: @monitor.target.base_url },
        interval_minutes: @monitor.interval_minutes,
        after_deploy: @monitor.after_deploy,
        alert_policy: @monitor.alert_policy,
        notification_channels: Array(@monitor.notification_channels),
        product_regression_handling: @monitor.product_regression_handling,
        version_number: version&.number,
        pass_rate: summary.pass_rate,
        decided_runs: summary.decided_runs,
        flake_count: summary.flake_count,
        last_run: RunSummary.last_run(summary.last_run)
      }
    end

    def steps(list)
      Array(list).each_with_index.map do |step, position|
        {
          id: step["id"],
          type: step["type"],
          position: position,
          enabled: StepState.enabled?(step, now: @now),
          disabled_reason: step["disabled_reason"],
          disabled_until: step["disabled_until"],
          config: step["config"],
          assertions: Array(step["assertions"]),
          extracts: Array(step["extracts"])
        }
      end
    end
  end
end
