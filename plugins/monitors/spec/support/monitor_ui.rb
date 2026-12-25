# Builders for the Monitors UI specs: an enabled plugin and finished runs.
module MonitorUi
  def enable_monitors_plugin
    PluginRecord.find_or_create_by!(name: "credential_store").update!(enabled: true, disableable: true)
    PluginRecord.find_or_create_by!(name: "monitors").update!(enabled: true, disableable: true)
  end

  # A run that ended in `state`, `ago` before now, lasting `duration` seconds.
  def finished_run(monitor, state, ago: 1.hour, duration: 2, trigger: "schedule", repeat_of: nil)
    started = Time.current - ago
    run = Monitors::Run.create!(
      monitor: monitor, monitor_version: monitor.current_version, trigger: trigger,
      required_capabilities: {}, queued_at: started, repeat_of_run: repeat_of
    )
    run.update_columns(state: state, started_at: started, finished_at: started + duration, in_flight_monitor_id: nil)
    run.reload
  end

  def record_result(run, step_id, outcome = "passed", fields: {}, position: 0, phase: "steps", duration_ms: 12)
    run.step_results.create!(
      step_id: step_id, phase: phase, position: position, outcome: outcome, fields: fields,
      duration_ms: duration_ms, started_at: run.started_at
    )
  end
end

RSpec.configure { |config| config.include MonitorUi, :monitors }
