class PerformanceLogEvent < ApplicationRecord
  include ObservabilityEventRecord
  include HasConfigurableRetention

  configurable_retention setting_key: :performance_log_event_retention_hours, unit: :hours

  attribute :payload, :json, default: -> { {} }

  validates :occurred_at, :event_name, presence: true

  scope :prunable, -> {
    cutoff = retention_cutoff
    cutoff ? where("occurred_at < ?", cutoff) : none
  }

  scope :expired, -> { prunable }

  def self.persist_observability_events!(rows, batch_size:)
    rows.each_slice(batch_size) do |batch|
      insert_all!(normalize_insert_rows(batch)) # rubocop:disable Rails/SkipsModelValidations
    end
  end

  def self.from_event_hash(event)
    attrs = event.to_h
    now = Time.current
    {
      occurred_at: parse_event_time(attrs["occurred_at"]) || Time.current,
      app_revision: attrs["app_revision"],
      event_name: attrs["event"],
      request_id: attrs["request_id"],
      method: attrs["method"],
      path: attrs["path"],
      controller: attrs["controller"],
      action: attrs["action"],
      phase: attrs["phase"],
      name: attrs["name"],
      trace_id: attrs["trace_id"],
      sql_fingerprint: attrs["fingerprint"].to_s.safe_byteslice(0, 700).presence,
      duration_ms: attrs["duration_ms"],
      sql_count: attrs["sql_count"],
      sql_duration_ms: attrs["sql_duration_ms"],
      slow_sql_count: attrs["slow_sql_count"],
      payload: compact_payload(attrs),
      created_at: now,
      updated_at: now
    }
  end

  def as_event_hash
    payload.to_h.merge(
      "occurred_at" => occurred_at&.iso8601(6),
      "app_revision" => app_revision,
      "event" => event_name,
      "request_id" => request_id,
      "method" => method,
      "path" => path,
      "controller" => controller,
      "action" => action,
      "phase" => phase,
      "name" => name,
      "trace_id" => trace_id,
      "fingerprint" => sql_fingerprint,
      "duration_ms" => duration_ms,
      "sql_count" => sql_count,
      "sql_duration_ms" => sql_duration_ms,
      "slow_sql_count" => slow_sql_count
    ).compact
  end

  def self.as_recent_event_hashes(limit:)
    recent_first.limit(limit).map(&:as_event_hash)
  end

  def self.compact_payload(attrs)
    {
      "format" => attrs["format"],
      "status" => attrs["status"],
      "view_runtime_ms" => attrs["view_runtime_ms"],
      "db_runtime_ms" => attrs["db_runtime_ms"],
      "sql" => attrs["sql"].to_s.safe_byteslice(0, 600).presence,
      "trigger_reasons" => compact_string_array(attrs["trigger_reasons"]),
      "job_class" => attrs["job_class"].to_s.safe_byteslice(0, 200).presence,
      "active_job_id" => attrs["active_job_id"].to_s.safe_byteslice(0, 100).presence,
      "provider_job_id" => attrs["provider_job_id"].to_s.safe_byteslice(0, 100).presence,
      "queue_name" => attrs["queue_name"].to_s.safe_byteslice(0, 100).presence,
      "priority" => attrs["priority"],
      "executions" => attrs["executions"],
      "arguments_count" => attrs["arguments_count"],
      "exception_class" => attrs["exception_class"].to_s.safe_byteslice(0, 200).presence,
      "exception_message" => attrs["exception_message"].to_s.safe_byteslice(0, 300).presence,
      "visibility_state" => attrs["visibility_state"],
      "parent_id" => attrs["parent_id"].to_s.safe_byteslice(0, 100).presence,
      "interaction_id" => attrs["interaction_id"].to_s.safe_byteslice(0, 100).presence,
      "self_sql_count" => attrs["self_sql_count"],
      "self_sql_duration_ms" => attrs["self_sql_duration_ms"],
      "self_slow_sql_count" => attrs["self_slow_sql_count"],
      "metadata" => compact_metadata(attrs["metadata"]),
      "api_requests" => compact_api_requests(attrs["api_requests"]),
      "spans" => compact_browser_spans(attrs["spans"]),
      "self_top_sql_fingerprints" => compact_top_sql_fingerprints(attrs["self_top_sql_fingerprints"]),
      "top_sql_fingerprints" => compact_top_sql_fingerprints(attrs["top_sql_fingerprints"]),
      "rss_bytes" => attrs["rss_bytes"],
      "cgroup_memory_current_bytes" => attrs["cgroup_memory_current_bytes"],
      "cgroup_memory_limit_bytes" => attrs["cgroup_memory_limit_bytes"],
      "cgroup_memory_events" => compact_numeric_hash(attrs["cgroup_memory_events"]),
      "heap_live_slots" => attrs["heap_live_slots"],
      "active_jobs" => compact_job_contexts(attrs["active_jobs"]),
      "jobs_started_since_previous_bucket" => compact_job_contexts(attrs["jobs_started_since_previous_bucket"]),
      "started_at" => attrs["started_at"],
      "ended_at" => attrs["ended_at"],
      "start_rss_bytes" => attrs["start_rss_bytes"],
      "end_rss_bytes" => attrs["end_rss_bytes"],
      "peak_rss_bytes" => attrs["peak_rss_bytes"],
      "start_cgroup_memory_current_bytes" => attrs["start_cgroup_memory_current_bytes"],
      "end_cgroup_memory_current_bytes" => attrs["end_cgroup_memory_current_bytes"],
      "peak_cgroup_memory_current_bytes" => attrs["peak_cgroup_memory_current_bytes"],
      # Live-slot movement is what separates a leak from a heap that merely
      # never shrinks: RSS growth with flat live slots is bloat, growth in both
      # means the objects are still reachable.
      "start_heap_live_slots" => attrs["start_heap_live_slots"],
      "end_heap_live_slots" => attrs["end_heap_live_slots"],
      "peak_heap_live_slots" => attrs["peak_heap_live_slots"]
    }.compact_blank
  end

  def self.compact_numeric_hash(value)
    value.to_h.first(20).to_h.transform_values { |entry| Integer(entry, exception: false) }.compact.presence
  rescue StandardError
    nil
  end

  def self.compact_job_contexts(value)
    Array(value).first(50).filter_map do |entry|
      attrs = entry.to_h
      attrs.slice("job_class", "active_job_id", "provider_job_id", "queue_name", "job_id", "workflow_id", "run_id", "repository_id")
        .compact_blank
    end.presence
  end

  def self.compact_metadata(value)
    value.to_h.transform_values { |entry| entry.to_s.safe_byteslice(0, 300) }.presence
  rescue StandardError
    nil
  end

  def self.compact_string_array(value)
    Array(value).first(5).filter_map { |entry| entry.to_s.safe_byteslice(0, 80).presence }.presence
  end

  def self.compact_api_requests(value)
    Array(value).first(10).filter_map do |entry|
      attrs = entry.to_h
      {
        "name" => attrs["name"].to_s.safe_byteslice(0, 100),
        "path" => attrs["path"].to_s.safe_byteslice(0, 300),
        "request_id" => attrs["request_id"].to_s.safe_byteslice(0, 100),
        "duration_ms" => attrs["duration_ms"],
        "status" => attrs["status"]
      }.compact_blank
    end.presence
  end

  def self.compact_browser_spans(value)
    Array(value).first(20).filter_map do |entry|
      attrs = entry.to_h
      {
        "name" => attrs["name"].to_s.safe_byteslice(0, 100),
        "duration_ms" => attrs["duration_ms"],
        "started_at_ms" => attrs["started_at_ms"],
        "metadata" => compact_metadata(attrs["metadata"])
      }.compact_blank
    end.presence
  end

  def self.compact_top_sql_fingerprints(value)
    Array(value).first(5).filter_map do |entry|
      attrs = entry.to_h
      {
        "fingerprint" => attrs["fingerprint"].to_s.safe_byteslice(0, 300),
        "sample_sql" => attrs["sample_sql"].to_s.safe_byteslice(0, 600),
        "name" => attrs["name"].to_s.safe_byteslice(0, 100),
        "query_family" => attrs["query_family"].to_s.safe_byteslice(0, 100),
        "count" => attrs["count"],
        "duplicate_count" => attrs["duplicate_count"],
        "total_duration_ms" => attrs["total_duration_ms"],
        "max_duration_ms" => attrs["max_duration_ms"]
      }.compact_blank
    end.presence
  end

  def self.normalize_insert_rows(rows)
    keys = rows.flat_map(&:keys).uniq
    rows.map { |row| keys.index_with { |key| row[key] } }
  end
end
