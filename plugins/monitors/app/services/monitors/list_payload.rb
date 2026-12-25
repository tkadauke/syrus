module Monitors
  # One row of the monitors list.
  module ListPayload
    module_function

    def row(monitor, status)
      last = status.last_run
      {
        id: monitor.id,
        name: monitor.name,
        target: { id: monitor.target_id, name: monitor.target.name },
        state: status.state,
        enabled: monitor.enabled?,
        disabled_reason: monitor.enabled? ? nil : monitor.disabled_reason,
        disabled_until: RunPayload.timestamp(monitor.disabled_until),
        interval_minutes: monitor.interval_minutes,
        alert_policy: monitor.alert_policy,
        version_number: monitor.current_version&.number,
        last_run: last && RunPayload.run_summary(last),
        pass_rate_30d: status.pass_rate&.round(4),
        runs_30d: status.runs_in_window,
        durations_ms: status.durations_ms,
        in_flight_run_id: status.in_flight_run&.id
      }
    end
  end
end
