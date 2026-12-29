# Emit the immutable MySQL release on stdout. Full keyset scans also
# revisit subjects whose related records changed without touching them.
# Provider and lease keys use both plain and binary comparisons. MySQL
# may fold case in plain comparisons, while SQLite treats BINARY casts
# as numeric and needs the plain comparison for the fixture checks.
require "json"

evidence = {
  "action_history" => %w[chat_pending_action_id pending_action_item_id],
  "activity_lineage" => %w[job_id workflow_id step_id run_id],
  "approval_pair" => %w[state approved_at approved_via],
  "approval_provider_delegations_revocation" => %w[revoked_by_user_id revoked_at],
  "archive_totals" => %w[row_count byte_size],
  "attempt_owner" => %w[work_intent_id parent_work_unit_id preempted_by_work_unit_id],
  "bridge_identity" => %w[chat_session_id user_id],
  "bridge_owner" => %w[origin_chat_session_id target_chat_session_id],
  "build_request" => %w[runtime_image_build_request_id runtime_image_build_attempt_id],
  "capture_lineage" => %w[run_id step_id workflow_id],
  "checkpoint_lineage" => %w[run_id step_id workflow_id job_id],
  "cluster_endpoint" => %w[agentic_access_enabled],
  "compaction_boundary" => %w[chat_session_id compacted_through_message_id],
  "connection_port" => %w[port],
  "control_slot" => %w[runtime_session_id state mode active_group_key],
  "credential_generation" => %w[credential_generation recovered_credential_generation],
  "deployment_gate" => %w[job_id depends_on_job_id satisfaction_mode],
  "duration_percentiles" => %w[sample_count p50_duration_seconds p90_duration_seconds p99_duration_seconds],
  "epic_completion" => %w[state done_at],
  "epic_scope" => %w[epic_id repository_id user_id],
  "epic_target" => %w[epic_id depends_on_job_id depends_on_epic_id unresolved_chat_proposal_id],
  "folder_ownership" => %w[kind user_id],
  "goal_owner" => %w[chat_session_id user_id],
  "goal_slot" => %w[chat_session_id status],
  "grader_origin" => %w[run_id step_id workflow_id],
  "intent_completion" => %w[state satisfied_at cancelled_at],
  "invocation_result" => %w[pending_action_item_id state result_status executed_at],
  "job_lifecycle" => %w[state parent_job_id finished_at],
  "job_target" => %w[job_id depends_on_job_id depends_on_epic_id unresolved_chat_proposal_id],
  "landing_cache" => %w[landing_queue_position landing_queue_entry_position landing_queue_cached_at],
  "landing_capacity" => %w[landing_concurrency],
  "lease_budget" => %w[used_count max_uses],
  "loop_owner" => %w[chat_session_id user_id],
  "loop_slot" => %w[chat_session_id status],
  "mutex_projection" => %w[work_unit_id released_at],
  "override_binding" => %w[job_id workflow_id step_id],
  "permission_leases_revocation" => %w[revoked_by_user_id revoked_at],
  "primary_member" => %w[work_unit_id job_id],
  "probe_slot" => %w[repository_id status in_flight],
  "query_counts" => %w[sql_count slow_sql_count],
  "question_owner" => %w[chat_session_id run_id],
  "queue_reachability" => %w[state step_id],
  "recovery_history" => %w[source_step_id source_workflow_id resulting_step_id resulting_workflow_id],
  "retention_window" => %w[retention_seconds],
  "retry_messages" => %w[chat_session_id root_user_message_id user_message_id retry_message_id],
  "review_binding" => %w[state run_id submitted_at stale_at failed_at],
  "review_lineage" => %w[run_id step_id workflow_id],
  "run_account" => %w[user_id agent_provider provider_account_id],
  "run_owner" => %w[job_id step_id user_id workflow_user_id],
  "snapshot_creator" => %w[workflow_id creator_step_id],
  "step_key" => %w[step_id],
  "step_successor" => %w[workflow_id next_step_id],
  "train_backing" => %w[epic_id priority state],
  "train_completion" => %w[state finished_at],
  "train_repository" => %w[job_id merge_train_id],
  "turn_anchor" => %w[current_turn_message_id turn_in_flight],
  "turn_budget" => %w[agent_max_turns],
  "turn_message" => %w[chat_session_id chat_turn_message_id],
  "workflow_account" => %w[user_id agent_provider provider_account_id],
  "workflow_completion" => %w[state finished_at],
  "workflow_key" => %w[workflow_id],
  "workflow_scope" => %w[workflow_id scope_id],
}

rules = evidence.map do |id, columns|
  {
    id: id, sql: File.read(File.join(__dir__, "v1", "#{id}.sql")).strip,
    identity_columns: [ "row_id" ], consistency: "snapshot",
    pagination: { columns: [ "row_id" ], page_size: 250 },
    settings: { evidence_columns: columns, timeout_ms: 5000, max_rows: 5000, max_bytes: 2097152 }
  }
end
puts JSON.pretty_generate(format: 1, id: "syrus_core", version: 1, adapter: "mysql", rules: rules)
