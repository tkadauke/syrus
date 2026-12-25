# Builders for the Monitors run specs.
module MonitorRuns
  def create_monitor_with_version(name: "m-#{SecureRandom.hex(3)}", target: nil, definition: self.definition)
    target ||= create_target(name: "target-#{name}-#{SecureRandom.hex(3)}")
    monitor = Monitors::Monitor.create!(name: name, target: target)
    version = monitor.versions.create!(number: 1, definition: definition, created_by_user_id: user.id)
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
