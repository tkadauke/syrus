module Monitors
  # The monitors list: each monitor with its derived state, last run, 30-day
  # pass rate and duration sparkline.
  class MonitorList
    def initialize(scope:, now: Time.current)
      @scope = scope
      @now = now
    end

    def call
      monitors = @scope.includes(:target, :current_version).order(:name).to_a
      summaries = MonitorSummaries.new(monitors, now: @now).call
      monitors.map { |monitor| row(monitor, summaries.fetch(monitor.id)) }
    end

    private

    def row(monitor, summary)
      {
        id: monitor.id,
        name: monitor.name,
        state: summary.state,
        enabled: monitor.enabled?(@now),
        disabled_reason: monitor.enabled?(@now) ? nil : monitor.disabled_reason,
        disabled_until: monitor.disabled_until&.iso8601,
        target: { id: monitor.target_id, name: monitor.target.name },
        interval_minutes: monitor.interval_minutes,
        alert_policy: monitor.alert_policy,
        version_number: monitor.current_version&.number,
        last_run: RunSummary.last_run(summary.last_run),
        pass_rate: summary.pass_rate,
        decided_runs: summary.decided_runs,
        flake_count: summary.flake_count,
        durations_ms: summary.durations_ms
      }
    end
  end
end
