# Builders for the Monitors run specs.
module MonitorRuns
  def create_monitor_with_version(name: "m-#{SecureRandom.hex(3)}", target: nil, definition: self.definition)
    target ||= create_target(name: "target-#{name}-#{SecureRandom.hex(3)}")
    monitor = Monitors::Monitor.create!(name: name, target: target)
    version = monitor.versions.create!(number: 1, definition: definition)
    monitor.update!(current_version: version)
    monitor
  end

  def create_run(monitor, state: "queued", **attributes)
    run = Monitors::Run.create!({
      monitor: monitor, monitor_version: monitor.current_version, trigger: "schedule",
      required_capabilities: {}, queued_at: Time.current
    }.merge(attributes.except(:finished_at)))
    run.update_columns(state: state, started_at: (Time.current unless state == "queued"), last_heartbeat_at: (Time.current unless state == "queued"), in_flight_monitor_id: (monitor.id if %w[queued running].include?(state))) unless state == "queued"
    run.reload
  end

  FAILING_FIELDS = {
    "assertion_failed" => { "assertion" => "status_ok", "expected" => 200, "actual" => 500, "observed_at" => "response" },
    "timeout" => { "deadline" => 5_000, "last_state" => "pending" },
    "script_error" => { "error_class" => "Error", "stack" => "at step" }
  }.freeze

  # Ends a run of `monitor` through its real events, so the run is handed to
  # confirmation the way a runner's finish does. `outcome` is "passed" or the
  # failing outcome of `step_id`.
  def finish_run(monitor, outcome, step_id: "health", trigger: "schedule", repeat_of: nil)
    run = create_run(monitor, trigger: trigger, repeat_of_run: repeat_of)
    run.begin_execution!
    run.step_results.create!(step_id: step_id, position: 0, duration_ms: 1, outcome: outcome, fields: FAILING_FIELDS.fetch(outcome, {}))
    outcome == "passed" ? run.record_pass! : run.record_failure!
    run.reload
  end

  # The repeat a ConfirmationRepeatJob queues for `root`, ended as `outcome`.
  def finish_repeat(root, outcome, step_id: "health")
    Monitors::ConfirmationRepeatJob.perform_now(root.id)
    repeat = Monitors::Run.where(repeat_of_run_id: root.id).order(:id).last
    repeat.begin_execution!
    repeat.step_results.create!(step_id: step_id, position: 0, duration_ms: 1, outcome: outcome, fields: FAILING_FIELDS.fetch(outcome, {}))
    outcome == "passed" ? repeat.record_pass! : repeat.record_failure!
    repeat.reload
  end

  # A failed run whose repeats failed too: a confirmed failure.
  def confirm_failure(monitor, outcome: "assertion_failed", step_id: "health")
    root = finish_run(monitor, outcome, step_id: step_id)
    2.times { finish_repeat(root, outcome, step_id: step_id) }
    root.reload
  end

  def set_plugin_setting(key, value)
    record = Syrus::Host::PluginRecords.ensure!("monitors")
    record.update!(config: record.config.to_h.merge("settings" => record.config.to_h.fetch("settings", {}).merge(key => value)))
  end

  def register_worker(hostname, capabilities: {})
    InstanceVersion.create!(hostname: hostname, role: "worker", version: "test", started_at: Time.current, last_heartbeat_at: Time.current, capabilities: capabilities)
  end

  def core_work_counts
    {
      jobs: Syrus::Host::JobRecord.count,
      workflows: Syrus::Host::Workflows.where(nil).count,
      steps: Syrus::Host::Steps.where(nil).count,
      runs: Syrus::Host::Runs.where(nil).count
    }
  end
end

RSpec.configure { |config| config.include MonitorRuns, :monitors }
