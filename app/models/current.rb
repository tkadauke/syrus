class Current < ActiveSupport::CurrentAttributes
  attribute :session,
            :api_user,
            :beta_mode_enabled_cache,
            :feature_enabled_cache,
            :filing_deployment_plans,
            :provider_availability_cache,
            :operational_log_indexing_enabled,
            :suppress_operational_log_index_enqueue,
            :performance_logging_enabled,
            :performance_request_context,
            :performance_sql_count,
            :performance_sql_duration_ms,
            :performance_slow_sql_count,
            :performance_sql_fingerprints,
            :performance_phase_stack,
            :cancellation_cause,
            :cancellation_parent_workflow_id,
            :cancellation_parent_event,
            :job_rollup_broadcasts

  def user
    api_user || session&.user
  end
end
