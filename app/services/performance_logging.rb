module PerformanceLogging
  FEATURE_SLUG = :performance_logging
  SLOW_REQUEST_EVENT = "syrus.performance.slow_request"
  SLOW_JOB_EVENT = "syrus.performance.slow_job"
  SLOW_SQL_EVENT = "syrus.performance.slow_sql"
  SLOW_PHASE_EVENT = "syrus.performance.slow_phase"
  BROWSER_TRACE_EVENT = "syrus.performance.browser_trace"
  MEMORY_HIGH_WATER_EVENT = "syrus.performance.memory_high_water"
  JOB_MEMORY_SUMMARY_EVENT = "syrus.performance.job_memory_summary"

  DEFAULT_SLOW_REQUEST_MS = 1_000.0
  DEFAULT_SLOW_JOB_MS = 5_000.0
  DEFAULT_SLOW_SQL_MS = 250.0
  DEFAULT_SLOW_PHASE_MS = 250.0
  DEFAULT_REQUEST_SQL_COUNT_THRESHOLD = 50
  DEFAULT_REQUEST_SQL_DURATION_MS = 500.0
  TOP_SQL_FINGERPRINT_LIMIT = Integer(ENV["SYRUS_PERFORMANCE_TOP_SQL_FINGERPRINT_LIMIT"], exception: false) || 8
  MAX_SQL_FINGERPRINTS_PER_REQUEST = Integer(ENV["SYRUS_PERFORMANCE_MAX_SQL_FINGERPRINTS_PER_REQUEST"], exception: false) || 25
  # Multiple of a caller's byte limit that `safe_string` will scan before
  # collapsing whitespace. Whitespace collapsing can only shrink a string,
  # so the headroom keeps the post-collapse result full for realistic
  # inputs while still bounding the regexp against pathological ones.
  SAFE_STRING_SCAN_HEADROOM = 4

  module Store
    CACHE_KEY = "observability:performance_log_events"
    MAX_EVENTS = Integer(ENV["SYRUS_PERFORMANCE_MAX_EVENTS"], exception: false) || 2_000
    EXPIRES_IN = 24.hours
    FLUSH_INTERVAL = (Integer(ENV["SYRUS_PERFORMANCE_FLUSH_INTERVAL_SECONDS"], exception: false) || 60).seconds

    @mutex = Mutex.new
    @events = []
    @last_flush_at = Time.current

    module_function

    def append(event)
      Observability::EventSink.append(kind: :performance, event: event)
    rescue StandardError
      nil
    end

    def recent(limit: MAX_EVENTS)
      PerformanceLogging.suppress { Observability::EventSink.recent(kind: :performance, limit: clamp_limit(limit)) }
    rescue StandardError
      []
    end

    def flush!
      PerformanceLogging.suppress { Observability::EventSink.flush!(kinds: [ :performance ]) }
    rescue StandardError
      nil
    end

    def clear!
      PerformanceLogging.suppress do
        Observability::EventSink.clear!(kind: :performance)
        PerformanceLogEvent.delete_all
      end
    rescue StandardError
      nil
    end

    def clamp_limit(limit)
      [[limit.to_i, 1].max, MAX_EVENTS].min
    end
  end

  module_function

  def with_request_context(context)
    Current.performance_request_context = safe_context(context)
    Current.performance_sql_count = 0
    Current.performance_sql_duration_ms = 0.0
    Current.performance_slow_sql_count = 0
    Current.performance_sql_fingerprints = {}
    Current.performance_phase_stack = []
    yield
  end

  def with_job_context(context)
    previous = capture_current_context
    Current.performance_request_context = safe_context(context)
    Current.performance_sql_count = 0
    Current.performance_sql_duration_ms = 0.0
    Current.performance_slow_sql_count = 0
    Current.performance_sql_fingerprints = {}
    Current.performance_phase_stack = []
    yield
  ensure
    restore_current_context(previous)
  end

  def around_job(job)
    return yield unless enabled?

    error = nil
    started_at = monotonic_ms
    context = job_context(job)
    memory_token = MemoryHighWaterSampler.register(context)
    with_job_context(context) do
      begin
        yield
      rescue StandardError => e
        error = e
        raise
      ensure
        record_job(job, monotonic_ms - started_at, error: error)
        MemoryHighWaterSampler.unregister(memory_token)
      end
    end
  end

  def merge_request_context(context)
    Current.performance_request_context = request_context.merge(safe_context(context))
  end

  def enabled?
    return false if suppressed?
    return Current.performance_logging_enabled unless Current.performance_logging_enabled.nil?

    Current.performance_logging_enabled = if Rails.env.production?
      feature_enabled?
    else
      env_enabled? || feature_enabled?
    end
  end

  def record_sql(payload, duration_ms)
    # Every statement passes through here. Asking whether logging is on before
    # classifying the statement -- two regexes over its whole text -- leaves
    # it unread whenever logging is off, as it is in every spec and on any
    # instance without the feature. A suppressed write (one that carries
    # sensitive values) is never sampled, however logging was turned on.
    return if suppressed?
    return unless enabled?
    return if ignored_sql?(payload)

    Current.performance_sql_count = Current.performance_sql_count.to_i + 1
    Current.performance_sql_duration_ms = Current.performance_sql_duration_ms.to_f + duration_ms.to_f
    record_sql_fingerprint(payload, duration_ms)
    record_phase_sql(payload, duration_ms)
    return if duration_ms.to_f < slow_sql_threshold_ms

    Current.performance_slow_sql_count = Current.performance_slow_sql_count.to_i + 1
    phase_stack = Current.performance_phase_stack
    current_phase = phase_stack&.last
    phase_stack&.each { |phase_entry| phase_entry["total_slow_sql_count"] += 1 }
    current_phase&.then { |phase_entry| phase_entry["self_slow_sql_count"] += 1 }
    emit(
      base_event(SLOW_SQL_EVENT).merge(
        request_context,
        "duration_ms" => rounded_duration(duration_ms),
        "phase" => current_phase&.fetch("phase", nil),
        "name" => safe_string(payload[:name], 200),
        "sql" => current_phase&.fetch("capture_sql_samples", true) == false ? nil : safe_string(payload[:sql], 600),
        "fingerprint" => fingerprint_sql(payload[:sql])
      ).compact
    )
  end

  # Public plugin-facing view of recent slow SQL observations. Keep the
  # filtering here so plugins do not depend on the event store implementation.
  def recent_slow_sql(limit: 50)
    requested = limit.to_i.clamp(1, Store::MAX_EVENTS)
    Store.recent(limit: Store::MAX_EVENTS)
      .select { |event| event["event"] == SLOW_SQL_EVENT }
      .first(requested)
  end

  def record_request(payload, duration_ms)
    return if suppressed?
    return if ignored_request?(payload)
    return unless enabled?
    trigger_reasons = request_trigger_reasons(duration_ms)
    return if trigger_reasons.empty?

    emit(
      base_event(SLOW_REQUEST_EVENT).merge(
        request_context_from_payload(payload),
        "duration_ms" => rounded_duration(duration_ms),
        "trigger_reasons" => trigger_reasons,
        "method" => safe_string(payload[:method], 20),
        "path" => safe_string(payload[:path], 500),
        "controller" => safe_string(payload[:controller], 200),
        "action" => safe_string(payload[:action], 100),
        "format" => safe_string(payload[:format], 50),
        "status" => payload[:status],
        "view_runtime_ms" => rounded_duration(payload[:view_runtime]),
        "db_runtime_ms" => rounded_duration(payload[:db_runtime]),
        "sql_count" => Current.performance_sql_count.to_i,
        "sql_duration_ms" => rounded_duration(Current.performance_sql_duration_ms),
        "slow_sql_count" => Current.performance_slow_sql_count.to_i,
        "top_sql_fingerprints" => top_sql_fingerprints
      ).compact
    )
  end

  def record_job(job, duration_ms, error: nil)
    return if suppressed?
    return unless enabled?
    trigger_reasons = job_trigger_reasons(duration_ms)
    return if trigger_reasons.empty?

    emit(
      base_event(SLOW_JOB_EVENT).merge(
        request_context,
        "duration_ms" => rounded_duration(duration_ms),
        "trigger_reasons" => trigger_reasons,
        "job_class" => safe_string(job.class.name, 200),
        "active_job_id" => safe_string(job.job_id, 100),
        "provider_job_id" => safe_string(job.provider_job_id, 100),
        "queue_name" => safe_string(job.queue_name, 100),
        "priority" => job_priority(job),
        "executions" => job.executions,
        "arguments_count" => job.arguments.size,
        "exception_class" => error ? safe_string(error.class.name, 200) : nil,
        "exception_message" => error ? safe_string(error.message, 300) : nil,
        "sql_count" => Current.performance_sql_count.to_i,
        "sql_duration_ms" => rounded_duration(Current.performance_sql_duration_ms),
        "slow_sql_count" => Current.performance_slow_sql_count.to_i,
        "top_sql_fingerprints" => top_sql_fingerprints
      ).compact
    )
  end

  # `metadata` intentionally stays a single trailing-hash positional
  # parameter (no explicit keyword params) so existing `phase("name", foo:
  # 1, bar: 2) { ... }` call sites keep bundling their bare `key: value`
  # pairs into it exactly as before -- adding a real keyword parameter here
  # would make Ruby try to match every trailing key against it instead.
  #
  # A `capture_host_pressure: true` entry in that same hash attaches a
  # snapshot of host IO pressure (PSI) and data-root filesystem/device
  # context to the emitted event's metadata -- but only when the phase
  # actually crosses the slow-phase threshold, so normal-speed phases never
  # pay for a `/proc` read. Use it on filesystem-dependent stages
  # (workspace/config/transcript work, process spawn) where local storage
  # stalls are a plausible root cause and you want to distinguish them from
  # provider or database latency.
  def phase(name, metadata = {})
    return yield unless enabled?

    caller_metadata = metadata
    metadata = metadata.dup
    capture_host_pressure = metadata.delete(:capture_host_pressure) || metadata.delete("capture_host_pressure")
    capture_sql_samples = if metadata.key?(:capture_sql_samples)
      metadata.delete(:capture_sql_samples)
    elsif metadata.key?("capture_sql_samples")
      metadata.delete("capture_sql_samples")
    else
      Current.performance_phase_stack&.last&.fetch("capture_sql_samples", true) != false
    end

    phase_entry = {
      "phase" => safe_string(name, 200),
      "capture_sql_samples" => capture_sql_samples,
      "self_sql_count" => 0,
      "self_sql_duration_ms" => 0.0,
      "self_slow_sql_count" => 0,
      "self_sql_fingerprints" => {},
      "total_sql_count" => 0,
      "total_sql_duration_ms" => 0.0,
      "total_slow_sql_count" => 0,
      "total_sql_fingerprints" => {}
    }
    phase_stack = Current.performance_phase_stack ||= []
    phase_stack.push(phase_entry)
    started_at = monotonic_ms
    yield
  ensure
    duration_ms = monotonic_ms - started_at if started_at
    phase_stack&.delete(phase_entry) if phase_entry
    if duration_ms && duration_ms >= slow_phase_threshold_ms
      metadata.merge!(caller_metadata.reject { |key, _| key.to_s.in?(%w[capture_host_pressure capture_sql_samples]) })
      metadata = metadata.merge(host_pressure_metadata) if capture_host_pressure
      emit(
        base_event(SLOW_PHASE_EVENT).merge(
          request_context,
          "duration_ms" => rounded_duration(duration_ms),
          "phase" => phase_entry&.fetch("phase", nil) || safe_string(name, 200),
          "metadata" => safe_metadata(metadata),
          "sql_count" => phase_entry&.fetch("total_sql_count", 0).to_i,
          "sql_duration_ms" => rounded_duration(phase_entry&.fetch("total_sql_duration_ms", 0.0)),
          "slow_sql_count" => phase_entry&.fetch("total_slow_sql_count", 0).to_i,
          "top_sql_fingerprints" => top_sql_fingerprints(phase_entry&.fetch("self_sql_fingerprints", {})),
          "self_sql_count" => phase_entry&.fetch("self_sql_count", 0).to_i,
          "self_sql_duration_ms" => rounded_duration(phase_entry&.fetch("self_sql_duration_ms", 0.0)),
          "self_slow_sql_count" => phase_entry&.fetch("self_slow_sql_count", 0).to_i,
          "self_top_sql_fingerprints" => top_sql_fingerprints(phase_entry&.fetch("self_sql_fingerprints", {}))
        )
      )
    end
  end

  # For a duration already measured outside a `phase` block -- e.g. a
  # provider plugin's own stage timer, or a segment that spans a yielded
  # callback `phase` can't isolate. Shares `phase`'s threshold gating,
  # metadata sanitization, and optional host IO pressure capture, but skips
  # the SQL/phase-stack bookkeeping since there's no block to instrument.
  def report_duration(name, duration_ms, metadata: {}, capture_host_pressure: false)
    return unless enabled?
    return if duration_ms.nil? || duration_ms < slow_phase_threshold_ms

    metadata = metadata.merge(host_pressure_metadata) if capture_host_pressure
    emit(
      base_event(SLOW_PHASE_EVENT).merge(
        request_context,
        "duration_ms" => rounded_duration(duration_ms),
        "phase" => safe_string(name, 200),
        "metadata" => safe_metadata(metadata)
      )
    )
  end

  def plugin_call(extension_point:, provider:, operation:)
    phase(
      "plugin.#{extension_point}.#{operation}",
      extension_point: extension_point,
      provider: plugin_provider_name(provider),
      operation: operation
    ) { yield }
  end

  def record_browser_trace(payload)
    return unless enabled?

    attrs = payload.to_h
    duration_ms = rounded_duration(attrs[:duration_ms] || attrs["duration_ms"])
    name = safe_string(attrs[:name] || attrs["name"], 200)
    metadata = attrs[:metadata] || attrs["metadata"] || {}
    metadata = safe_input_metadata(metadata) if name.in?([ "browser.input_latency", "browser.input_telemetry_health" ])
    event = base_event(BROWSER_TRACE_EVENT).merge(
      request_context,
      "duration_ms" => duration_ms,
      "trace_id" => safe_string(attrs[:trace_id] || attrs["trace_id"], 100),
      "parent_id" => safe_string(attrs[:parent_id] || attrs["parent_id"], 100).presence,
      "interaction_id" => safe_string(attrs[:interaction_id] || attrs["interaction_id"], 100).presence,
      "name" => name,
      "path" => safe_string(attrs[:path] || attrs["path"], 500),
      "visibility_state" => safe_string(attrs[:visibility_state] || attrs["visibility_state"], 50),
      "api_requests" => safe_api_requests(attrs[:api_requests] || attrs["api_requests"]),
      "spans" => safe_browser_spans(attrs[:spans] || attrs["spans"]),
      "metadata" => safe_metadata(metadata)
    ).compact
    emit(event, flush: false)
  end

  def slow_request_threshold_ms
    threshold_from_env("SYRUS_PERFORMANCE_SLOW_REQUEST_MS", DEFAULT_SLOW_REQUEST_MS)
  end

  def slow_job_threshold_ms
    threshold_from_env("SYRUS_PERFORMANCE_SLOW_JOB_MS", DEFAULT_SLOW_JOB_MS)
  end

  def slow_sql_threshold_ms
    threshold_from_env("SYRUS_PERFORMANCE_SLOW_SQL_MS", DEFAULT_SLOW_SQL_MS)
  end

  def slow_phase_threshold_ms
    threshold_from_env("SYRUS_PERFORMANCE_SLOW_PHASE_MS", DEFAULT_SLOW_PHASE_MS)
  end

  def request_sql_count_threshold
    threshold_from_env("SYRUS_PERFORMANCE_REQUEST_SQL_COUNT_THRESHOLD", DEFAULT_REQUEST_SQL_COUNT_THRESHOLD).to_i
  end

  def request_sql_duration_threshold_ms
    threshold_from_env("SYRUS_PERFORMANCE_REQUEST_SQL_DURATION_MS", DEFAULT_REQUEST_SQL_DURATION_MS)
  end

  def thresholds
    {
      slow_request_ms: slow_request_threshold_ms,
      slow_job_ms: slow_job_threshold_ms,
      slow_sql_ms: slow_sql_threshold_ms,
      slow_phase_ms: slow_phase_threshold_ms,
      request_sql_count_threshold: request_sql_count_threshold,
      request_sql_duration_ms: request_sql_duration_threshold_ms,
      top_sql_fingerprint_limit: TOP_SQL_FINGERPRINT_LIMIT,
      max_sql_fingerprints_per_request: MAX_SQL_FINGERPRINTS_PER_REQUEST
    }
  end

  def suppress
    previous = Thread.current[:syrus_performance_logging_suppressed]
    Thread.current[:syrus_performance_logging_suppressed] = true
    yield
  ensure
    Thread.current[:syrus_performance_logging_suppressed] = previous
  end

  def suppressed?
    Thread.current[:syrus_performance_logging_suppressed]
  end

  def feature_enabled?
    suppress { Feature.enabled?(FEATURE_SLUG) }
  rescue StandardError
    false
  end

  def env_enabled?
    ActiveModel::Type::Boolean.new.cast(ENV["SYRUS_PERFORMANCE_LOGGING"])
  end

  def ignored_sql?(payload)
    return true if payload[:cached] || payload[:name] == "SCHEMA"

    sql = payload[:sql].to_s
    name = payload[:name].to_s
    return true if observability_sql?(sql, name)

    sql.match?(/\A\s*(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE SAVEPOINT)\b/i)
  end

  def observability_sql?(sql, name)
    name.start_with?("PerformanceLogEvent ", "OperationalLogEvent ", "WorkflowActivityEvent ", "WorkEngineReconcilerActivityEvent ") ||
      sql.match?(/\b(?:performance_log_events|operational_log_events|operational_log_fts|workflow_activity_events|work_engine_reconciler_activity_events)\b/i)
  end

  def ignored_request?(payload)
    controller = payload[:controller].to_s
    return true if controller.in?([
      "Api::V1::Admin::PerformanceController",
      "Api::V1::App::Admin::PerformanceController"
    ])

    path = payload[:path].to_s
    path.start_with?("/admin/performance", "/api/v1/admin/performance", "/api/v1/app/admin/performance", "/api/v1/app/performance_events")
  end

  def emit(event, flush: true)
    return if suppressed?

    Rails.logger.info(event.to_json)
    Store.append(event)
  rescue StandardError
    nil
  end

  def base_event(name)
    {
      "event" => name,
      "occurred_at" => Time.current.iso8601(6),
      "app_revision" => SyrusVersion.current,
      "pid" => Process.pid
    }
  end

  def plugin_provider_name(provider)
    if provider.respond_to?(:name)
      provider.name
    else
      provider.class.name
    end.presence || provider.to_s
  rescue StandardError
    provider.to_s
  end

  def request_context
    (Current.performance_request_context || {}).to_h
  end

  def request_context_from_payload(payload)
    request = payload[:request]
    request_context.merge(
      "request_id" => safe_string(request&.request_id || payload[:request_id] || request_context["request_id"], 100),
      "method" => safe_string(payload[:method] || request_context["method"], 20),
      "path" => safe_string(payload[:path] || request_context["path"], 500),
      "controller" => safe_string(payload[:controller] || request_context["controller"], 200),
      "action" => safe_string(payload[:action] || request_context["action"], 100)
    ).compact_blank
  end

  def request_trigger_reasons(duration_ms)
    reasons = []
    reasons << "duration" if duration_ms.to_f >= slow_request_threshold_ms
    reasons << "sql_count" if request_sql_count_threshold.positive? && Current.performance_sql_count.to_i >= request_sql_count_threshold
    reasons << "sql_duration" if request_sql_duration_threshold_ms.positive? && Current.performance_sql_duration_ms.to_f >= request_sql_duration_threshold_ms
    reasons
  end

  def job_trigger_reasons(duration_ms)
    reasons = []
    reasons << "duration" if duration_ms.to_f >= slow_job_threshold_ms
    reasons << "sql_count" if request_sql_count_threshold.positive? && Current.performance_sql_count.to_i >= request_sql_count_threshold
    reasons << "sql_duration" if request_sql_duration_threshold_ms.positive? && Current.performance_sql_duration_ms.to_f >= request_sql_duration_threshold_ms
    reasons
  end

  def safe_context(context)
    context.to_h.filter_map do |key, value|
      next if value.nil?

      sanitized = case key.to_sym
      when :admin
        ActiveModel::Type::Boolean.new.cast(value)
      when :user_id
        Integer(value, exception: false)
      when :request_id, :active_job_id, :provider_job_id
        safe_string(value, 100)
      when :job_class
        safe_string(value, 200)
      when :queue_name
        safe_string(value, 100)
      when :job_id, :workflow_id, :run_id, :repository_id, :priority, :executions, :arguments_count
        Integer(value, exception: false)
      when :method
        safe_string(value, 20)
      when :path
        safe_string(value, 500)
      when :controller
        safe_string(value, 200)
      when :action
        safe_string(value, 100)
      else
        safe_string(value, 500)
      end
      [ key.to_s, sanitized ] unless sanitized.nil?
    end.to_h
  end

  def record_sql_fingerprint(payload, duration_ms)
    fingerprints = Current.performance_sql_fingerprints ||= {}
    capture_sample = Current.performance_phase_stack&.last&.fetch("capture_sql_samples", true) != false
    add_sql_fingerprint(fingerprints, payload, duration_ms, capture_sample: capture_sample)
  end

  def record_phase_sql(payload, duration_ms)
    phase_stack = Current.performance_phase_stack
    return if phase_stack.blank?

    phase_stack.each do |phase_entry|
      phase_entry["total_sql_count"] += 1
      phase_entry["total_sql_duration_ms"] += duration_ms.to_f
    end

    current_phase = phase_stack.last
    current_phase["self_sql_count"] += 1
    current_phase["self_sql_duration_ms"] += duration_ms.to_f
    add_sql_fingerprint(
      current_phase["self_sql_fingerprints"], payload, duration_ms,
      capture_sample: current_phase.fetch("capture_sql_samples", true) != false
    )
  end

  def add_sql_fingerprint(fingerprints, payload, duration_ms, capture_sample: true)
    fingerprint = fingerprint_sql(payload[:sql])
    return if fingerprint.blank?
    return if fingerprints.size >= MAX_SQL_FINGERPRINTS_PER_REQUEST && !fingerprints.key?(fingerprint)

    entry = fingerprints[fingerprint] ||= {
      "fingerprint" => fingerprint,
      "sample_sql" => capture_sample ? safe_string(payload[:sql], 600) : nil,
      "name" => safe_string(payload[:name], 200),
      "query_family" => safe_string(payload[:name], 200),
      "count" => 0,
      "total_duration_ms" => 0.0,
      "max_duration_ms" => 0.0
    }
    # A fingerprint first observed outside a protected phase must not retain a
    # literal-bearing sample after the same query is seen inside one.
    entry["sample_sql"] = nil unless capture_sample
    duration = duration_ms.to_f
    entry["count"] += 1
    entry["total_duration_ms"] += duration
    entry["max_duration_ms"] = [ entry["max_duration_ms"], duration ].max
  end

  def top_sql_fingerprints(fingerprints = Current.performance_sql_fingerprints)
    (fingerprints || {}).to_h.values
      .sort_by { |entry| [ -entry["total_duration_ms"].to_f, -entry["count"].to_i, entry["fingerprint"].to_s ] }
      .first(TOP_SQL_FINGERPRINT_LIMIT)
      .map do |entry|
        entry.merge(
          "duplicate_count" => [ entry["count"].to_i - 1, 0 ].max,
          "total_duration_ms" => rounded_duration(entry["total_duration_ms"]),
          "max_duration_ms" => rounded_duration(entry["max_duration_ms"])
        ).compact
      end
  end

  def fingerprint_sql(sql)
    safe_string(sql, 4_000)
      .gsub(/\b0x[0-9a-f]+\b/i, "?")
      .gsub(/'(?:''|[^'])*'/, "?")
      .gsub(/"(?:\"\"|[^"])*"/, "?")
      .gsub(/\b\d+\b/, "?")
      .gsub(/\s+/, " ")
      .strip
      .safe_byteslice(0, 1_000)
  rescue Regexp::TimeoutError
    # Instrumentation must never fail the code it measures. On a CPU-starved
    # worker these patterns can exceed Ruby's global Regexp timeout, and the
    # error escaped the SQL subscriber into the Run being measured. Fall back
    # to a regexp-free prefix: coarser grouping, but never an exception.
    coarse_sql_fingerprint(sql)
  end

  def coarse_sql_fingerprint(sql)
    sql.to_s.safe_byteslice(0, 2_000).tr("\t\r\n", "   ").squeeze(" ").strip.safe_byteslice(0, 200)
  end

  # Bound the input before any regexp touches it. Ruby applies a global
  # Regexp timeout, and collapsing whitespace across a multi-megabyte
  # string (a large `IN (...)` list, a bulk INSERT) blows through it —
  # raising Regexp::TimeoutError out of instrumentation and killing the
  # job being measured. Slice with headroom first so ordinary inputs
  # collapse exactly as before, then trim to the caller's limit.
  def safe_string(value, limit)
    raw = value.to_s
    scan_limit = limit * SAFE_STRING_SCAN_HEADROOM
    raw = raw.safe_byteslice(0, scan_limit) if raw.bytesize > scan_limit
    raw.gsub(/[[:space:]]+/, " ").strip.safe_byteslice(0, limit)
  rescue Regexp::TimeoutError
    raw.tr("\t\r\n", "   ").squeeze(" ").strip.safe_byteslice(0, limit)
  end

  def safe_metadata(metadata)
    metadata.to_h.to_h do |key, value|
      safe_key = safe_string(key, 100)
      [ safe_key, safe_key == "startup_timings" ? safe_startup_timings(value) : safe_string(value, 500) ]
    end
  end

  INPUT_METADATA_KEYS = %w[
    screen interaction_kind input_delay_ms processing_duration_ms
    presentation_delay_ms event_timing_support input_session_id app_revision
    source status eligible_sessions api_support observer_initialized sampled
    sampled_interactions dropped_interactions
  ].freeze

  def safe_input_metadata(metadata)
    metadata.to_h.slice(*INPUT_METADATA_KEYS, *INPUT_METADATA_KEYS.map(&:to_sym))
  end

  def safe_startup_timings(value)
    timings = value.to_h
    {
      "navigation" => safe_startup_timing_entry(timings[:navigation] || timings["navigation"], include_path: false),
      "resources" => Array(timings[:resources] || timings["resources"]).first(40).map do |entry|
        safe_startup_timing_entry(entry, include_path: true)
      end
    }
  end

  def safe_startup_timing_entry(value, include_path:)
    entry = value.to_h
    result = {
      "request_start_ms" => rounded_duration(entry[:request_start_ms] || entry["request_start_ms"]),
      "response_start_ms" => rounded_duration(entry[:response_start_ms] || entry["response_start_ms"]),
      "response_end_ms" => rounded_duration(entry[:response_end_ms] || entry["response_end_ms"]),
      "transfer_size" => Integer(entry[:transfer_size] || entry["transfer_size"], exception: false),
      "encoded_body_size" => Integer(entry[:encoded_body_size] || entry["encoded_body_size"], exception: false),
      "decoded_body_size" => Integer(entry[:decoded_body_size] || entry["decoded_body_size"], exception: false),
      "cache_status" => safe_string(entry[:cache_status] || entry["cache_status"], 20).presence,
      "protocol" => safe_string(entry[:protocol] || entry["protocol"], 30).presence,
      "delivery_type" => safe_string(entry[:delivery_type] || entry["delivery_type"], 30).presence
    }.compact
    result["path"] = safe_string(entry[:path] || entry["path"], 300) if include_path
    result
  end

  def safe_api_requests(requests)
    Array(requests).first(10).filter_map do |entry|
      values = entry.to_h
      {
        "name" => safe_string(values[:name] || values["name"], 100),
        "path" => safe_string(values[:path] || values["path"], 500),
        "request_id" => safe_string(values[:request_id] || values["request_id"], 100),
        "duration_ms" => rounded_duration(values[:duration_ms] || values["duration_ms"]),
        "status" => Integer(values[:status] || values["status"], exception: false)
      }.compact_blank
    end
  end

  def safe_browser_spans(spans)
    Array(spans).first(20).filter_map do |entry|
      values = entry.to_h
      duration_ms = rounded_duration(values[:duration_ms] || values["duration_ms"])
      next if duration_ms.nil?

      {
        "name" => safe_string(values[:name] || values["name"], 100),
        "duration_ms" => duration_ms,
        "started_at_ms" => rounded_duration(values[:started_at_ms] || values["started_at_ms"]),
        "metadata" => safe_metadata(values[:metadata] || values["metadata"] || {})
      }.compact_blank
    end
  end

  def rounded_duration(value)
    return nil if value.nil?

    value.to_f.round(1)
  end

  # Bucketed host-level fields only -- IO pressure averages and a filesystem
  # name/mount point, never a chat-specific or otherwise high-cardinality
  # path -- so this is safe to merge straight into `safe_metadata`.
  def host_pressure_metadata
    WorkerHostHealthSampler.io_pressure_snapshot
  rescue StandardError
    {}
  end

  def capture_current_context
    {
      performance_request_context: Current.performance_request_context,
      performance_sql_count: Current.performance_sql_count,
      performance_sql_duration_ms: Current.performance_sql_duration_ms,
      performance_slow_sql_count: Current.performance_slow_sql_count,
      performance_sql_fingerprints: Current.performance_sql_fingerprints,
      performance_phase_stack: Current.performance_phase_stack
    }
  end

  def restore_current_context(previous)
    previous.to_h.each do |attribute, value|
      Current.public_send("#{attribute}=", value)
    end
  end

  def job_context(job)
    {
      job_class: job.class.name,
      active_job_id: job.job_id,
      provider_job_id: job.provider_job_id,
      queue_name: job.queue_name,
      priority: job_priority(job),
      executions: job.executions,
      arguments_count: job.arguments.size
    }.merge(job_entity_context(job))
  end

  def job_priority(job)
    job.priority if job.respond_to?(:priority)
  end

  def job_entity_context(job)
    return {} unless job.is_a?(RunJob)

    run_id = Integer(job.arguments.first, exception: false)
    return {} unless run_id

    run = Run.includes(step: :workflow).find_by(id: run_id)
    workflow = run&.step&.workflow
    job_record = run&.job

    {
      run_id: run&.id,
      workflow_id: workflow&.id,
      job_id: job_record&.id,
      repository_id: job_record&.repository_id
    }.compact
  rescue StandardError
    {}
  end

  def threshold_from_env(name, fallback)
    Float(ENV.fetch(name, fallback))
  rescue ArgumentError, TypeError
    fallback
  end

  def monotonic_ms
    Process.clock_gettime(Process::CLOCK_MONOTONIC) * 1_000.0
  end
end
