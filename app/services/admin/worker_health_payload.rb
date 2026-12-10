module Admin
  class WorkerHealthPayload
    DEFAULT_WINDOW = 24.hours
    CURRENT_SAMPLE_WINDOW = 15.minutes
    SAMPLE_LIMIT_PER_HOST = 12
    DEFAULT_MINUTE_BUCKET_WINDOW = 1.hour
    MAX_MINUTE_BUCKET_WINDOW = 24.hours
    TREND_WINDOWS = {
      "15m" => 15.minutes,
      "1h" => 1.hour,
      "6h" => 6.hours,
      "24h" => 24.hours
    }.freeze

    def initialize(hostname: nil, since: nil, until_time: nil, sample_limit_per_host: SAMPLE_LIMIT_PER_HOST, minute_bucket_window_minutes: DEFAULT_MINUTE_BUCKET_WINDOW / 1.minute, include_raw_metrics: true, include_history: true, include_current: true)
      @hostname = hostname.presence
      @until_time = parse_endpoint(until_time, :until) || Time.current
      @since = parse_endpoint(since, :since) || (@until_time - DEFAULT_WINDOW)
      raise ArgumentError, "since must be before until" unless @since < @until_time

      @sample_limit_per_host = sample_limit_per_host.to_i.clamp(0, 100)
      @minute_bucket_window = minute_bucket_window_minutes.to_i.minutes.clamp(0.seconds, MAX_MINUTE_BUCKET_WINDOW)
      @include_raw_metrics = include_raw_metrics != false
      @include_history = include_history != false
      @include_current = include_current != false
    end

    def as_json(*)
      payload = {
        generated_at: Time.current.iso8601,
        range: {
          since: since.iso8601,
          until: until_time.iso8601
        },
        current_sample_window_seconds: CURRENT_SAMPLE_WINDOW.to_i,
        minute_bucket: {
          granularity_seconds: 1.minute.to_i,
          window_minutes: (minute_bucket_window / 1.minute).to_i,
          max_window_minutes: (MAX_MINUTE_BUCKET_WINDOW / 1.minute).to_i
        },
        hosts: include_history? ? host_history : []
      }
      payload[:current] = current_workers if include_current?
      payload
    end

    private

    attr_reader :hostname, :since, :until_time, :sample_limit_per_host, :minute_bucket_window

    def parse_endpoint(value, name)
      parsed = TimeParameter.parse(value)
      raise ArgumentError, "#{name} must be a valid timestamp" if value.present? && parsed.nil?

      parsed
    end

    def current_workers
      @current_workers ||= InstanceVersion.fresh.where(role: "worker").then { |scope|
        hostname ? scope.where(hostname: hostname) : scope
      }.order(:hostname).map do |instance|
        latest = latest_sample_by_hostname[instance.hostname]
        payload = instance_payload(instance, latest)
        payload[:trend] = summarize(samples_for(sample_key(latest) || instance.hostname).select { |sample| sample.observed_at >= 1.hour.ago })
        payload
      end
    end

    def host_history
      current_by_key = current_workers.index_by { |worker| worker.fetch(:worker_storage_key).presence || worker.fetch(:hostname) }
      host_keys = (samples.map { |sample| sample_key(sample) } + current_by_key.keys).compact.uniq.sort
      host_keys.map do |host_key|
        host_samples = samples_for(host_key)
        current = current_by_key[host_key]
        display_hostname = current&.fetch(:hostname) || host_samples.first&.hostname || host_key
        {
          key: host_key,
          hostname: display_hostname,
          worker_storage_key: host_key,
          status: current ? "current" : "historical",
          current: current,
          windows: TREND_WINDOWS.transform_values { |duration| summarize(host_samples.select { |sample| sample.observed_at >= until_time - duration }) },
          minute_buckets: minute_buckets(host_samples),
          recent_samples: host_samples.first(sample_limit_per_host).map { |sample| sample_payload(sample) }
        }
      end
    end

    def instance_payload(instance, latest)
      health = health_for(sample: latest, instance: instance)
      {
        id: instance.id,
        hostname: instance.hostname,
        worker_storage_key: latest&.worker_storage_key.presence || instance.hostname,
        role: instance.role,
        version: instance.version,
        desired_version: instance.desired_version || {},
        macos_updater_status: instance.macos_updater_status || {},
        macos_updater_state: instance.macos_updater_state,
        macos_worker_drain: drain_payload(worker_storage_key: latest&.worker_storage_key.presence || instance.hostname, hostname: instance.hostname),
        started_at: instance.started_at&.iso8601,
        last_heartbeat_at: instance.last_heartbeat_at&.iso8601,
        seconds_since_heartbeat: instance.seconds_since_heartbeat,
        stale: instance.stale?,
        capabilities: instance.capabilities || {},
        capability_diagnostics: instance.capability_diagnostics || {},
        health: health,
        sample: latest ? sample_payload(latest) : nil
      }
    end

    def sample_payload(sample)
      payload = {
        id: sample.id,
        hostname: sample.hostname,
        worker_storage_key: sample.worker_storage_key,
        role: sample.role,
        version: sample.version,
        desired_version: sample.desired_version || {},
        macos_updater_status: sample.macos_updater_status || {},
        macos_updater_state: sample.macos_updater_status&.dig("state") || "unknown",
        macos_worker_drain: drain_payload(worker_storage_key: sample.worker_storage_key, hostname: sample.hostname),
        observed_at: sample.observed_at&.iso8601,
        cpu_used_percent: sample.cpu_used_percent,
        load_1m: sample.load_1m,
        load_5m: sample.load_5m,
        load_15m: sample.load_15m,
        memory_used_percent: sample.memory_used_percent,
        memory_available_bytes: sample.memory_available_bytes,
        memory_total_bytes: sample.memory_total_bytes,
        data_root_used_percent: sample.data_root_used_percent,
        data_root_available_bytes: sample.data_root_available_bytes,
        data_root_total_bytes: sample.data_root_total_bytes,
        cpu_pressure_some: sample.cpu_pressure_some,
        cpu_pressure_full: sample.cpu_pressure_full,
        io_pressure_some: sample.io_pressure_some,
        io_pressure_full: sample.io_pressure_full,
        capabilities: sample.capabilities || {},
        capability_diagnostics: sample.capability_diagnostics || {}
      }
      payload[:raw_metrics] = sample.raw_metrics || {} if include_raw_metrics?
      payload
    end

    def summarize(host_samples)
      host_samples = host_samples.compact
      return empty_summary if host_samples.empty?

      WorkerHealthSampleAnalysis.summarize(host_samples.reverse)
    end

    def minute_buckets(host_samples)
      return [] if minute_bucket_window.zero?

      bucket_end = floor_minute(until_time)
      requested_bucket_count = (minute_bucket_window / 1.minute).to_i
      bucket_start = [ floor_minute(since), bucket_end - (requested_bucket_count - 1).minutes ].max
      samples_by_minute = host_samples
        .select { |sample| sample.observed_at >= bucket_start && sample.observed_at <= until_time }
        .group_by { |sample| floor_minute(sample.observed_at) }

      buckets = []
      minute = bucket_start
      while minute <= bucket_end
        buckets << minute_bucket_payload(minute, samples_by_minute.fetch(minute, []))
        minute += 1.minute
      end
      buckets
    end

    def minute_bucket_payload(minute, host_samples)
      summarize(host_samples).merge(minute: minute.utc.iso8601)
    end

    def empty_summary
      {
        sample_count: 0,
        first_observed_at: nil,
        last_observed_at: nil,
        warning_count: 0,
        critical_count: 0
      }
    end

    # A failed environment smoke check (WorkerEnvironmentSmoke) is why a live
    # worker is not taking some work, so it belongs in the worker's health:
    # critical for a check every Run needs, a warning for one that only keeps
    # it off the work that needs it. Advisory checks (gh) gate silently.
    def environment_smoke_health(diagnostics)
      report = diagnostics.is_a?(Hash) ? diagnostics[WorkerEnvironmentSmoke::DIAGNOSTIC_KEY] : nil
      return nil unless report.is_a?(Hash)

      checks = report["checks"].to_h
      failures = WorkerEnvironmentSmoke.failed_checks(report).reject { |name| checks.dig(name, "advisory") }
      return nil if failures.empty?

      level = failures.any? { |name| checks.dig(name, "essential") } ? "critical" : "warning"
      reasons = failures.map { |name| "environment check #{name} failed: #{checks.dig(name, 'reason')}" }
      { level: level, reasons: reasons }
    end

    def health_for(sample:, instance: nil)
      reasons = []
      level = "ok"

      if instance&.stale?
        level = "critical"
        reasons << "worker heartbeat stale"
      end

      environment = environment_smoke_health(instance&.capability_diagnostics.presence || sample&.capability_diagnostics)
      if environment
        level = WorkerHealthSampleAnalysis.max_level(level, environment.fetch(:level))
        reasons.concat(environment.fetch(:reasons))
      end

      if sample.nil?
        return { level: level == "critical" ? "critical" : "unknown", reasons: reasons.presence || [ "no recent host health sample" ] }
      end

      if sample.observed_at < CURRENT_SAMPLE_WINDOW.ago
        level = WorkerHealthSampleAnalysis.max_level(level, "warning")
        reasons << "host health sample older than #{CURRENT_SAMPLE_WINDOW.to_i} seconds"
      end

      sample_health = WorkerHealthSampleAnalysis.health_for(sample)
      level = WorkerHealthSampleAnalysis.max_level(level, sample_health.fetch(:level))
      reasons.concat(sample_health.fetch(:reasons))

      { level: level, reasons: reasons }
    end

    def latest_sample_by_hostname
      @latest_sample_by_hostname ||= samples.group_by(&:hostname).transform_values(&:first)
    end

    def floor_minute(value)
      Time.zone.at((value.to_f / 60).floor * 60)
    end

    def samples_for(host_key)
      samples_by_key.fetch(host_key, [])
    end

    def samples_by_key
      @samples_by_key ||= samples.group_by { |sample| sample_key(sample) }
    end

    def samples
      @samples ||= WorkerHostHealthSample
        .worker_role
        .where(observed_at: since..until_time)
        .then { |scope| hostname ? scope.where(hostname: hostname) : scope }
        .then { |scope| include_raw_metrics? ? scope : scope.select(worker_health_scalar_columns) }
        .order(observed_at: :desc)
        .to_a
    end

    def drain_payload(worker_storage_key:, hostname:)
      drain = drains_by_identity[worker_storage_key.presence] || drains_by_identity[hostname.presence]
      drain&.directive_payload
    end

    def drains_by_identity
      @drains_by_identity ||= MacosWorkerDrain.active_by_identity
    end

    def sample_key(sample)
      sample&.worker_storage_key.presence || sample&.hostname
    end

    def include_raw_metrics?
      @include_raw_metrics
    end

    def include_history?
      @include_history
    end

    def include_current?
      @include_current
    end

    def worker_health_scalar_columns
      WorkerHostHealthSample.column_names - [ "raw_metrics" ]
    end
  end
end
