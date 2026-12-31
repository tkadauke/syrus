module OperationalLogging
  FEATURE_SLUG = :operational_log_indexing
  MAX_MESSAGE_BYTES = 4_000
  MAX_CONTEXT_BYTES = 8_000
  ACTIVE_JOB_SUCCESS_MIN_DURATION_MS =
    Integer(ENV["SYRUS_OPERATIONAL_LOG_ACTIVE_JOB_SUCCESS_MIN_DURATION_MS"], exception: false) || 1_000
  PRUNE_INTERVAL = 10.minutes
  MAX_BACKTRACE_FRAMES = 15
  EXPECTED_JOB_EXCEPTION_CLASSES = [
    "Steps::Base::StepFailed"
  ].freeze
  # Tests keep this TTL too and reset the cache before each example
  # (spec/support/process_caches.rb).
  INSTANCE_CONFIGURATION_CACHE_TTL = 5.seconds
  INSTANCE_CONFIGURATION_CACHE_MUTEX = Mutex.new
  NOTIFICATION_SUBSCRIPTION_MUTEX = Mutex.new
  SECRET_FILTERS = [
    /(authorization:\s*bearer\s+)[^\s,;]+/i,
    /((?:access|refresh|id)_token["']?\s*[:=]\s*["']?)[^"',\s}]+/i,
    /((?:SYRUS_(?:CLI|MCP_PROXY)_INVOCATION_CONTEXT|invocation_context)["']?\s*[:=]\s*["']?)[^"',\s}]+/i,
    /((?:credential_)?lease_id["']?\s*[:=]\s*["']?)[^"',\s}]+/i
  ].freeze
  CONTEXT_PARAMETER_FILTER = ActiveSupport::ParameterFilter.new(
    Rails.application.config.filter_parameters,
    mask: "[REDACTED]"
  )
  PLUGIN_ROUTE_DISPATCHER_CONTROLLERS = [
    "Api::V1::App::PluginRoutesController",
    "Api::V1::Admin::PluginRoutesController"
  ].freeze

  module_function

  def install_notification_subscribers!
    NOTIFICATION_SUBSCRIPTION_MUTEX.synchronize do
      uninstall_notification_subscribers!
      @notification_subscriptions = [
        ActiveSupport::Notifications.subscribe("process_action.action_controller") do |_name, started, finished, _id, payload|
          duration_ms = (finished - started) * 1_000.0
          BackendExceptionLogging.ingest_request(payload, duration_ms)
          OperationalLogging.ingest_request(payload, duration_ms)
        end,
        ActiveSupport::Notifications.subscribe("perform.active_job") do |_name, started, finished, _id, payload|
          duration_ms = (finished - started) * 1_000.0
          BackendExceptionLogging.ingest_job(payload, duration_ms)
          OperationalLogging.ingest_job(payload, duration_ms)
        end
      ]
    end
  end

  def uninstall_notification_subscribers!
    Array(@notification_subscriptions).each do |subscription|
      ActiveSupport::Notifications.unsubscribe(subscription)
    end
    @notification_subscriptions = []
  end

  def enabled_for_instance?
    return true if Current.operational_log_indexing_enabled == true
    return false if suppressed?

    enabled = configured_for_instance?
    Current.operational_log_indexing_enabled = true if enabled
    enabled
  end

  def configured_for_instance?
    feature_enabled? && syrus_repository_registered?
  end

  def reset_instance_configuration_cache!
    INSTANCE_CONFIGURATION_CACHE_MUTEX.synchronize do
      @syrus_repository_registered = nil
      @syrus_repository_registered_expires_at = nil
    end
  end

  def ingest(level:, source:, message:, occurred_at: Time.current, context: {}, role: nil, hostname: nil, pid: Process.pid)
    return unless enabled_for_instance?

    suppress do
      attrs = normalized_context(context)
      event = {
        "occurred_at" => occurred_at.iso8601(6),
        "level" => normalize_level(level),
        "role" => safe_string(role.presence || process_role, 100),
        "hostname" => safe_string(hostname.presence || SyrusVersion.hostname, 255),
        "app_revision" => safe_string(SyrusVersion.current, 255),
        "pid" => pid,
        "source" => safe_string(source, 255),
        "request_id" => safe_string(attrs.delete("request_id"), 255),
        "job_id" => integer_or_nil(attrs.delete("job_id")),
        "workflow_id" => integer_or_nil(attrs.delete("workflow_id")),
        "run_id" => integer_or_nil(attrs.delete("run_id")),
        "message" => safe_string(message, MAX_MESSAGE_BYTES),
        "context" => attrs
      }.compact
      Observability::EventSink.append(kind: :operational, event: event, durable: true)
      event
    end
  rescue StandardError => e
    Rails.logger.error("[OperationalLogging] ingest failed, event dropped: #{e.class}: #{e.message}")
    nil
  end

  def ingest_request(payload, duration_ms)
    return if ignored_request?(payload)

    request = payload[:request]
    status = payload[:status].to_i
    expected_failure = expected_request_failure(payload)
    level = expected_failure.present? ? "info" : (status >= 500 || payload[:exception].present? ? "error" : "info")
    ingest(
      level: level,
      role: "web",
      source: "action_controller",
      message: "#{payload[:method]} #{payload[:path]} #{status} #{duration_ms.to_f.round(1)}ms",
      context: {
        request_id: request&.request_id || payload[:request_id],
        method: payload[:method],
        path: payload[:path],
        controller: payload[:controller],
        action: payload[:action],
        format: payload[:format],
        status: status,
        expected_failure: expected_failure,
        duration_ms: duration_ms.to_f.round(1),
        exception: Array(payload[:exception]).first,
        exception_message: Array(payload[:exception])[1],
        backtrace: formatted_backtrace(payload[:exception_object])
      }.compact_blank
    )
  end

  def ingest_job(payload, duration_ms, level: "info")
    job = payload[:job]
    return if ignored_job?(job, payload)
    return if ignored_successful_fast_job?(payload, duration_ms, level)

    current_run = Thread.current[:syrus_current_run]
    expected_failure = expected_job_failure(payload)
    ingest(
      level: payload[:exception].present? && !expected_failure ? "error" : level,
      role: "worker",
      source: "active_job",
      message: "#{job&.class&.name || payload[:job_class]} #{duration_ms.to_f.round(1)}ms",
      context: {
        **job_operational_log_context(job),
        active_job_id: job&.job_id,
        job_class: job&.class&.name || payload[:job_class],
        queue_name: job&.queue_name,
        executions: job&.executions,
        expected_failure: expected_failure ? Array(payload[:exception]).first : nil,
        exception: Array(payload[:exception]).first,
        exception_message: Array(payload[:exception])[1],
        backtrace: formatted_backtrace(payload[:exception_object]),
        job_id: current_run&.job_id,
        workflow_id: current_run&.workflow_id,
        run_id: current_run&.id
      }.compact_blank
    )
  end

  def job_operational_log_context(job)
    return {} unless job.respond_to?(:operational_log_context)

    job.operational_log_context || {}
  rescue StandardError => e
    { operational_log_context_error: "#{e.class}: #{e.message}" }
  end

  def suppress
    previous = Thread.current[:syrus_operational_logging_suppressed]
    Thread.current[:syrus_operational_logging_suppressed] = true
    yield
  ensure
    Thread.current[:syrus_operational_logging_suppressed] = previous
  end

  def suppressed?
    Thread.current[:syrus_operational_logging_suppressed]
  end

  def feature_enabled?
    suppress { Feature.operational_log_indexing_enabled? }
  rescue StandardError
    false
  end

  def syrus_repository_registered?
    cached_syrus_repository_registered do
      suppress do
        Repository.active.any? do |repository|
          McpToolPolicy.syrus_repository?(repository)
        end
      end
    end
  rescue StandardError
    false
  end

  def cached_syrus_repository_registered
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    INSTANCE_CONFIGURATION_CACHE_MUTEX.synchronize do
      if defined?(@syrus_repository_registered) &&
          @syrus_repository_registered_expires_at.to_f > now
        return @syrus_repository_registered
      end
    end

    value = yield == true

    suppress do
      INSTANCE_CONFIGURATION_CACHE_MUTEX.synchronize do
        @syrus_repository_registered = value
        @syrus_repository_registered_expires_at = now + INSTANCE_CONFIGURATION_CACHE_TTL.to_f
      end
    end

    value
  end

  def process_role
    ENV["SYRUS_PROCESS_ROLE"].presence ||
      ENV["RAILS_PROCESS_ROLE"].presence ||
      (ENV["SYRUS_MCP_SIDECAR"].present? || ENV["SYRUS_CHAT_MCP_SIDECAR"].present? ? "mcp_sidecar" : "rails")
  end

  def ignored_request?(payload)
    return true if plugin_route_dispatcher_wrapper_request?(payload)

    path = payload[:path].to_s
    return true if path.in?(%w[/up /readyz]) && payload[:status].to_i < 400 && payload[:exception].blank?

    path.start_with?(
      "/api/v1/admin/performance",
      "/api/v1/app/admin/performance",
      "/api/v1/app/admin/operational_logs"
    )
  end

  def plugin_route_dispatcher_wrapper_request?(payload)
    return false unless payload[:controller].to_s.in?(PLUGIN_ROUTE_DISPATCHER_CONTROLLERS)

    payload[:request]&.env&.fetch(PluginRouteDispatch::DISPATCHED_ROUTE_ENV_KEY, false) == true
  end

  def expected_request_failure(payload)
    return if payload[:exception].present?

    payload[:request]&.env&.fetch("syrus.expected_action_controller_failure", nil)
  end

  def expected_job_failure(payload)
    exception = payload[:exception_object]
    return true if expected_job_exception_object?(exception)

    exception_class, = Array(payload[:exception])
    expected_job_exception_class_name?(exception_class)
  end

  def expected_job_exception_object?(exception)
    return false if exception.nil?

    EXPECTED_JOB_EXCEPTION_CLASSES.any? do |class_name|
      klass = class_name.safe_constantize
      klass && exception.is_a?(klass)
    end
  end

  def expected_job_exception_class_name?(exception_class)
    return false if exception_class.blank?

    klass = exception_class.to_s.safe_constantize
    EXPECTED_JOB_EXCEPTION_CLASSES.any? do |class_name|
      expected = class_name.safe_constantize
      exception_class.to_s == class_name || (klass && expected && klass <= expected)
    end
  end

  def ignored_job?(job, payload)
    job_class = job&.class&.name || payload[:job_class].to_s
    job_class.in?([ "IndexOperationalLogEventJob", "IndexOperationalLogEventsJob", "RetentionPolicyPruneJob" ])
  end

  def ignored_successful_fast_job?(payload, duration_ms, level)
    return false if payload[:exception].present?
    return false unless normalize_level(level) == "info"

    duration_ms.to_f < ACTIVE_JOB_SUCCESS_MIN_DURATION_MS
  end

  def formatted_backtrace(exception_object)
    backtrace = exception_object&.backtrace
    return if backtrace.blank?

    cleaned = Rails.backtrace_cleaner.clean(backtrace)
    cleaned = backtrace if cleaned.blank?
    cleaned.first(MAX_BACKTRACE_FRAMES).join(" | ")
  end

  def normalize_level(level)
    level = level.to_s.downcase
    OperationalLogEvent::LEVELS.include?(level) ? level : "unknown"
  end

  def normalized_context(context)
    filtered_context = CONTEXT_PARAMETER_FILTER.filter(context.to_h)
    raw = filtered_context.to_h do |key, value|
      [ safe_string(key, 100), safe_string(redact(value), 1_000) ]
    end.compact_blank

    # Keys and values have already been normalized and redacted. Running the
    # serialized JSON through assignment redaction again can treat nested
    # diagnostic text as an assignment and corrupt the JSON document.
    JSON.parse(Mcp::Tools.utf8(raw.to_json).safe_byteslice(0, MAX_CONTEXT_BYTES))
  rescue JSON::ParserError
    {}
  end

  def redact(value)
    text = CommandRedactor.redact_assignments(value)
    SECRET_FILTERS.reduce(text) { |current, pattern| current.gsub(pattern, "\\1[REDACTED]") }
  end

  def safe_string(value, limit)
    redact(Mcp::Tools.utf8(value).gsub(/[[:space:]]+/, " ").strip).safe_byteslice(0, limit)
  end

  def integer_or_nil(value)
    Integer(value, exception: false)
  end

  def enqueue_prune_if_due
    # Retained for compatibility with older callers; pruning is scheduled
    # through recurring jobs now so ingestion never writes Solid Queue rows.
  end
end
