class Current < ActiveSupport::CurrentAttributes
  attribute :session,
            :api_user,
            :proposal_batch_notice,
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
            :job_rollup_broadcasts,
            :chat_header_broadcasts,
            :request_lookup_memo

  # nil means an ordinary user session. Delegated calls without a
  # repository get an empty scope, including during slug resolution.
  def delegated_repository_ids
    context = session.invocation_context if session.respond_to?(:invocation_context)
    return unless context

    context.allowed_repository_ids.presence || [ context.repository&.id ].compact
  end

  # Only persisted browser sessions can supply a human signature.
  def interactive_user
    return if api_user || !session.is_a?(Session) || !session.persisted?

    session.user if Session.exists?(id: session.id, user_id: session.user_id)
  end

  def user
    api_user || session&.user
  end
end
