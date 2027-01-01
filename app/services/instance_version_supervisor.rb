require "socket"

# Registers the running process in instance_versions on boot,
# heartbeats every TICK_INTERVAL_SECONDS, finalizes on shutdown via
# at_exit. One supervisor per Rails process — mutex-guarded
# memoization makes ensure_running idempotent across multiple Puma
# worker forks or other concurrent first-callers.
#
# Same operational pattern as SpawnedProcessSupervisor: conditional
# update_all so heartbeats race safely with the recurring reaper,
# disabled in test env, daemon thread killed on process exit.
class InstanceVersionSupervisor
  TICK_INTERVAL_SECONDS = 60

  class << self
    def ensure_running
      return if disabled?

      @mutex ||= Mutex.new
      @mutex.synchronize do
        @instance ||= register_instance_safely
        return if @thread&.alive?
        @thread = spawn_heartbeat_thread
        @at_exit_registered ||= install_at_exit_hook
      end
    end

    # Test seam.
    def reset_for_tests!
      @mutex&.synchronize do
        @thread&.kill
        @thread = nil
        @instance = nil
        @at_exit_registered = false
      end
    end

    # Public for tests. Bumps last_heartbeat_at on the instance row,
    # creating it if it was reaped between registration and now.
    def heartbeat(instance = @instance, now: Time.current)
      unless instance
        @instance = register_instance_safely(now: now)
        return
      end

      data_root_snapshot = data_root_usage_snapshot
      refresh_environment_smoke
      capability_snapshot = WorkerCapabilities.current
      attrs = { last_heartbeat_at: now }.merge(plugin_set_attrs).merge(data_root_usage_attrs(data_root_snapshot)).merge(capability_attrs(capability_snapshot))
      rows = heartbeat_scope(instance, now: now).update_all(attrs)
      record_worker_host_health_sample(instance, observed_at: now, data_root_snapshot: data_root_snapshot, capability_snapshot: capability_snapshot) if rows == 1
      return if rows == 1

      return if instance_still_fresh?(instance, now: now)

      # Reaper finalized us between heartbeats — re-register a fresh
      # row so the table reflects current reality.
      @instance = register_instance_safely(now: now)
    end

    # Public for tests. Stamps finished_at; idempotent.
    def finalize(instance = @instance, outcome: "shutdown", now: Time.current)
      return unless instance

      InstanceVersion.where(id: instance.id, finished_at: nil)
                     .update_all(finished_at: now, outcome: outcome)
    end

    private

    def disabled?
      Rails.env.test? || !SyrusVersion.server_process?
    end

    # Worker pods measure their own SYRUS_DATA_ROOT usage each heartbeat so the
    # disk-health banner is per-pod under local-disk multi-worker. Web pods
    # don't mount the workspace volume, so they report nothing. `df` is cheap
    # (unlike `du`); failures are swallowed so a heartbeat never breaks.
    def data_root_usage_attrs(snapshot)
      return {} unless snapshot
      {
        data_root_used_percent: snapshot.used_percent,
        data_root_available_bytes: snapshot.available_bytes,
        data_root_total_bytes: snapshot.total_bytes,
        data_root_path: snapshot.path
      }
    end

    # The smoke report is computed once at boot; re-running it on the heartbeat
    # (at most every WorkerEnvironmentSmoke::REFRESH_INTERVAL_SECONDS) lets a
    # worker whose environment was repaired take work again without a
    # restart, and one that broke under it stop.
    def refresh_environment_smoke
      WorkerEnvironmentSmoke.refresh_if_stale! if WorkerEnvironmentSmoke.publishable?
    rescue StandardError => e
      Rails.logger.warn("[InstanceVersionSupervisor] environment smoke refresh failed: #{e.class}: #{e.message}")
    end

    def capability_attrs(snapshot)
      {
        capabilities: snapshot.fetch(:capabilities),
        capability_diagnostics: snapshot.fetch(:diagnostics)
      }
    end

    def plugin_set_attrs
      {
        plugin_set_revision: ENV["SYRUS_PLUGIN_SET_REVISION"].presence&.to_i,
        plugin_set_digest: ENV["SYRUS_PLUGIN_SET_DIGEST"].presence,
        plugin_set_details: plugin_set_details.merge("sync_error" => ENV["SYRUS_PLUGIN_SYNC_ERROR"].presence).compact
      }
    end

    def plugin_set_details
      health = Syrus::PluginRegistry.health
      plugins = Syrus::PluginRegistry.all_plugins.map do |manifest|
        status = health.status(manifest.name)
        {
          "name" => manifest.name,
          "version" => manifest.version.to_s,
          "state" => status.state.to_s,
          "reasons" => status.reasons
        }
      end
      { "plugins" => plugins }
    rescue StandardError => e
      Rails.logger.warn("[InstanceVersionSupervisor] plugin-set report failed: #{e.class}: #{e.message}")
      { "plugins" => [] }
    end

    def heartbeat_scope(instance, now:)
      InstanceVersion.where(id: instance.id, finished_at: nil)
                     .where("last_heartbeat_at IS NULL OR last_heartbeat_at < ?", now - TICK_INTERVAL_SECONDS.seconds)
    end

    def instance_still_fresh?(instance, now:)
      InstanceVersion.where(id: instance.id, finished_at: nil)
                     .where("last_heartbeat_at >= ?", now - InstanceVersion::HEARTBEAT_STALE_THRESHOLD)
                     .exists?
    end

    def data_root_usage_snapshot
      return nil unless SyrusVersion.role == "worker"

      DataRootDiskUsage.read(WorkflowWorkspace.data_root.to_s)
    rescue StandardError => e
      Rails.logger.warn("[InstanceVersionSupervisor] data-root measure failed: #{e.class}: #{e.message}")
      nil
    end

    def register_instance_safely(now: Time.current)
      register_instance!(now: now)
    rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked => e
      Rails.logger.warn("[InstanceVersionSupervisor] registration skipped: #{e.class}: #{e.message}")
      nil
    end

    # Insert or refresh the (hostname, role) row. If a stale row exists
    # for this pod (e.g. the previous Rails process crashed), we treat
    # the current process as the live owner — overwrite the row's
    # version + started_at + clear finished_at — and return it.
    def register_instance!(now: Time.current)
      hostname = SyrusVersion.hostname
      role = SyrusVersion.role
      version = SyrusVersion.current

      existing = InstanceVersion.find_by(hostname: hostname, role: role)
      if existing
        existing.update!(
          version: version,
          started_at: now,
          last_heartbeat_at: now,
          finished_at: nil,
          outcome: nil,
          **plugin_set_attrs,
          **capability_attrs(WorkerCapabilities.current)
        )
        return existing
      end

      InstanceVersion.create!(
        hostname: hostname,
        role: role,
        version: version,
        started_at: now,
        last_heartbeat_at: now,
        **plugin_set_attrs,
        **capability_attrs(WorkerCapabilities.current)
      )
    rescue ActiveRecord::RecordNotUnique
      # Another Puma worker fork beat us to the insert; pick up the
      # row they created and let them own the heartbeat.
      InstanceVersion.find_by(hostname: SyrusVersion.hostname, role: SyrusVersion.role)
    end

    def spawn_heartbeat_thread
      Thread.new do
        Thread.current.name = "instance-version-supervisor"
        Rails.logger.info("[InstanceVersionSupervisor] heartbeating as #{@instance&.role}/#{@instance&.hostname} version=#{@instance&.version}")
        loop do
          sleep TICK_INTERVAL_SECONDS
          run_tick_safely
        end
      end
    end

    def run_tick_safely
      ActiveRecord::Base.connection_pool.with_connection { heartbeat }
    rescue StandardError => e
      Rails.logger.warn("[InstanceVersionSupervisor] heartbeat raised: #{e.class}: #{e.message}")
    end

    def record_worker_host_health_sample(instance, observed_at:, data_root_snapshot:, capability_snapshot:)
      return unless instance.role == "worker"

      WorkerHostHealthSampler.record!(instance: instance, observed_at: observed_at, data_root_snapshot: data_root_snapshot, capability_snapshot: capability_snapshot)
    rescue StandardError => e
      Rails.logger.warn("[InstanceVersionSupervisor] worker host health sample failed: #{e.class}: #{e.message}")
    end

    # SIGTERM via at_exit lets us flag the row as gracefully finished.
    # SIGKILL bypasses this — the reaper handles those.
    def install_at_exit_hook
      at_exit do
        begin
          ActiveRecord::Base.connection_pool.with_connection { finalize }
        rescue StandardError => e
          Rails.logger.warn("[InstanceVersionSupervisor] at_exit finalize failed: #{e.class}: #{e.message}")
        end
      end
      true
    end
  end
end
