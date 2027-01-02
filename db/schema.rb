# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

# Syrus uses this dump for SQLite development and test databases. Production
# MySQL schema authority is the migration history; do not load this SQLite
# snapshot into MySQL.

ActiveRecord::Schema[8.1].define(version: 2027_01_02_072246) do

  create_table "achievements_acknowledgments", force: :cascade do |t|
    t.bigint "unlock_id", null: false
    t.bigint "user_id", null: false
    t.datetime "acknowledged_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["unlock_id", "user_id"], name: "idx_achievements_acks_unlock_user", unique: true
    t.index ["user_id"], name: "index_achievements_acknowledgments_on_user_id"
  end

  create_table "achievements_observations", force: :cascade do |t|
    t.string "key", null: false
    t.string "owner_key", null: false
    t.string "event_key", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["key", "owner_key", "event_key"], name: "idx_achievements_observation_identity", unique: true
  end

  create_table "achievements_progresses", force: :cascade do |t|
    t.string "key", null: false
    t.string "owner_key", null: false
    t.integer "value", default: 0, null: false
    t.json "data"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["key", "owner_key"], name: "idx_achievements_progress_key_owner", unique: true
  end

  create_table "achievements_reconciliations", force: :cascade do |t|
    t.string "catalog_version", null: false
    t.string "state", default: "pending", null: false
    t.datetime "lease_expires_at"
    t.datetime "completed_at"
    t.json "completed_keys"
    t.json "skips"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "lease_token"
    t.index ["catalog_version"], name: "idx_achievements_reconciliations_version", unique: true
  end

  create_table "achievements_replays", force: :cascade do |t|
    t.bigint "unlock_id", null: false
    t.bigint "user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["unlock_id", "user_id"], name: "idx_achievements_replays_unlock_user", unique: true
    t.index ["user_id"], name: "index_achievements_replays_on_user_id"
  end

  create_table "achievements_unlocks", force: :cascade do |t|
    t.string "definition_key", null: false
    t.integer "definition_version", null: false
    t.string "scope", null: false
    t.string "owner_key", null: false
    t.bigint "user_id"
    t.string "subject_type"
    t.bigint "subject_id"
    t.json "evidence"
    t.datetime "unlocked_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "award_source", default: "event", null: false
    t.datetime "materialized_at"
    t.index ["definition_key", "owner_key"], name: "idx_achievements_unlocks_definition_owner", unique: true
    t.index ["subject_type", "subject_id"], name: "idx_achievements_unlocks_subject"
    t.index ["user_id"], name: "index_achievements_unlocks_on_user_id"
  end

  create_table "active_storage_attachments", force: :cascade do |t|
    t.bigint "blob_id", null: false
    t.datetime "created_at", null: false
    t.string "name", null: false
    t.bigint "record_id", null: false
    t.string "record_type", null: false
    t.index ["blob_id"], name: "index_active_storage_attachments_on_blob_id"
    t.index ["record_type", "record_id", "name", "blob_id"], name: "index_active_storage_attachments_uniqueness", unique: true
  end

  create_table "active_storage_blobs", force: :cascade do |t|
    t.bigint "byte_size", null: false
    t.string "checksum"
    t.string "content_type"
    t.datetime "created_at", null: false
    t.string "filename", null: false
    t.string "key", null: false
    t.text "metadata"
    t.string "service_name", null: false
    t.index ["key"], name: "index_active_storage_blobs_on_key", unique: true
  end

  create_table "active_storage_variant_records", force: :cascade do |t|
    t.bigint "blob_id", null: false
    t.string "variation_digest", null: false
    t.index ["blob_id", "variation_digest"], name: "index_active_storage_variant_records_uniqueness", unique: true
  end

  create_table "admin_actions", force: :cascade do |t|
    t.string "action", null: false
    t.datetime "created_at", null: false
    t.text "params"
    t.datetime "performed_at", null: false
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.index ["performed_at"], name: "index_admin_actions_on_performed_at"
    t.index ["user_id"], name: "index_admin_actions_on_user_id"
  end

  create_table "agent_insight_audit_events", force: :cascade do |t|
    t.integer "insight_suggestion_id", null: false
    t.string "event_type", null: false
    t.string "actor_kind", null: false
    t.integer "actor_user_id"
    t.integer "actor_run_id"
    t.json "previous_values"
    t.json "new_values"
    t.text "reason"
    t.datetime "created_at", null: false
    t.index ["actor_run_id"], name: "index_agent_insight_audit_events_on_actor_run_id"
    t.index ["actor_user_id"], name: "index_agent_insight_audit_events_on_actor_user_id"
    t.index ["insight_suggestion_id"], name: "index_agent_insight_audit_events_on_insight_suggestion_id"
  end

  create_table "agent_insight_schedule_configs", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.boolean "enabled", default: false, null: false
    t.integer "min_jobs_since_last_run", default: 5, null: false
    t.integer "max_jobs_since_last_run", default: 10, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["repository_id"], name: "index_agent_insight_schedule_configs_on_repository_id", unique: true
  end

  create_table "agent_insight_suggestions", force: :cascade do |t|
    t.integer "job_id", null: false
    t.integer "repository_id", null: false
    t.integer "created_job_id"
    t.string "title", null: false
    t.string "category", null: false
    t.string "severity", default: "medium", null: false
    t.float "confidence", default: 0.5, null: false
    t.string "state", default: "pending", null: false
    t.text "suggested_prompt"
    t.text "memory_suggestion"
    t.datetime "accepted_at"
    t.datetime "dismissed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.json "evidence"
    t.string "proposal_type", default: "informational", null: false
    t.integer "target_memory_id"
    t.integer "target_insight_id"
    t.text "stale_memory_text"
    t.text "stale_memory_evidence"
    t.datetime "retired_at"
    t.text "retired_reason"
    t.integer "superseded_by_insight_id"
    t.integer "superseded_by_job_id"
    t.index ["created_job_id"], name: "index_agent_insight_suggestions_on_created_job_id"
    t.index ["job_id"], name: "index_agent_insight_suggestions_on_job_id"
    t.index ["proposal_type"], name: "index_agent_insight_suggestions_on_proposal_type"
    t.index ["repository_id", "created_at"], name: "idx_on_repository_id_created_at_8e19aa0e5e"
    t.index ["repository_id", "state"], name: "idx_insight_suggestions_repo_state"
    t.index ["repository_id"], name: "index_agent_insight_suggestions_on_repository_id"
    t.index ["state"], name: "index_agent_insight_suggestions_on_state"
    t.index ["superseded_by_insight_id"], name: "index_agent_insight_suggestions_on_superseded_by_insight_id"
    t.index ["superseded_by_job_id"], name: "index_agent_insight_suggestions_on_superseded_by_job_id"
    t.index ["target_insight_id"], name: "index_agent_insight_suggestions_on_target_insight_id"
    t.index ["target_memory_id"], name: "index_agent_insight_suggestions_on_target_memory_id"
  end

  create_table "agent_memory_audit_events", force: :cascade do |t|
    t.integer "entry_id", null: false
    t.string "event_type", null: false
    t.string "actor_kind", null: false
    t.integer "actor_user_id"
    t.integer "actor_run_id"
    t.text "previous_content"
    t.text "new_content"
    t.string "previous_kind"
    t.string "new_kind"
    t.float "previous_confidence"
    t.float "new_confidence"
    t.datetime "created_at", null: false
    t.index ["actor_run_id"], name: "index_agent_memory_audit_events_on_actor_run_id"
    t.index ["actor_user_id"], name: "index_agent_memory_audit_events_on_actor_user_id"
    t.index ["entry_id"], name: "index_agent_memory_audit_events_on_entry_id"
  end

  create_table "agent_memory_entries", force: :cascade do |t|
    t.integer "user_id", null: false
    t.string "kind", null: false
    t.string "scope", null: false
    t.bigint "scope_id"
    t.text "content", null: false
    t.boolean "published", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "deleted_at"
    t.integer "deleted_by_user_id"
    t.string "source_type"
    t.bigint "source_id"
    t.string "author"
    t.float "confidence"
    t.datetime "last_verified_at"
    t.datetime "expires_at"
    t.string "visibility"
    t.string "portable_id", null: false
    t.index ["deleted_at"], name: "index_agent_memory_entries_on_deleted_at"
    t.index ["deleted_by_user_id"], name: "index_agent_memory_entries_on_deleted_by_user_id"
    t.index ["portable_id"], name: "index_agent_memory_entries_on_portable_id", unique: true
    t.index ["scope_id", "published", "scope"], name: "index_agent_memory_entries_on_scope_id_and_published_and_scope"
    t.index ["user_id", "scope", "scope_id"], name: "index_agent_memory_entries_on_user_id_and_scope_and_scope_id"
  end

  create_table "agent_question_events", force: :cascade do |t|
    t.integer "agent_question_id", null: false
    t.string "event_type", null: false
    t.string "source", null: false
    t.json "payload"
    t.datetime "occurred_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["agent_question_id"], name: "index_agent_question_events_on_agent_question_id"
  end

  create_table "agentic_step_kinds", force: :cascade do |t|
    t.integer "version", null: false
    t.string "kind", null: false
    t.index ["version", "kind"], name: "index_agentic_step_kinds_on_version_and_kind", unique: true
  end

  create_table "agents", force: :cascade do |t|
    t.string "resumable_type", null: false
    t.bigint "resumable_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["resumable_type", "resumable_id"], name: "index_agents_on_resumable", unique: true
  end

  create_table "alertmanager_investigations", force: :cascade do |t|
    t.string "fingerprint", null: false
    t.text "host", null: false
    t.text "runbook_url", null: false
    t.string "runbook_repository"
    t.text "runbook_ref"
    t.text "runbook_path"
    t.json "alert_payload"
    t.integer "repository_id"
    t.integer "job_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "resolution_status", default: "created", null: false
    t.text "resolution_error"
    t.index ["fingerprint", "created_at"], name: "idx_alertmanager_investigations_fingerprint_time"
    t.index ["host", "created_at"], name: "idx_alertmanager_investigations_host_time"
    t.index ["job_id"], name: "index_alertmanager_investigations_on_job_id"
    t.index ["repository_id"], name: "index_alertmanager_investigations_on_repository_id"
  end

  create_table "app_settings", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "github_app_id"
    t.text "github_app_private_key_pem"
    t.datetime "github_app_registered_at"
    t.string "github_app_slug"
    t.integer "grade_max_iterations", default: 5, null: false
    t.integer "max_job_failures", default: 3, null: false
    t.integer "merge_train_max_size", default: 20, null: false
    t.boolean "polling_paused", default: false, null: false
    t.boolean "runs_paused", default: false, null: false
    t.boolean "signups_open", default: false, null: false
    t.datetime "updated_at", null: false
    t.integer "adversarial_review_rounds", default: 0, null: false
    t.string "report_issue_repo_slug", default: "tkadauke/syrus", null: false
    t.integer "video_retention_days", default: 7, null: false
    t.integer "video_storage_budget_mb", default: 2048, null: false
    t.integer "max_concurrent_agent_runs", default: 3, null: false
    t.integer "chat_coding_workspace_budget_mb", default: 10240, null: false
    t.integer "proactive_rebase_commit_threshold", default: 20, null: false
    t.datetime "github_app_installation_sync_started_at"
    t.datetime "github_app_installation_sync_succeeded_at"
    t.integer "github_app_installation_sync_duration_ms"
    t.integer "github_app_installation_sync_records_seen"
    t.string "github_app_installation_sync_error_class"
    t.text "github_app_installation_sync_error_message"
    t.integer "rebase_failure_cooldown_minutes", default: 60, null: false
    t.boolean "workflow_admission_control_enabled", default: false, null: false
    t.datetime "workflow_admission_control_changed_at"
    t.integer "workflow_admission_control_changed_by_user_id"
    t.string "workflow_admission_policy", default: "whole_workflow", null: false
    t.string "telegram_bot_handle"
    t.text "telegram_bot_token"
    t.integer "telegram_update_offset", default: 0
    t.text "discord_bot_token"
    t.boolean "show_work_unit_debug", default: false, null: false
    t.integer "workflow_step_resource_profile_input_retention_days", default: 180, null: false
    t.integer "retention_available_space_override_gb", default: 0, null: false
    t.integer "singleton_key", default: 1, null: false
    t.json "macos_worker_desired_release"
    t.string "merge_train_failure_policy", default: "restart", null: false
    t.boolean "beta_mode_enabled", default: false, null: false
    t.integer "merge_train_multisect_section_width", default: 4, null: false
    t.integer "repository_full_poll_interval_hours", default: 24, null: false
    t.integer "max_in_flight_workflows", default: 0, null: false
    t.integer "prepared_layer_cache_gb", default: 10, null: false
    t.boolean "ui_engagement_telemetry_enabled", default: false, null: false
    t.integer "security_review_rounds", default: 0, null: false
    t.string "contained_chat_execution", default: "off", null: false
    t.boolean "permissions_enforced", default: true, null: false
    t.text "plugin_manifest_signing_key"
    t.integer "wakeup_chain_limit", default: 100, null: false
    t.integer "coworker_environment_rollback_retention_count", default: 2, null: false
    t.integer "coworker_environment_launch_failure_threshold", default: 3, null: false
    t.json "coworker_environment_policy"
    t.index ["github_app_id"], name: "index_app_settings_on_github_app_id", unique: true
    t.index ["singleton_key"], name: "index_app_settings_on_singleton_key", unique: true
    t.index ["workflow_admission_control_changed_by_user_id"], name: "idx_app_settings_workflow_admission_changed_by"
    t.check_constraint "singleton_key = 1", name: "chk_app_settings_singleton_key"
  end

  create_table "approval_provider_delegations", force: :cascade do |t|
    t.integer "owner_user_id", null: false
    t.string "provider_key", null: false
    t.string "capability", null: false
    t.string "resource_type", null: false
    t.json "resource_scope", null: false
    t.json "excluded_effects", null: false
    t.datetime "revoked_at"
    t.integer "revoked_by_user_id"
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["owner_user_id", "provider_key", "capability", "revoked_at"], name: "idx_approval_delegations_active"
    t.index ["owner_user_id"], name: "index_approval_provider_delegations_on_owner_user_id"
    t.index ["revoked_by_user_id"], name: "index_approval_provider_delegations_on_revoked_by_user_id"
  end

  create_table "authorized_invocations", force: :cascade do |t|
    t.integer "pending_action_item_id", null: false
    t.string "authority_type"
    t.integer "authority_id"
    t.string "invocation_fingerprint", null: false
    t.string "tool_name", null: false
    t.json "execution_authority", null: false
    t.json "audit_payload", null: false
    t.string "state", default: "issued", null: false
    t.string "claim_key"
    t.string "claimed_by_type"
    t.integer "claimed_by_id"
    t.datetime "claimed_at"
    t.datetime "executed_at"
    t.string "result_status"
    t.string "result_type"
    t.integer "result_id"
    t.datetime "invalidated_at"
    t.text "invalidation_reason"
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["authority_type", "authority_id", "state"], name: "idx_authorized_invocations_authority_state"
    t.index ["claim_key"], name: "idx_authorized_invocations_claim_key_unique", unique: true, where: "claim_key IS NOT NULL"
    t.index ["claimed_by_type", "claimed_by_id"], name: "index_authorized_invocations_on_claimed_by"
    t.index ["invocation_fingerprint", "state"], name: "idx_authorized_invocations_fingerprint_state"
    t.index ["pending_action_item_id"], name: "idx_authorized_invocations_item_unique", unique: true
    t.index ["result_type", "result_id"], name: "index_authorized_invocations_on_result"
  end

  create_table "auto_retry_attempts", force: :cascade do |t|
    t.string "agent_provider", null: false
    t.integer "attempt_number", null: false
    t.datetime "created_at", null: false
    t.string "failure_classification", null: false
    t.integer "job_id", null: false
    t.datetime "performed_at"
    t.string "retry_kind", null: false
    t.integer "run_id"
    t.datetime "scheduled_at", null: false
    t.string "skipped_reason"
    t.datetime "updated_at", null: false
    t.integer "workflow_id", null: false
    t.string "failed_worker_hostname"
    t.string "failed_worker_health_level"
    t.json "failed_worker_health_reasons"
    t.datetime "failed_worker_sample_observed_at"
    t.datetime "failed_worker_retry_deferred_until"
    t.json "failed_worker_retry_context"
    t.string "retry_workflow_uniqueness_key"
    t.string "skipped_reason_code"
    t.string "skip_disposition", limit: 16
    t.string "probe_wait", limit: 40
    t.datetime "probe_wait_started_at"
    t.index ["failed_worker_hostname", "failed_worker_retry_deferred_until"], name: "idx_auto_retry_attempts_failed_worker_retry"
    t.index ["job_id", "agent_provider", "failure_classification", "skipped_reason"], name: "idx_auto_retry_attempts_budget_skipped"
    t.index ["job_id", "agent_provider", "failure_classification"], name: "index_auto_retry_attempts_on_budget"
    t.index ["job_id"], name: "index_auto_retry_attempts_on_job_id"
    t.index ["performed_at", "skipped_reason", "scheduled_at", "id"], name: "idx_auto_retry_attempts_pending_schedule"
    t.index ["run_id"], name: "index_auto_retry_attempts_on_run_id"
    t.index ["updated_at", "performed_at", "skipped_reason"], name: "idx_auto_retry_attempts_settled_window"
    t.index ["workflow_id", "performed_at", "skipped_reason"], name: "idx_auto_retry_attempts_workflow_pending"
    t.index ["workflow_id", "retry_kind"], name: "index_auto_retry_attempts_on_workflow_retry_kind"
    t.index ["workflow_id", "retry_workflow_uniqueness_key"], name: "idx_auto_retry_attempts_unique_retry_workflow", unique: true
    t.index ["workflow_id"], name: "index_auto_retry_attempts_on_workflow_id"
  end

  create_table "backend_exception_events", force: :cascade do |t|
    t.datetime "occurred_at", null: false
    t.string "app_revision"
    t.string "fingerprint", null: false
    t.string "source", null: false
    t.string "role"
    t.string "hostname"
    t.integer "pid"
    t.string "request_id"
    t.string "exception_class", null: false
    t.text "message", null: false
    t.text "backtrace"
    t.string "controller"
    t.string "action"
    t.string "method"
    t.text "path"
    t.integer "status"
    t.string "job_class"
    t.string "active_job_id"
    t.string "queue_name"
    t.integer "executions"
    t.integer "job_id"
    t.integer "workflow_id"
    t.integer "run_id"
    t.json "metadata", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["app_revision", "occurred_at"], name: "index_backend_exception_events_on_revision_time"
    t.index ["exception_class", "occurred_at"], name: "index_backend_exception_events_on_class_time"
    t.index ["fingerprint", "occurred_at"], name: "index_backend_exception_events_on_fingerprint_time"
    t.index ["job_id"], name: "index_backend_exception_events_on_job_id"
    t.index ["occurred_at", "id"], name: "index_backend_exception_events_on_occurred_id"
    t.index ["path", "occurred_at"], name: "index_backend_exception_events_on_path_time"
    t.index ["run_id"], name: "index_backend_exception_events_on_run_id"
    t.index ["source", "occurred_at"], name: "index_backend_exception_events_on_source_time"
    t.index ["workflow_id"], name: "index_backend_exception_events_on_workflow_id"
  end

  create_table "bootstrap_locks", force: :cascade do |t|
    t.string "name", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["name"], name: "index_bootstrap_locks_on_name", unique: true
  end

  create_table "branch_publications", force: :cascade do |t|
    t.string "branch_name", null: false
    t.datetime "created_at", null: false
    t.string "sha", limit: 64, null: false
    t.bigint "workflow_id"
    t.index ["branch_name", "sha"], name: "idx_branch_publications_branch_sha", unique: true
    t.index ["created_at"], name: "idx_branch_publications_created_at"
  end

  create_table "break_glass_effects", force: :cascade do |t|
    t.integer "run_id", null: false
    t.integer "operator_id", null: false
    t.string "subject_type", null: false
    t.integer "subject_id", null: false
    t.string "tool", null: false
    t.json "before_value", null: false
    t.json "after_value", null: false
    t.json "inverse", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["operator_id"], name: "index_break_glass_effects_on_operator_id"
    t.index ["run_id"], name: "index_break_glass_effects_on_run_id"
    t.index ["subject_type", "subject_id"], name: "index_break_glass_effects_on_subject"
  end

  create_table "browser_error_auto_reports", force: :cascade do |t|
    t.integer "browser_error_event_id", null: false
    t.integer "user_id", null: false
    t.integer "job_id"
    t.string "app_revision", null: false
    t.string "fingerprint", null: false
    t.string "status", default: "pending", null: false
    t.text "issue_url"
    t.text "error_message"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["browser_error_event_id"], name: "index_browser_error_auto_reports_on_browser_error_event_id"
    t.index ["fingerprint", "app_revision"], name: "index_browser_error_auto_reports_on_fingerprint_revision", unique: true
    t.index ["job_id"], name: "index_browser_error_auto_reports_on_job_id"
    t.index ["status", "created_at"], name: "index_browser_error_auto_reports_on_status_created_at"
    t.index ["user_id"], name: "index_browser_error_auto_reports_on_user_id"
  end

  create_table "browser_error_events", force: :cascade do |t|
    t.integer "user_id", null: false
    t.datetime "occurred_at", null: false
    t.string "app_revision"
    t.string "fingerprint", null: false
    t.string "name"
    t.text "message", null: false
    t.text "stack"
    t.text "component_stack"
    t.text "url"
    t.string "path"
    t.string "route_id"
    t.json "route_params", null: false
    t.string "trace_id"
    t.text "user_agent"
    t.json "viewport", null: false
    t.json "feature_flags", null: false
    t.json "recent_api_requests", null: false
    t.json "recent_errors", null: false
    t.json "metadata", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.json "error_cause", null: false
    t.json "last_interaction", null: false
    t.json "resource_timings", null: false
    t.string "component_stack_unavailable_reason"
    t.string "correlation_id"
    t.integer "occurrence_count", default: 1, null: false
    t.integer "burst_duration_ms", default: 0, null: false
    t.datetime "last_occurred_at", null: false
    t.boolean "recoverable", default: false, null: false
    t.index ["app_revision", "occurred_at"], name: "index_browser_error_events_on_revision_time"
    t.index ["correlation_id"], name: "index_browser_error_events_on_correlation_id"
    t.index ["fingerprint", "occurred_at"], name: "index_browser_error_events_on_fingerprint_time"
    t.index ["occurred_at", "id"], name: "index_browser_error_events_on_occurred_id"
    t.index ["path", "occurred_at"], name: "index_browser_error_events_on_path_time"
    t.index ["user_id"], name: "index_browser_error_events_on_user_id"
  end

  create_table "build_cache_clear_requests", force: :cascade do |t|
    t.integer "user_id", null: false
    t.string "scope", null: false
    t.integer "older_than_days"
    t.text "reason", null: false
    t.string "state", default: "pending", null: false
    t.json "result"
    t.datetime "confirmed_at"
    t.datetime "cancelled_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "pending_uniqueness_key"
    t.index ["pending_uniqueness_key"], name: "idx_build_cache_clear_requests_one_pending", unique: true
    t.index ["state"], name: "index_build_cache_clear_requests_on_state"
    t.index ["user_id"], name: "index_build_cache_clear_requests_on_user_id"
  end

  create_table "build_cache_repository_settings", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.boolean "basedirs_safe", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["repository_id"], name: "index_build_cache_repository_settings_on_repository_id", unique: true
  end

  create_table "chat_agent_questions", force: :cascade do |t|
    t.integer "chat_session_id"
    t.datetime "asked_at", null: false
    t.datetime "answered_at"
    t.datetime "expired_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.json "questions"
    t.json "answers"
    t.integer "response_chat_session_id"
    t.integer "run_id"
    t.integer "answered_by_id"
    t.string "answer_source"
    t.json "defaults"
    t.datetime "times_out_at"
    t.datetime "timed_out_at"
    t.datetime "withdrawn_at"
    t.integer "chat_scoped_event_id"
    t.index ["answered_by_id"], name: "index_chat_agent_questions_on_answered_by_id"
    t.index ["chat_scoped_event_id"], name: "index_chat_agent_questions_on_chat_scoped_event_id"
    t.index ["chat_session_id", "answered_at", "expired_at"], name: "idx_chat_agent_questions_active"
    t.index ["chat_session_id"], name: "index_chat_agent_questions_on_chat_session_id"
    t.index ["response_chat_session_id"], name: "index_chat_agent_questions_on_response_chat_session_id"
    t.index ["run_id", "answered_at", "expired_at"], name: "idx_agent_questions_run_active"
    t.index ["run_id"], name: "index_chat_agent_questions_on_run_id"
  end

  create_table "chat_attachments", force: :cascade do |t|
    t.integer "attachable_id", null: false
    t.string "attachable_type", null: false
    t.datetime "attached_at", null: false
    t.integer "chat_session_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["attachable_type", "attachable_id", "chat_session_id"], name: "idx_chat_attachments_attachable_session"
    t.index ["attachable_type", "attachable_id"], name: "index_chat_attachments_on_attachable"
    t.index ["chat_session_id", "attachable_type", "attachable_id"], name: "index_chat_attachments_on_session_and_attachable", unique: true
    t.index ["chat_session_id", "attachable_type", "attached_at", "id"], name: "idx_chat_attachments_payload_order"
    t.index ["chat_session_id"], name: "index_chat_attachments_on_chat_session_id"
  end

  create_table "chat_bookmarks", force: :cascade do |t|
    t.integer "chat_message_id", null: false
    t.datetime "created_at", null: false
    t.string "kind", null: false
    t.string "label", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_message_id", "id"], name: "idx_chat_bookmarks_message_id_id"
    t.index ["chat_message_id"], name: "index_chat_bookmarks_on_chat_message_id"
  end

  create_table "chat_bridge_threads", force: :cascade do |t|
    t.integer "origin_chat_session_id", null: false
    t.integer "target_chat_session_id", null: false
    t.integer "opened_by_user_id", null: false
    t.string "state", default: "open", null: false
    t.integer "hop_count", default: 0, null: false
    t.integer "max_hops", default: 100, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["opened_by_user_id"], name: "index_chat_bridge_threads_on_opened_by_user_id"
    t.index ["origin_chat_session_id", "state"], name: "idx_chat_bridge_threads_origin_state"
    t.index ["origin_chat_session_id"], name: "index_chat_bridge_threads_on_origin_chat_session_id"
    t.index ["target_chat_session_id", "state"], name: "idx_chat_bridge_threads_target_state"
    t.index ["target_chat_session_id"], name: "index_chat_bridge_threads_on_target_chat_session_id"
  end

  create_table "chat_context_checkpoints", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.bigint "compacted_through_message_id", null: false
    t.integer "source_message_count", null: false
    t.integer "summary_version", default: 1, null: false
    t.text "summary", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_session_id", "compacted_through_message_id"], name: "idx_chat_context_checkpoints_session_message", unique: true
    t.index ["chat_session_id", "created_at"], name: "idx_chat_context_checkpoints_session_created"
    t.index ["chat_session_id"], name: "index_chat_context_checkpoints_on_chat_session_id"
  end

  create_table "chat_file_attachments", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.string "attachable_type"
    t.integer "attachable_id"
    t.string "name", null: false
    t.string "mime_type", null: false
    t.bigint "byte_size", null: false
    t.string "checksum", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["attachable_type", "attachable_id"], name: "index_chat_file_attachments_on_attachable"
    t.index ["chat_session_id", "attachable_type", "attachable_id"], name: "idx_chat_file_attachments_owner"
    t.index ["chat_session_id"], name: "index_chat_file_attachments_on_chat_session_id"
  end

  create_table "chat_goals", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.integer "user_id", null: false
    t.integer "repository_id"
    t.text "prompt", null: false
    t.text "completion_condition"
    t.json "mode_snapshot", null: false
    t.string "status", default: "active", null: false
    t.string "approval_policy", default: "manual", null: false
    t.boolean "auto_file_proposals", default: false, null: false
    t.boolean "auto_submit_jobs", default: false, null: false
    t.integer "iteration_count", default: 0, null: false
    t.datetime "terminal_at"
    t.string "terminal_reason"
    t.json "terminal_details"
    t.string "active_slot"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "consecutive_no_op_iterations", default: 0, null: false
    t.integer "consecutive_blocked_events", default: 0, null: false
    t.string "last_blocked_signature"
    t.string "last_iteration_signature"
    t.index ["chat_session_id", "active_slot"], name: "index_chat_goals_on_chat_session_id_and_active_slot", unique: true
    t.index ["chat_session_id", "status"], name: "index_chat_goals_on_chat_session_id_and_status"
    t.index ["chat_session_id"], name: "index_chat_goals_on_chat_session_id"
    t.index ["repository_id"], name: "index_chat_goals_on_repository_id"
    t.index ["user_id", "status"], name: "index_chat_goals_on_user_id_and_status"
    t.index ["user_id"], name: "index_chat_goals_on_user_id"
  end

  create_table "chat_ingress_receipts", force: :cascade do |t|
    t.integer "sender_user_id", null: false
    t.string "idempotency_key", null: false
    t.string "operation", null: false
    t.string "payload_digest", null: false
    t.integer "chat_session_id"
    t.integer "chat_message_id"
    t.integer "chat_queued_message_id"
    t.integer "response_status"
    t.json "response_body"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_message_id"], name: "index_chat_ingress_receipts_on_chat_message_id"
    t.index ["chat_queued_message_id"], name: "index_chat_ingress_receipts_on_chat_queued_message_id"
    t.index ["chat_session_id"], name: "index_chat_ingress_receipts_on_chat_session_id"
    t.index ["sender_user_id", "idempotency_key"], name: "idx_chat_ingress_receipts_sender_key", unique: true
    t.index ["sender_user_id"], name: "index_chat_ingress_receipts_on_sender_user_id"
  end

  create_table "chat_loops", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.integer "user_id", null: false
    t.text "prompt", null: false
    t.string "cadence", null: false
    t.integer "interval_seconds"
    t.string "status", null: false
    t.string "active_slot"
    t.datetime "next_fire_at"
    t.datetime "expires_at", null: false
    t.datetime "paused_at"
    t.datetime "stopped_at"
    t.datetime "completed_at"
    t.datetime "last_fired_at"
    t.boolean "pending_iteration", default: false, null: false
    t.boolean "turn_in_flight", default: false, null: false
    t.integer "iteration_count", default: 0, null: false
    t.integer "max_iterations", default: 10000, null: false
    t.string "terminal_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_session_id", "active_slot"], name: "index_chat_loops_on_chat_session_id_and_active_slot", unique: true
    t.index ["chat_session_id"], name: "index_chat_loops_on_chat_session_id"
    t.index ["status", "next_fire_at"], name: "index_chat_loops_on_status_and_next_fire_at"
    t.index ["user_id"], name: "index_chat_loops_on_user_id"
  end

  create_table "chat_message_pins", force: :cascade do |t|
    t.integer "chat_message_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_message_id", "id"], name: "idx_chat_message_pins_message_id_id"
    t.index ["chat_message_id"], name: "index_chat_message_pins_on_chat_message_id"
  end

  create_table "chat_messages", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.json "content", null: false
    t.datetime "created_at", null: false
    t.integer "proposal_id"
    t.string "role", null: false
    t.string "tool_name"
    t.string "tool_use_id"
    t.datetime "updated_at", null: false
    t.bigint "pending_action_id"
    t.bigint "sender_user_id"
    t.boolean "sidechain", default: false, null: false
    t.string "parent_tool_use_id"
    t.datetime "deleted_at"
    t.integer "deleted_by_user_id"
    t.bigint "entity_revision", default: 0, null: false
    t.json "mentions"
    t.string "client_idempotency_key"
    t.integer "chat_scoped_event_id"
    t.integer "chat_turn_message_id"
    t.index ["chat_scoped_event_id", "chat_turn_message_id"], name: "idx_chat_messages_scoped_event_turn"
    t.index ["chat_session_id", "created_at", "id"], name: "idx_chat_messages_session_created_id"
    t.index ["chat_session_id", "created_at"], name: "index_chat_messages_on_chat_session_id_and_created_at"
    t.index ["chat_session_id", "deleted_at", "id"], name: "idx_chat_messages_active_tail"
    t.index ["chat_session_id", "id"], name: "index_chat_messages_on_session_id_and_id"
    t.index ["chat_session_id", "role", "created_at", "id"], name: "idx_chat_messages_session_role_created_id"
    t.index ["chat_session_id", "role", "id"], name: "idx_chat_messages_session_role_id"
    t.index ["chat_session_id", "role", "tool_name", "created_at", "id"], name: "idx_chat_messages_session_role_tool_created_id"
    t.index ["chat_session_id", "role"], name: "idx_chat_messages_session_role"
    t.index ["chat_session_id", "tool_use_id"], name: "index_chat_messages_on_chat_session_id_and_tool_use_id"
    t.index ["chat_session_id"], name: "index_chat_messages_on_chat_session_id"
    t.index ["deleted_at"], name: "index_chat_messages_on_deleted_at"
    t.index ["deleted_by_user_id"], name: "index_chat_messages_on_deleted_by_user_id"
    t.index ["pending_action_id"], name: "index_chat_messages_on_pending_action_id"
    t.index ["proposal_id", "id"], name: "idx_chat_messages_proposal_id_id"
    t.index ["proposal_id"], name: "index_chat_messages_on_proposal_id"
    t.index ["sender_user_id", "client_idempotency_key"], name: "idx_chat_messages_sender_idempotency", unique: true, where: "client_idempotency_key IS NOT NULL"
    t.index ["sender_user_id"], name: "index_chat_messages_on_sender_user_id"
  end

  create_table "chat_participants", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.integer "user_id", null: false
    t.string "role", default: "member", null: false
    t.datetime "joined_at", null: false
    t.datetime "last_read_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "hidden_at"
    t.index ["chat_session_id", "user_id"], name: "index_chat_participants_on_chat_session_id_and_user_id", unique: true
    t.index ["chat_session_id"], name: "index_chat_participants_on_chat_session_id"
    t.index ["user_id", "chat_session_id"], name: "idx_chat_participants_user_session"
    t.index ["user_id", "hidden_at"], name: "index_chat_participants_on_user_id_and_hidden_at"
    t.index ["user_id"], name: "index_chat_participants_on_user_id"
  end

  create_table "chat_pending_actions", force: :cascade do |t|
    t.string "action"
    t.string "action_type"
    t.datetime "cancelled_at"
    t.integer "chat_session_id"
    t.datetime "confirmed_at"
    t.datetime "created_at", null: false
    t.json "payload", null: false
    t.datetime "rejected_at"
    t.integer "repository_id"
    t.string "requested_by", default: "agent", null: false
    t.bigint "result_id"
    t.string "result_type"
    t.string "state", default: "pending", null: false
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.bigint "chat_message_id"
    t.string "tool_use_id"
    t.text "reason"
    t.json "before_snapshot", null: false
    t.json "after_snapshot", null: false
    t.string "execution_status"
    t.string "execution_step"
    t.text "execution_error"
    t.datetime "execution_started_at"
    t.datetime "execution_finished_at"
    t.bigint "pending_action_group_id"
    t.string "origin_type"
    t.integer "origin_id"
    t.string "subject_type"
    t.integer "subject_id"
    t.string "request_kind", default: "legacy_action", null: false
    t.string "runtime_role"
    t.string "deduplication_key"
    t.boolean "deduplication_active"
    t.text "purpose"
    t.text "non_actionable_reason"
    t.datetime "non_actionable_at"
    t.string "delivery_state"
    t.integer "delivery_attempts", default: 0, null: false
    t.datetime "delivered_at"
    t.text "last_delivery_error"
    t.json "delivery_metadata", null: false
    t.string "checkpoint_state"
    t.json "checkpoint_payload", null: false
    t.datetime "checkpointed_at"
    t.datetime "resume_started_at"
    t.datetime "resumed_at"
    t.integer "resume_attempts", default: 0, null: false
    t.text "last_resume_error"
    t.datetime "dismissed_at"
    t.integer "outcome_message_id"
    t.datetime "outcome_wake_enqueued_at"
    t.boolean "legacy_outcome", default: false, null: false
    t.string "execution_error_code"
    t.index ["chat_message_id"], name: "index_chat_pending_actions_on_chat_message_id"
    t.index ["chat_session_id", "state", "confirmed_at"], name: "idx_chat_pending_actions_payload_confirmed"
    t.index ["chat_session_id", "state", "created_at"], name: "index_chat_pending_actions_on_session_state"
    t.index ["chat_session_id", "state"], name: "index_chat_pending_actions_on_chat_session_id_and_state"
    t.index ["chat_session_id", "tool_use_id"], name: "index_chat_pending_actions_on_session_and_tool_use_id"
    t.index ["chat_session_id"], name: "index_chat_pending_actions_on_chat_session_id"
    t.index ["deduplication_key", "deduplication_active"], name: "idx_pending_actions_active_deduplication", unique: true
    t.index ["delivery_state", "created_at"], name: "idx_pending_actions_delivery"
    t.index ["origin_type", "origin_id", "checkpoint_state"], name: "idx_pending_actions_origin_checkpoint"
    t.index ["origin_type", "origin_id"], name: "index_chat_pending_actions_on_origin"
    t.index ["outcome_message_id"], name: "index_chat_pending_actions_on_outcome_message_id"
    t.index ["pending_action_group_id"], name: "index_chat_pending_actions_on_pending_action_group_id"
    t.index ["repository_id"], name: "index_chat_pending_actions_on_repository_id"
    t.index ["result_type", "result_id"], name: "index_chat_pending_actions_on_result_type_and_result_id"
    t.index ["state", "non_actionable_at"], name: "idx_pending_actions_actionability"
    t.index ["subject_type", "subject_id"], name: "index_chat_pending_actions_on_subject"
    t.index ["user_id"], name: "index_chat_pending_actions_on_user_id"
  end

  create_table "chat_proposal_batches", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.integer "user_id", null: false
    t.string "request_key", limit: 64, null: false
    t.boolean "route_to_backlog", null: false
    t.json "proposal_ids", null: false
    t.json "results", null: false
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.json "pending_turns"
    t.index ["chat_session_id"], name: "index_chat_proposal_batches_on_chat_session_id"
    t.index ["user_id", "chat_session_id", "request_key"], name: "idx_proposal_batch_request", unique: true
    t.index ["user_id"], name: "index_chat_proposal_batches_on_user_id"
  end

  create_table "chat_proposal_dependencies", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.integer "depends_on_id", null: false
    t.integer "proposal_id", null: false
    t.datetime "updated_at", null: false
    t.index ["depends_on_id"], name: "index_chat_proposal_dependencies_on_depends_on_id"
    t.index ["proposal_id", "depends_on_id"], name: "index_chat_prop_deps_on_proposal_and_depends_on", unique: true
    t.index ["proposal_id"], name: "index_chat_proposal_dependencies_on_proposal_id"
  end

  create_table "chat_proposals", force: :cascade do |t|
    t.text "body", null: false
    t.integer "chat_session_id", null: false
    t.integer "child_position"
    t.datetime "confirmed_at"
    t.datetime "created_at", null: false
    t.datetime "discarded_at"
    t.datetime "edited_at"
    t.integer "epic_id"
    t.datetime "filed_at"
    t.integer "github_issue_number"
    t.integer "job_id"
    t.string "kind", default: "syrus_issue", null: false
    t.string "labels"
    t.integer "parent_proposal_id"
    t.datetime "rejected_at"
    t.integer "repository_id"
    t.string "slug", null: false
    t.string "state", default: "proposed", null: false
    t.integer "target_epic_id"
    t.string "title", null: false
    t.datetime "updated_at", null: false
    t.datetime "withdrawn_at"
    t.json "depends_on_epic_ids"
    t.json "depends_on_job_ids"
    t.text "epic_depends_on_tokens"
    t.json "media_ids", null: false
    t.integer "chat_goal_id"
    t.json "goal_prompt_snapshot"
    t.boolean "route_to_backlog", default: false, null: false
    t.boolean "investigation", default: false, null: false
    t.string "provider_setting", default: "default", null: false
    t.string "planned_execution_project_label"
    t.string "planned_execution_target_label"
    t.json "planned_execution_capabilities"
    t.string "planned_execution_source"
    t.json "dependency_requirements"
    t.string "priority", default: "medium", null: false
    t.string "proposer_type"
    t.integer "proposer_id"
    t.integer "response_chat_session_id"
    t.bigint "insert_after_job_id"
    t.string "question_eagerness"
    t.text "question_eagerness_reason"
    t.index ["chat_goal_id", "created_at"], name: "index_chat_proposals_on_chat_goal_id_and_created_at"
    t.index ["chat_goal_id"], name: "index_chat_proposals_on_chat_goal_id"
    t.index ["chat_session_id", "slug"], name: "index_chat_proposals_on_chat_session_id_and_slug", unique: true
    t.index ["chat_session_id", "state"], name: "index_chat_proposals_on_chat_session_id_and_state"
    t.index ["chat_session_id"], name: "index_chat_proposals_on_chat_session_id"
    t.index ["epic_id"], name: "index_chat_proposals_on_epic_id"
    t.index ["job_id"], name: "index_chat_proposals_on_job_id"
    t.index ["parent_proposal_id"], name: "index_chat_proposals_on_parent_proposal_id"
    t.index ["proposer_type", "proposer_id"], name: "index_chat_proposals_on_proposer"
    t.index ["repository_id"], name: "index_chat_proposals_on_repository_id"
    t.index ["response_chat_session_id"], name: "index_chat_proposals_on_response_chat_session_id"
    t.index ["target_epic_id"], name: "index_chat_proposals_on_target_epic_id"
  end

  create_table "chat_queued_messages", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.json "content", null: false
    t.datetime "created_at", null: false
    t.datetime "delivered_at"
    t.datetime "updated_at", null: false
    t.string "client_idempotency_key"
    t.index ["chat_session_id", "client_idempotency_key"], name: "idx_chat_queued_messages_session_idempotency", unique: true, where: "client_idempotency_key IS NOT NULL"
    t.index ["chat_session_id", "delivered_at", "created_at", "id"], name: "idx_chat_queued_messages_pending_order"
    t.index ["chat_session_id"], name: "index_chat_queued_messages_on_chat_session_id"
  end

  create_table "chat_scoped_events", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.integer "repository_id"
    t.integer "job_id"
    t.integer "epic_id"
    t.integer "proposal_id"
    t.integer "chat_message_id"
    t.string "source_kind", null: false
    t.string "delivery_state", default: "pending", null: false
    t.string "dedupe_key"
    t.json "payload", null: false
    t.datetime "delivered_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "evaluator_state", default: "pending", null: false
    t.json "evaluator_result"
    t.string "evaluator_session_id"
    t.text "evaluator_error"
    t.datetime "evaluated_at"
    t.integer "evaluator_attempts", default: 0, null: false
    t.string "delivery_kind"
    t.integer "chat_wakeup_id"
    t.datetime "dismissed_at"
    t.text "dismissal_reason"
    t.text "delivery_error"
    t.index ["chat_message_id"], name: "index_chat_scoped_events_on_chat_message_id"
    t.index ["chat_session_id", "created_at", "id"], name: "idx_chat_scoped_events_session_created_id"
    t.index ["chat_session_id", "dedupe_key"], name: "idx_chat_scoped_events_dedupe", unique: true
    t.index ["chat_session_id", "delivery_state", "created_at"], name: "idx_chat_scoped_events_delivery"
    t.index ["chat_session_id"], name: "index_chat_scoped_events_on_chat_session_id"
    t.index ["chat_wakeup_id"], name: "index_chat_scoped_events_on_chat_wakeup_id"
    t.index ["created_at", "id"], name: "idx_chat_scoped_events_recent_observability"
    t.index ["epic_id"], name: "index_chat_scoped_events_on_epic_id"
    t.index ["evaluator_state", "created_at"], name: "idx_chat_scoped_events_evaluator"
    t.index ["job_id"], name: "index_chat_scoped_events_on_job_id"
    t.index ["proposal_id"], name: "index_chat_scoped_events_on_proposal_id"
    t.index ["repository_id"], name: "index_chat_scoped_events_on_repository_id"
  end

  create_table "chat_scratchpad_items", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.text "content", null: false
    t.integer "position", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_session_id", "position", "id"], name: "index_chat_scratchpad_items_on_session_position"
    t.index ["chat_session_id"], name: "index_chat_scratchpad_items_on_chat_session_id"
  end

  create_table "chat_sessions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.decimal "cumulative_cost_usd", precision: 12, scale: 6, default: "0.0", null: false
    t.bigint "cumulative_input_tokens", default: 0, null: false
    t.bigint "cumulative_output_tokens", default: 0, null: false
    t.datetime "last_message_at"
    t.boolean "onboarding", default: false, null: false
    t.datetime "stop_requested_at"
    t.string "title"
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.string "workspace_path"
    t.datetime "last_read_at"
    t.text "pinned_context"
    t.datetime "hidden_at"
    t.string "chat_provider", null: false
    t.boolean "pinned", default: false, null: false
    t.string "share_token"
    t.string "suggested_next_step"
    t.string "mode"
    t.string "coding_checkout_branch"
    t.boolean "coding_checkout_uncommitted", default: false, null: false
    t.boolean "daemon_connected", default: false, null: false
    t.string "daemon_repo"
    t.string "daemon_branch"
    t.string "local_daemon_state"
    t.string "local_daemon_repo"
    t.string "local_daemon_branch"
    t.string "chat_model"
    t.string "chat_effort"
    t.string "coding_relay_address"
    t.string "coding_relay_token"
    t.boolean "turn_in_flight", default: false, null: false
    t.string "coding_checkout_prepare_status"
    t.datetime "coding_checkout_prepare_started_at"
    t.datetime "coding_checkout_prepare_finished_at"
    t.text "coding_checkout_prepare_failure"
    t.string "system_kind"
    t.string "trigger_policy", default: "speak_when_spoken_to", null: false
    t.string "origin_platform"
    t.json "artifacts", null: false
    t.string "conversation_kind", default: "direct", null: false
    t.boolean "title_auto_fallback", default: false, null: false
    t.datetime "deleted_at"
    t.integer "deleted_by_user_id"
    t.string "workspace_storage_key"
    t.decimal "daily_cost_usd", precision: 12, scale: 6, default: "0.0", null: false
    t.date "daily_cost_date"
    t.bigint "entity_revision", default: 0, null: false
    t.bigint "current_turn_message_id"
    t.string "coding_relay_refresh_status"
    t.integer "coding_relay_refresh_attempt", default: 0, null: false
    t.datetime "coding_relay_refresh_started_at"
    t.datetime "coding_relay_refresh_finished_at"
    t.text "coding_relay_refresh_failure"
    t.bigint "archived_through_message_id"
    t.index ["cumulative_cost_usd"], name: "idx_chat_sessions_spending_cost"
    t.index ["deleted_at"], name: "index_chat_sessions_on_deleted_at"
    t.index ["deleted_by_user_id"], name: "index_chat_sessions_on_deleted_by_user_id"
    t.index ["origin_platform", "user_id"], name: "index_chat_sessions_on_origin_platform_and_user_id"
    t.index ["share_token"], name: "index_chat_sessions_on_share_token", unique: true
    t.index ["turn_in_flight", "last_message_at"], name: "idx_chat_sessions_stale_turns"
    t.index ["user_id", "cumulative_cost_usd"], name: "idx_chat_sessions_spending_user_cost"
    t.index ["user_id", "daily_cost_date", "daily_cost_usd"], name: "idx_chat_sessions_daily_spend"
    t.index ["user_id", "deleted_at", "hidden_at", "system_kind", "pinned", "last_message_at", "created_at", "id"], name: "idx_chat_sessions_active_index_order"
    t.index ["user_id", "hidden_at", "system_kind", "pinned", "last_message_at", "created_at", "id"], name: "idx_chat_sessions_index_order"
    t.index ["user_id", "hidden_at"], name: "index_chat_sessions_on_user_id_and_hidden_at"
    t.index ["user_id", "system_kind"], name: "index_chat_sessions_on_user_id_and_system_kind", unique: true
    t.index ["user_id"], name: "index_chat_sessions_on_user_id"
    t.index ["workspace_path"], name: "index_chat_sessions_on_workspace_path"
  end

  create_table "chat_shares", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.string "target_type", null: false
    t.integer "target_id", null: false
    t.integer "shared_by_user_id", null: false
    t.datetime "created_at", null: false
    t.index ["chat_session_id", "target_type", "target_id"], name: "idx_on_chat_session_id_target_type_target_id_f9ba71187b", unique: true
    t.index ["chat_session_id"], name: "index_chat_shares_on_chat_session_id"
    t.index ["shared_by_user_id"], name: "index_chat_shares_on_shared_by_user_id"
    t.index ["target_type", "target_id"], name: "index_chat_shares_on_target"
  end

  create_table "chat_shell_commands", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.integer "user_id", null: false
    t.integer "spawned_process_id"
    t.text "command", null: false
    t.text "output"
    t.string "outcome", limit: 32
    t.integer "exit_status"
    t.datetime "started_at", null: false
    t.datetime "finished_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "local_tool_call_id"
    t.index ["chat_session_id", "finished_at"], name: "idx_chat_shell_commands_session_in_flight"
    t.index ["local_tool_call_id"], name: "index_chat_shell_commands_on_local_tool_call_id"
    t.index ["spawned_process_id"], name: "index_chat_shell_commands_on_spawned_process_id"
    t.index ["user_id"], name: "index_chat_shell_commands_on_user_id"
  end

  create_table "chat_spend_entries", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.integer "user_id", null: false
    t.datetime "incurred_at", null: false
    t.decimal "cost_usd", precision: 12, scale: 6, null: false
    t.string "agent_provider", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["agent_provider", "incurred_at"], name: "idx_chat_spend_entries_provider_window"
    t.index ["chat_session_id"], name: "index_chat_spend_entries_on_chat_session_id"
    t.index ["user_id", "incurred_at", "cost_usd"], name: "idx_chat_spend_entries_user_window"
    t.index ["user_id"], name: "index_chat_spend_entries_on_user_id"
  end

  create_table "chat_turn_auto_retry_attempts", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.integer "root_user_message_id", null: false
    t.integer "user_message_id", null: false
    t.integer "retry_message_id"
    t.integer "attempt_number", null: false
    t.datetime "scheduled_at", null: false
    t.datetime "performed_at"
    t.datetime "exhausted_at"
    t.string "skipped_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_session_id", "root_user_message_id", "attempt_number"], name: "idx_chat_turn_auto_retries_budget", unique: true
    t.index ["chat_session_id"], name: "index_chat_turn_auto_retry_attempts_on_chat_session_id"
    t.index ["retry_message_id"], name: "index_chat_turn_auto_retry_attempts_on_retry_message_id"
    t.index ["root_user_message_id"], name: "index_chat_turn_auto_retry_attempts_on_root_user_message_id"
    t.index ["scheduled_at", "performed_at", "skipped_reason"], name: "idx_chat_turn_auto_retries_due"
    t.index ["user_message_id"], name: "index_chat_turn_auto_retry_attempts_on_user_message_id"
  end

  create_table "chat_wakeups", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.integer "user_id", null: false
    t.text "prompt", null: false
    t.datetime "fire_at", null: false
    t.string "state", default: "pending", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.json "metadata"
    t.integer "chain_depth", default: 1, null: false
    t.integer "source_wakeup_id"
    t.datetime "fire_retry_at"
    t.index ["chat_session_id"], name: "index_chat_wakeups_on_chat_session_id"
    t.index ["source_wakeup_id"], name: "index_chat_wakeups_on_source_wakeup_id"
    t.index ["state", "fire_at"], name: "index_chat_wakeups_on_state_and_fire_at"
    t.index ["user_id"], name: "index_chat_wakeups_on_user_id"
  end

  create_table "cognitive_engagement_events", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.integer "user_id", null: false
    t.integer "diff_review_version_id"
    t.string "source_type", limit: 64, null: false
    t.string "engagement_kind", limit: 32, null: false
    t.string "evidence_type", limit: 64, null: false
    t.bigint "evidence_id"
    t.string "evidence_key", null: false
    t.datetime "occurred_at", null: false
    t.string "commit_sha"
    t.string "base_sha"
    t.string "head_sha"
    t.string "anchor_kind", limit: 32, null: false
    t.string "anchor_key", null: false
    t.string "idempotency_key", limit: 64, null: false
    t.string "path"
    t.string "side", limit: 16
    t.integer "start_line"
    t.integer "end_line"
    t.decimal "weight", precision: 4, scale: 3, null: false
    t.decimal "confidence", precision: 4, scale: 3
    t.string "quality", limit: 64
    t.json "metadata", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["diff_review_version_id"], name: "index_cognitive_engagement_events_on_diff_review_version_id"
    t.index ["repository_id", "base_sha", "head_sha", "path"], name: "idx_cognitive_engagement_events_diff_identity"
    t.index ["repository_id", "path", "occurred_at", "id"], name: "idx_cognitive_engagement_events_repo_path_time"
    t.index ["repository_id", "source_type", "occurred_at", "id"], name: "idx_cognitive_engagement_events_repo_source_time"
    t.index ["repository_id", "user_id", "source_type", "idempotency_key"], name: "idx_cognitive_engagement_events_idempotency", unique: true
    t.index ["repository_id"], name: "index_cognitive_engagement_events_on_repository_id"
    t.index ["user_id"], name: "index_cognitive_engagement_events_on_user_id"
  end

  create_table "cognitive_review_discussion_entries", force: :cascade do |t|
    t.integer "note_id", null: false
    t.integer "user_id"
    t.text "body", null: false
    t.json "metadata", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["note_id", "created_at", "id"], name: "idx_cognitive_review_discussions_note_order"
    t.index ["note_id"], name: "index_cognitive_review_discussion_entries_on_note_id"
    t.index ["user_id"], name: "index_cognitive_review_discussion_entries_on_user_id"
  end

  create_table "cognitive_review_notes", force: :cascade do |t|
    t.integer "job_id", null: false
    t.integer "workflow_id", null: false
    t.integer "run_id", null: false
    t.integer "diff_review_version_id", null: false
    t.integer "acknowledged_by_user_id"
    t.integer "discussion_started_by_user_id"
    t.integer "last_discussed_by_user_id"
    t.string "path", null: false
    t.string "side", null: false
    t.integer "start_line", null: false
    t.integer "end_line", null: false
    t.integer "old_start_line"
    t.integer "old_end_line"
    t.integer "new_start_line"
    t.integer "new_end_line"
    t.string "title", null: false
    t.string "summary"
    t.text "explanation", null: false
    t.json "reason_codes", null: false
    t.decimal "confidence", precision: 5, scale: 4
    t.string "priority", default: "medium", null: false
    t.json "source_metadata", null: false
    t.string "state", default: "open", null: false
    t.string "idempotency_key", null: false
    t.datetime "acknowledged_at"
    t.datetime "discussion_started_at"
    t.datetime "last_discussed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["acknowledged_by_user_id"], name: "index_cognitive_review_notes_on_acknowledged_by_user_id"
    t.index ["diff_review_version_id"], name: "index_cognitive_review_notes_on_diff_review_version_id"
    t.index ["discussion_started_by_user_id"], name: "index_cognitive_review_notes_on_discussion_started_by_user_id"
    t.index ["job_id", "diff_review_version_id", "state", "path", "id"], name: "idx_cognitive_review_notes_job_version_state"
    t.index ["job_id", "path", "side", "start_line", "end_line"], name: "idx_cognitive_review_notes_range"
    t.index ["job_id"], name: "index_cognitive_review_notes_on_job_id"
    t.index ["last_discussed_by_user_id"], name: "index_cognitive_review_notes_on_last_discussed_by_user_id"
    t.index ["run_id", "diff_review_version_id", "idempotency_key"], name: "idx_cognitive_review_notes_idempotency", unique: true
    t.index ["run_id"], name: "index_cognitive_review_notes_on_run_id"
    t.index ["workflow_id"], name: "index_cognitive_review_notes_on_workflow_id"
  end

  create_table "command_spans", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.bigint "workflow_id", null: false
    t.bigint "step_id", null: false
    t.bigint "run_id", null: false
    t.bigint "spawned_process_id"
    t.integer "sequence", null: false
    t.string "name", limit: 128, null: false
    t.string "command_excerpt", limit: 1024, null: false
    t.datetime "started_at", null: false
    t.datetime "finished_at"
    t.integer "duration_ms"
    t.integer "exit_status"
    t.string "outcome", limit: 32
    t.string "hostname", limit: 255
    t.json "metadata", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.json "resource_attribution"
    t.string "idempotency_key"
    t.index ["hostname", "started_at"], name: "index_command_spans_on_hostname_and_started_at"
    t.index ["run_id", "idempotency_key"], name: "idx_command_spans_run_idempotency", unique: true
    t.index ["run_id", "sequence"], name: "index_command_spans_on_run_id_and_sequence", unique: true
    t.index ["spawned_process_id"], name: "index_command_spans_on_spawned_process_id"
    t.index ["workflow_id", "step_id"], name: "index_command_spans_on_workflow_id_and_step_id"
  end

  create_table "connected_accounts_accounts", force: :cascade do |t|
    t.string "provider", null: false
    t.string "display_label", null: false
    t.json "granted_scopes", null: false
    t.string "status", null: false
    t.boolean "read_only", null: false
    t.json "scope_ceiling"
    t.json "acting_modes", null: false
    t.integer "owner_user_id"
    t.integer "credential_store_credential_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "owner_kind", null: false
    t.datetime "last_success_at"
    t.datetime "last_error_at"
    t.text "last_error"
    t.index ["credential_store_credential_id"], name: "idx_on_credential_store_credential_id_7b6d26bf18"
    t.index ["owner_kind"], name: "index_connected_accounts_accounts_on_owner_kind"
    t.index ["owner_user_id", "provider"], name: "idx_connected_accounts_owner_provider"
    t.index ["owner_user_id"], name: "index_connected_accounts_accounts_on_owner_user_id"
  end

  create_table "connected_accounts_oauth_states", force: :cascade do |t|
    t.string "digest", null: false
    t.string "session_digest", null: false
    t.text "code_verifier", null: false
    t.json "requested_scopes", null: false
    t.boolean "read_only", null: false
    t.string "provider", null: false
    t.integer "user_id", null: false
    t.datetime "expires_at", null: false
    t.datetime "used_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["digest"], name: "idx_connected_accounts_oauth_state_digest", unique: true
    t.index ["user_id"], name: "index_connected_accounts_oauth_states_on_user_id"
  end

  create_table "connected_accounts_provider_configs", force: :cascade do |t|
    t.string "provider_key", null: false
    t.string "authorize_url", null: false
    t.string "token_url", null: false
    t.string "revoke_url"
    t.string "identity_url", null: false
    t.string "validate_url"
    t.string "client_id", null: false
    t.text "client_secret", null: false
    t.json "scope_catalog", null: false
    t.json "read_only_scopes", null: false
    t.json "api_origins", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "allow_as_owner", default: false, null: false
    t.index ["provider_key"], name: "idx_connected_accounts_provider_key", unique: true
  end

  create_table "coworker_base_releases", force: :cascade do |t|
    t.bigint "runtime_image_id", null: false
    t.string "platform", limit: 64, null: false
    t.integer "generation", null: false
    t.integer "runtime_abi", null: false
    t.integer "compat_min", null: false
    t.integer "compat_max", null: false
    t.string "status", limit: 32, default: "candidate", null: false
    t.string "active_key", limit: 64
    t.datetime "promoted_at"
    t.string "promoted_by", limit: 100
    t.datetime "retired_at"
    t.string "retired_by", limit: 100
    t.datetime "supported_until"
    t.datetime "revoked_at"
    t.string "revoked_by", limit: 100
    t.string "revocation_severity", limit: 32
    t.string "revoked_reason", limit: 500
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["active_key"], name: "idx_cbr_active_key", unique: true
    t.index ["platform", "status"], name: "idx_cbr_platform_status"
    t.index ["runtime_image_id"], name: "idx_cbr_image", unique: true
  end

  create_table "coworker_chats", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.integer "coworker_id"
    t.string "role", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "unsaved_workspace_branch"
    t.string "unsaved_workspace_path"
    t.text "unsaved_workspace_error"
    t.string "unsaved_workspace_failure_kind"
    t.string "unsaved_workspace_operation"
    t.datetime "unsaved_workspace_first_failed_at"
    t.datetime "unsaved_workspace_last_failed_at"
    t.integer "unsaved_workspace_attempt_count"
    t.bigint "unsaved_workspace_notice_message_id"
    t.datetime "unsaved_workspace_retry_exhausted_at"
    t.datetime "unsaved_workspace_retry_scheduled_at"
    t.string "unsaved_workspace_retry_token"
    t.integer "source_chat_session_id"
    t.integer "last_delivered_message_id"
    t.virtual "main_coworker_id", type: :bigint, as: "CASE WHEN role = 'main' THEN coworker_id ELSE NULL END", stored: true
    t.string "archived_coworker_name"
    t.string "archived_coworker_handle"
    t.string "archived_coworker_accent_hex"
    t.string "archived_coworker_avatar_key"
    t.index ["archived_coworker_handle"], name: "index_coworker_chats_on_archived_coworker_handle"
    t.index ["chat_session_id"], name: "index_coworker_chats_on_chat_session_id", unique: true
    t.index ["coworker_id", "source_chat_session_id"], name: "idx_coworker_chats_mention_source", unique: true
    t.index ["main_coworker_id"], name: "index_coworker_chats_on_main_coworker_id", unique: true
    t.index ["unsaved_workspace_notice_message_id"], name: "index_coworker_chats_on_unsaved_workspace_notice_message_id"
  end

  create_table "coworker_environment_activations", force: :cascade do |t|
    t.bigint "coworker_environment_id", null: false
    t.bigint "environment_revision_id", null: false
    t.bigint "runtime_image_id", null: false
    t.bigint "previous_activation_id"
    t.bigint "verification_attestation_id", null: false
    t.bigint "authority_lease_id"
    t.bigint "inherited_from_activation_id"
    t.string "source_digest", limit: 191, null: false
    t.string "image_digest", limit: 191, null: false
    t.string "authority_kind", null: false
    t.string "actor", null: false
    t.datetime "activated_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "launch_failure_count", default: 0, null: false
    t.datetime "last_launch_failed_at"
    t.index ["coworker_environment_id", "activated_at"], name: "idx_coworker_env_activations_history"
    t.index ["coworker_environment_id", "source_digest"], name: "idx_coworker_env_activations_source"
    t.index ["environment_revision_id"], name: "idx_coworker_env_activations_revision"
  end

  create_table "coworker_environment_revisions", force: :cascade do |t|
    t.integer "coworker_environment_id", null: false
    t.integer "number", null: false
    t.string "state", default: "draft", null: false
    t.string "source_digest", limit: 191, null: false
    t.json "source_manifest"
    t.string "recipe_digest", limit: 191
    t.integer "runtime_image_build_request_id"
    t.integer "runtime_image_id"
    t.integer "coworker_base_release_id"
    t.integer "runtime_abi"
    t.integer "compat_min"
    t.integer "compat_max"
    t.integer "created_by_user_id"
    t.integer "audit_event_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["coworker_environment_id", "number"], name: "idx_coworker_env_revisions_number", unique: true
    t.index ["coworker_environment_id", "source_digest"], name: "idx_coworker_env_revisions_source"
    t.index ["runtime_image_build_request_id"], name: "idx_coworker_env_revisions_build"
    t.index ["runtime_image_id"], name: "idx_coworker_env_revisions_image"
  end

  create_table "coworker_environments", force: :cascade do |t|
    t.integer "coworker_id", null: false
    t.string "state", default: "unconfigured", null: false
    t.integer "active_revision_id"
    t.integer "candidate_revision_id"
    t.integer "active_runtime_image_id"
    t.integer "candidate_runtime_image_id"
    t.integer "last_audit_event_id"
    t.string "last_error_code"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "active_activation_id"
    t.index ["active_activation_id"], name: "index_coworker_environments_on_active_activation_id"
    t.index ["coworker_id"], name: "index_coworker_environments_on_coworker_id", unique: true
    t.index ["state"], name: "index_coworker_environments_on_state"
  end

  create_table "coworker_grants", force: :cascade do |t|
    t.integer "coworker_id", null: false
    t.string "capability", null: false
    t.json "constraints", null: false
    t.string "approval_policy", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.json "scope"
    t.index ["coworker_id", "capability"], name: "index_coworker_grants_on_coworker_id_and_capability", unique: true
    t.index ["coworker_id"], name: "index_coworker_grants_on_coworker_id"
  end

  create_table "coworker_job_autonomy_shadow_decisions", force: :cascade do |t|
    t.integer "coworker_id", null: false
    t.integer "permission_rule_id", null: false
    t.integer "repository_id", null: false
    t.integer "job_id"
    t.integer "chat_pending_action_id", null: false
    t.string "action", null: false
    t.string "predicted_decision", null: false
    t.json "evidence"
    t.json "guardrail_outcomes"
    t.string "operator_decision"
    t.datetime "operator_decided_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["action"], name: "index_coworker_job_autonomy_shadow_decisions_on_action"
    t.index ["chat_pending_action_id"], name: "idx_on_chat_pending_action_id_d261f608a1"
    t.index ["coworker_id"], name: "index_coworker_job_autonomy_shadow_decisions_on_coworker_id"
    t.index ["job_id"], name: "index_coworker_job_autonomy_shadow_decisions_on_job_id"
    t.index ["operator_decision"], name: "idx_on_operator_decision_e754d70a99"
    t.index ["repository_id"], name: "index_coworker_job_autonomy_shadow_decisions_on_repository_id"
  end

  create_table "coworker_provisioning_attempts", force: :cascade do |t|
    t.integer "owner_user_id", null: false
    t.integer "coworker_id"
    t.string "idempotency_key", null: false
    t.string "remote_owner", null: false
    t.string "remote_name", null: false
    t.string "handle", null: false
    t.string "branch", null: false
    t.string "expected_seeded_commit"
    t.string "state", default: "provisioning", null: false
    t.integer "retry_count", default: 0, null: false
    t.text "last_error"
    t.datetime "seeded_at"
    t.datetime "completed_at"
    t.datetime "cleanup_started_at"
    t.datetime "cleaned_at"
    t.datetime "manual_attention_at"
    t.datetime "acknowledged_at"
    t.integer "acknowledged_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["acknowledged_by_id"], name: "index_coworker_provisioning_attempts_on_acknowledged_by_id"
    t.index ["coworker_id"], name: "index_coworker_provisioning_attempts_on_coworker_id"
    t.index ["owner_user_id", "idempotency_key"], name: "idx_coworker_provisioning_attempts_idempotency", unique: true
    t.index ["owner_user_id"], name: "index_coworker_provisioning_attempts_on_owner_user_id"
    t.index ["state", "updated_at"], name: "idx_coworker_provisioning_attempts_reconciliation"
  end

  create_table "coworker_review_contexts", force: :cascade do |t|
    t.integer "run_id", null: false
    t.integer "review_evidence_id", null: false
    t.integer "coworker_id"
    t.json "manifest"
    t.text "exact_context"
    t.string "workspace_path"
    t.string "persistence_state", default: "prepared", null: false
    t.string "persisted_commit_sha"
    t.string "persistence_error_code"
    t.json "persistence_error_details"
    t.datetime "persisted_at"
    t.datetime "tombstoned_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["review_evidence_id"], name: "index_coworker_review_contexts_on_review_evidence_id", unique: true
    t.index ["run_id"], name: "index_coworker_review_contexts_on_run_id", unique: true
  end

  create_table "coworker_turn_environment_bindings", force: :cascade do |t|
    t.bigint "chat_session_id", null: false
    t.bigint "user_message_id", null: false
    t.bigint "coworker_id", null: false
    t.bigint "environment_activation_id"
    t.bigint "environment_revision_id"
    t.bigint "coworker_base_release_id", null: false
    t.bigint "runtime_image_id", null: false
    t.boolean "feature_gate_enabled", null: false
    t.string "selection_kind", limit: 32, null: false
    t.string "image_digest", limit: 191, null: false
    t.string "base_digest", limit: 191, null: false
    t.integer "runtime_abi", null: false
    t.string "revocation_state", limit: 32, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_session_id", "created_at"], name: "idx_coworker_turn_env_bindings_chat"
    t.index ["image_digest"], name: "idx_coworker_turn_env_bindings_digest"
    t.index ["user_message_id"], name: "idx_coworker_turn_env_bindings_message", unique: true
  end

  create_table "coworker_workspace_conflicts", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.integer "repository_id", null: false
    t.string "source_branch", null: false
    t.string "recovery_ref"
    t.json "files", null: false
    t.json "versions", null: false
    t.text "detail"
    t.string "state", default: "pending", null: false
    t.integer "attempt_count", default: 0, null: false
    t.datetime "notified_at"
    t.datetime "resolved_at"
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_session_id", "repository_id", "state"], name: "idx_coworker_workspace_conflicts_active"
    t.index ["chat_session_id"], name: "index_coworker_workspace_conflicts_on_chat_session_id"
    t.index ["repository_id"], name: "index_coworker_workspace_conflicts_on_repository_id"
  end

  create_table "coworker_workspace_repositories", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["repository_id"], name: "index_coworker_workspace_repositories_on_repository_id", unique: true
  end

  create_table "coworkers", force: :cascade do |t|
    t.integer "owner_user_id", null: false
    t.string "name", null: false
    t.string "handle", null: false
    t.string "chat_provider"
    t.string "chat_model"
    t.string "chat_effort"
    t.string "state", default: "active", null: false
    t.string "workspace_repo", null: false
    t.string "accent_hex", null: false
    t.string "avatar_key"
    t.string "role_summary"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["handle"], name: "index_coworkers_on_handle", unique: true
    t.index ["owner_user_id"], name: "index_coworkers_on_owner_user_id"
  end

  create_table "coworkers_chat_agents", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.integer "coworker_id", null: false
    t.integer "added_by_user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "after_reply", default: "wake", null: false
    t.index ["added_by_user_id"], name: "index_coworkers_chat_agents_on_added_by_user_id"
    t.index ["chat_session_id", "coworker_id"], name: "idx_coworkers_chat_agents_unique_roster", unique: true
    t.index ["chat_session_id"], name: "index_coworkers_chat_agents_on_chat_session_id"
    t.index ["coworker_id"], name: "index_coworkers_chat_agents_on_coworker_id"
  end

  create_table "credential_store_credential_access_events", force: :cascade do |t|
    t.integer "credential_id"
    t.integer "user_id"
    t.integer "repository_id"
    t.integer "job_id"
    t.integer "workflow_id"
    t.integer "run_id"
    t.integer "chat_session_id"
    t.string "tool_name"
    t.string "surface", null: false
    t.string "action", null: false
    t.string "purpose"
    t.string "result", null: false
    t.string "denial_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.json "metadata", null: false
    t.string "lease_id"
    t.integer "completion_of_event_id"
    t.index ["chat_session_id", "created_at", "id"], name: "idx_credential_store_access_chat_time"
    t.index ["chat_session_id"], name: "idx_on_chat_session_id_a1b0bedb87"
    t.index ["completion_of_event_id"], name: "idx_credential_store_access_events_completion", unique: true
    t.index ["credential_id", "created_at", "id"], name: "idx_credential_store_access_credential_time"
    t.index ["credential_id"], name: "idx_on_credential_id_db7bd8d2f4"
    t.index ["job_id"], name: "index_credential_store_credential_access_events_on_job_id"
    t.index ["lease_id"], name: "idx_credential_store_access_events_lease_id", unique: true
    t.index ["repository_id"], name: "idx_on_repository_id_8d397b8213"
    t.index ["run_id", "created_at", "id"], name: "idx_credential_store_access_run_time"
    t.index ["run_id"], name: "index_credential_store_credential_access_events_on_run_id"
    t.index ["user_id"], name: "index_credential_store_credential_access_events_on_user_id"
    t.index ["workflow_id"], name: "index_credential_store_credential_access_events_on_workflow_id"
  end

  create_table "credential_store_credentials", force: :cascade do |t|
    t.string "name", null: false
    t.text "description"
    t.string "credential_type", null: false
    t.string "scope_type", null: false
    t.bigint "scope_id"
    t.integer "created_by_id", null: false
    t.integer "owner_user_id"
    t.text "payload", null: false
    t.json "safe_metadata", null: false
    t.json "target_constraints", null: false
    t.json "allowed_surfaces", null: false
    t.json "allowed_tools", null: false
    t.datetime "expires_at"
    t.datetime "last_rotated_at"
    t.datetime "revoked_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_by_id"], name: "index_credential_store_credentials_on_created_by_id"
    t.index ["expires_at"], name: "index_credential_store_credentials_on_expires_at"
    t.index ["owner_user_id"], name: "index_credential_store_credentials_on_owner_user_id"
    t.index ["revoked_at"], name: "index_credential_store_credentials_on_revoked_at"
    t.index ["scope_type", "scope_id", "credential_type"], name: "idx_credential_store_credentials_scope_type"
  end

  create_table "data_invariants_action_grants", force: :cascade do |t|
    t.bigint "user_id", null: false
    t.integer "target_id", null: false
    t.string "action", limit: 32, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["target_id"], name: "index_data_invariants_action_grants_on_target_id"
    t.index ["user_id", "action", "target_id"], name: "idx_on_user_id_action_target_id_7ec67bb50e", unique: true
  end

  create_table "data_invariants_checks", force: :cascade do |t|
    t.integer "rule_id", null: false
    t.integer "rule_version_id", null: false
    t.integer "target_id", null: false
    t.bigint "user_id"
    t.string "trigger_kind", null: false
    t.string "state", default: "queued", null: false
    t.datetime "scheduled_at", null: false
    t.datetime "started_at"
    t.datetime "finished_at"
    t.datetime "server_time"
    t.json "cursor_lower"
    t.json "cursor_upper"
    t.json "observations"
    t.json "failure"
    t.integer "pages_completed", default: 0, null: false
    t.integer "rows_processed", default: 0, null: false
    t.bigint "bytes_processed", default: 0, null: false
    t.integer "violation_count", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.json "page_checkpoint"
    t.json "runtime_usage"
    t.datetime "first_started_at"
    t.index ["rule_id", "trigger_kind", "id"], name: "idx_on_rule_id_trigger_kind_id_a3525f0d05"
    t.index ["rule_version_id"], name: "index_data_invariants_checks_on_rule_version_id"
    t.index ["state", "updated_at"], name: "index_data_invariants_checks_on_state_and_updated_at"
    t.index ["target_id", "first_started_at"], name: "index_data_invariants_checks_on_target_id_and_first_started_at"
    t.index ["target_id", "state"], name: "index_data_invariants_checks_on_target_id_and_state"
    t.index ["updated_at"], name: "index_data_invariants_checks_on_updated_at"
  end

  create_table "data_invariants_filings", force: :cascade do |t|
    t.bigint "target_id", null: false
    t.bigint "rule_id", null: false
    t.string "group_key", limit: 64, null: false
    t.string "requested_outcome", limit: 32, null: false
    t.bigint "job_id", null: false
    t.integer "active_slot", default: 1
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["job_id"], name: "index_data_invariants_filings_on_job_id", unique: true
    t.index ["target_id", "rule_id", "group_key", "requested_outcome", "active_slot"], name: "unique_active_invariant_filing", unique: true
    t.check_constraint "(completed_at IS NULL AND active_slot IS NOT NULL AND active_slot = 1) OR (completed_at IS NOT NULL AND active_slot IS NULL)", name: "data_invariants_filing_slot"
  end

  create_table "data_invariants_job_links", force: :cascade do |t|
    t.integer "violation_id", null: false
    t.bigint "job_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.text "instructions", limit: 1048576
    t.index ["job_id"], name: "index_data_invariants_job_links_on_job_id"
    t.index ["violation_id", "job_id"], name: "index_data_invariants_job_links_on_violation_id_and_job_id", unique: true
  end

  create_table "data_invariants_occurrences", force: :cascade do |t|
    t.integer "violation_id", null: false
    t.integer "check_id", null: false
    t.string "fingerprint", limit: 64, null: false
    t.datetime "detected_at", null: false
    t.json "evidence", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["check_id", "fingerprint"], name: "index_data_invariants_occurrences_on_check_id_and_fingerprint", unique: true
    t.index ["violation_id"], name: "index_data_invariants_occurrences_on_violation_id"
  end

  create_table "data_invariants_rule_versions", force: :cascade do |t|
    t.integer "rule_id", null: false
    t.integer "number", null: false
    t.text "sql", null: false
    t.json "evaluation", null: false
    t.datetime "created_at", null: false
    t.index ["rule_id", "number"], name: "index_data_invariants_rule_versions_on_rule_id_and_number", unique: true
    t.check_constraint "number > 0 AND length(trim(\"sql\")) > 0", name: "data_invariants_version_definition"
  end

  create_table "data_invariants_rules", force: :cascade do |t|
    t.integer "target_id", null: false
    t.string "name", limit: 120, null: false
    t.boolean "enabled", default: false, null: false
    t.string "severity", default: "warning", null: false
    t.integer "interval_seconds", default: 3600, null: false
    t.integer "timeout_ms", default: 5000, null: false
    t.integer "max_rows", default: 100, null: false
    t.integer "max_bytes", default: 65536, null: false
    t.json "evidence_columns", null: false
    t.string "job_policy"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.json "invalid_reason"
    t.json "pending_cursor"
    t.bigint "active_version_id"
    t.string "job_mode", default: "disabled", null: false
    t.text "job_settings", limit: 1048576
    t.bigint "job_policy_user_id"
    t.bigint "pending_filing_check_id"
    t.index ["target_id", "name"], name: "index_data_invariants_rules_on_target_id_and_name", unique: true
    t.check_constraint "interval_seconds > 0 AND timeout_ms > 0 AND max_rows > 0 AND max_bytes > 0", name: "data_invariants_rule_limits"
    t.check_constraint "job_policy IN ('root_cause', 'remediation')", name: "data_invariants_rule_job_policy"
    t.check_constraint "severity IN ('info', 'warning', 'critical')", name: "data_invariants_rule_severity"
  end

  create_table "data_invariants_targets", force: :cascade do |t|
    t.string "name", limit: 120, null: false
    t.string "adapter", null: false
    t.bigint "credential_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "max_concurrent_checks", default: 1, null: false
    t.integer "max_pending_checks", default: 20, null: false
    t.json "runtime_limits"
    t.bigint "replica_credential_id"
    t.bigint "connection_id"
    t.bigint "replica_connection_id"
    t.index ["name"], name: "index_data_invariants_targets_on_name", unique: true
    t.check_constraint "(adapter = 'syrus' AND credential_id IS NULL) OR (adapter IN ('mysql', 'postgresql') AND credential_id IS NOT NULL AND credential_id > 0)", name: "data_invariants_target_connection"
  end

  create_table "data_invariants_view_grants", force: :cascade do |t|
    t.bigint "user_id", null: false
    t.integer "rule_id", null: false
    t.string "resource", limit: 32, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["rule_id"], name: "index_data_invariants_view_grants_on_rule_id"
    t.index ["user_id", "resource", "rule_id"], name: "idx_on_user_id_resource_rule_id_4c77707099", unique: true
  end

  create_table "data_invariants_violations", force: :cascade do |t|
    t.integer "target_id", null: false
    t.integer "rule_id", null: false
    t.integer "identity_generation", null: false
    t.string "fingerprint", limit: 64, null: false
    t.text "identity_values", limit: 67108864, null: false
    t.datetime "first_detected_at", null: false
    t.datetime "last_detected_at", null: false
    t.bigint "detection_count", null: false
    t.json "current_evidence", null: false
    t.string "disposition"
    t.text "disposition_reason"
    t.datetime "disposition_at"
    t.datetime "resolved_at"
    t.text "resolution_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "open_slot", default: 1
    t.bigint "resolution_check_id"
    t.index ["fingerprint", "open_slot"], name: "index_data_invariants_violations_on_fingerprint_and_open_slot", unique: true
    t.index ["rule_id"], name: "index_data_invariants_violations_on_rule_id"
    t.index ["target_id"], name: "index_data_invariants_violations_on_target_id"
    t.check_constraint "(resolved_at IS NULL AND open_slot IS NOT NULL AND open_slot = 1) OR (resolved_at IS NOT NULL AND open_slot IS NULL)", name: "data_invariants_episode_slot"
  end

  create_table "design_doc_agent_runs", force: :cascade do |t|
    t.integer "design_doc_id", null: false
    t.integer "design_doc_thread_id", null: false
    t.bigint "triggering_comment_id", null: false
    t.bigint "requested_by_user_id", null: false
    t.bigint "base_version_id"
    t.string "agent_provider", null: false
    t.string "status", default: "queued", null: false
    t.datetime "started_at"
    t.datetime "finished_at"
    t.text "result_summary"
    t.text "error_message"
    t.json "context_snapshot"
    t.json "output_payload"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["base_version_id"], name: "index_design_doc_agent_runs_on_base_version_id"
    t.index ["design_doc_id"], name: "index_design_doc_agent_runs_on_design_doc_id"
    t.index ["design_doc_thread_id", "status"], name: "index_design_doc_agent_runs_on_thread_and_status"
    t.index ["design_doc_thread_id"], name: "index_design_doc_agent_runs_on_design_doc_thread_id"
    t.index ["requested_by_user_id"], name: "index_design_doc_agent_runs_on_requested_by_user_id"
    t.index ["triggering_comment_id"], name: "index_design_doc_agent_runs_on_triggering_comment", unique: true
  end

  create_table "design_doc_anchors", force: :cascade do |t|
    t.integer "design_doc_id", null: false
    t.string "anchor_key", null: false
    t.integer "design_doc_version_id"
    t.integer "start_offset", null: false
    t.integer "end_offset", null: false
    t.text "selected_markdown"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "marker_id", null: false
    t.string "anchor_kind", default: "range", null: false
    t.string "status", default: "active", null: false
    t.text "selected_text"
    t.text "prefix_context"
    t.text "suffix_context"
    t.integer "last_known_start_offset"
    t.integer "last_known_end_offset"
    t.bigint "stale_as_of_version_id"
    t.index ["design_doc_id", "anchor_key"], name: "index_design_doc_anchors_on_doc_and_key", unique: true
    t.index ["design_doc_id", "marker_id"], name: "index_design_doc_anchors_on_doc_and_marker_id", unique: true
    t.index ["design_doc_id"], name: "index_design_doc_anchors_on_design_doc_id"
    t.index ["design_doc_version_id"], name: "index_design_doc_anchors_on_design_doc_version_id"
    t.index ["stale_as_of_version_id"], name: "index_design_doc_anchors_on_stale_as_of_version_id"
  end

  create_table "design_doc_collaborators", force: :cascade do |t|
    t.integer "design_doc_id", null: false
    t.integer "user_id", null: false
    t.string "role", default: "editor", null: false
    t.integer "added_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["added_by_user_id"], name: "index_design_doc_collaborators_on_added_by_user_id"
    t.index ["design_doc_id", "user_id"], name: "index_design_doc_collaborators_on_doc_and_user", unique: true
    t.index ["design_doc_id"], name: "index_design_doc_collaborators_on_design_doc_id"
    t.index ["user_id"], name: "index_design_doc_collaborators_on_user_id"
  end

  create_table "design_doc_comments", force: :cascade do |t|
    t.integer "design_doc_thread_id", null: false
    t.integer "author_user_id"
    t.string "author_kind", null: false
    t.text "body", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "design_doc_agent_run_id"
    t.index ["author_user_id"], name: "index_design_doc_comments_on_author_user_id"
    t.index ["design_doc_agent_run_id"], name: "index_design_doc_comments_on_design_doc_agent_run_id"
    t.index ["design_doc_thread_id", "created_at"], name: "index_design_doc_comments_on_thread_and_created_at"
    t.index ["design_doc_thread_id"], name: "index_design_doc_comments_on_design_doc_thread_id"
  end

  create_table "design_doc_repositories", force: :cascade do |t|
    t.integer "design_doc_id", null: false
    t.integer "repository_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["design_doc_id", "repository_id"], name: "index_design_doc_repositories_on_doc_and_repository", unique: true
    t.index ["design_doc_id"], name: "index_design_doc_repositories_on_design_doc_id"
    t.index ["repository_id"], name: "index_design_doc_repositories_on_repository_id"
  end

  create_table "design_doc_suggestions", force: :cascade do |t|
    t.integer "design_doc_id", null: false
    t.integer "design_doc_anchor_id", null: false
    t.integer "design_doc_thread_id"
    t.integer "suggested_by_user_id"
    t.string "suggested_by_kind", null: false
    t.string "state", default: "pending", null: false
    t.text "original_markdown", null: false
    t.text "suggested_markdown", null: false
    t.text "change_summary"
    t.datetime "reviewed_at"
    t.integer "reviewed_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.text "proposed_markdown", null: false
    t.string "change_type", default: "replace", null: false
    t.integer "base_version_id"
    t.json "provenance"
    t.text "conflict_reason"
    t.bigint "design_doc_agent_run_id"
    t.string "render_mode", default: "inline", null: false
    t.index ["base_version_id"], name: "index_design_doc_suggestions_on_base_version_id"
    t.index ["design_doc_agent_run_id"], name: "index_design_doc_suggestions_on_design_doc_agent_run_id"
    t.index ["design_doc_anchor_id", "state"], name: "index_design_doc_suggestions_on_anchor_and_state"
    t.index ["design_doc_anchor_id"], name: "index_design_doc_suggestions_on_design_doc_anchor_id"
    t.index ["design_doc_id", "state"], name: "index_design_doc_suggestions_on_doc_and_state"
    t.index ["design_doc_id"], name: "index_design_doc_suggestions_on_design_doc_id"
    t.index ["design_doc_thread_id"], name: "index_design_doc_suggestions_on_design_doc_thread_id"
    t.index ["reviewed_by_user_id"], name: "index_design_doc_suggestions_on_reviewed_by_user_id"
    t.index ["suggested_by_user_id"], name: "index_design_doc_suggestions_on_suggested_by_user_id"
  end

  create_table "design_doc_threads", force: :cascade do |t|
    t.integer "design_doc_id", null: false
    t.integer "design_doc_anchor_id", null: false
    t.integer "opened_by_user_id"
    t.string "state", default: "open", null: false
    t.datetime "resolved_at"
    t.integer "resolved_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["design_doc_anchor_id"], name: "index_design_doc_threads_on_design_doc_anchor_id"
    t.index ["design_doc_id", "state"], name: "index_design_doc_threads_on_doc_and_state"
    t.index ["design_doc_id"], name: "index_design_doc_threads_on_design_doc_id"
    t.index ["opened_by_user_id"], name: "index_design_doc_threads_on_opened_by_user_id"
    t.index ["resolved_by_user_id"], name: "index_design_doc_threads_on_resolved_by_user_id"
  end

  create_table "design_doc_versions", force: :cascade do |t|
    t.integer "design_doc_id", null: false
    t.text "markdown", null: false
    t.integer "version_number", null: false
    t.integer "actor_user_id"
    t.string "actor_kind", null: false
    t.string "provenance_type"
    t.integer "provenance_id"
    t.text "change_summary"
    t.json "metadata"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["actor_user_id"], name: "index_design_doc_versions_on_actor_user_id"
    t.index ["design_doc_id", "version_number"], name: "index_design_doc_versions_on_doc_and_number", unique: true
    t.index ["design_doc_id"], name: "index_design_doc_versions_on_design_doc_id"
    t.index ["provenance_type", "provenance_id"], name: "index_design_doc_versions_on_provenance"
  end

  create_table "design_docs", force: :cascade do |t|
    t.string "title", null: false
    t.text "markdown", null: false
    t.integer "owner_user_id", null: false
    t.string "visibility", default: "private", null: false
    t.string "state", default: "draft", null: false
    t.integer "origin_chat_session_id"
    t.integer "current_version_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["current_version_id"], name: "index_design_docs_on_current_version_id"
    t.index ["origin_chat_session_id"], name: "index_design_docs_on_origin_chat_session_id"
    t.index ["owner_user_id"], name: "index_design_docs_on_owner_user_id"
    t.index ["visibility", "state"], name: "index_design_docs_on_visibility_and_state"
  end

  create_table "diff_review_comments", force: :cascade do |t|
    t.integer "job_id", null: false
    t.integer "user_id", null: false
    t.integer "workflow_id"
    t.integer "run_id"
    t.string "surface", default: "job_diff", null: false
    t.string "base_ref"
    t.string "head_ref"
    t.string "path"
    t.string "side"
    t.integer "old_line"
    t.integer "new_line"
    t.text "diff_hunk"
    t.json "context", null: false
    t.text "body", null: false
    t.string "state", default: "draft", null: false
    t.datetime "submitted_at"
    t.datetime "resolved_at"
    t.datetime "superseded_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "anchor_kind", default: "line", null: false
    t.integer "parent_id"
    t.integer "diff_review_version_id", null: false
    t.index ["diff_review_version_id"], name: "index_diff_review_comments_on_diff_review_version_id"
    t.index ["job_id", "diff_review_version_id", "surface", "path", "state", "id"], name: "idx_diff_review_comments_version_surface_path_state"
    t.index ["job_id", "path", "side", "old_line", "new_line"], name: "idx_diff_review_comments_line_anchor"
    t.index ["job_id", "surface", "path", "state", "id"], name: "idx_diff_review_comments_job_surface_path_state"
    t.index ["job_id"], name: "index_diff_review_comments_on_job_id"
    t.index ["parent_id"], name: "index_diff_review_comments_on_parent_id"
    t.index ["run_id"], name: "index_diff_review_comments_on_run_id"
    t.index ["user_id"], name: "index_diff_review_comments_on_user_id"
    t.index ["workflow_id"], name: "index_diff_review_comments_on_workflow_id"
  end

  create_table "diff_review_versions", force: :cascade do |t|
    t.integer "job_id", null: false
    t.integer "workflow_id"
    t.integer "run_id"
    t.integer "version_index", null: false
    t.string "base_sha", null: false
    t.string "head_sha", null: false
    t.string "base_ref"
    t.string "head_ref"
    t.string "source_key", null: false
    t.string "trigger_kind"
    t.string "label"
    t.string "reason"
    t.boolean "truncated", default: false, null: false
    t.json "files_snapshot", null: false
    t.json "metadata", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["job_id", "base_sha", "head_sha", "source_key"], name: "idx_diff_review_versions_identity", unique: true
    t.index ["job_id", "created_at", "id"], name: "index_diff_review_versions_on_job_id_and_created_at_and_id"
    t.index ["job_id", "reason", "version_index", "id"], name: "idx_diff_review_versions_job_reason_latest"
    t.index ["job_id", "version_index"], name: "index_diff_review_versions_on_job_id_and_version_index", unique: true
    t.index ["run_id"], name: "index_diff_review_versions_on_run_id"
    t.index ["workflow_id"], name: "index_diff_review_versions_on_workflow_id"
  end

  create_table "documents", force: :cascade do |t|
    t.integer "attachable_id", null: false
    t.string "attachable_type", null: false
    t.bigint "byte_size"
    t.text "content_cache", limit: 65536
    t.string "content_type"
    t.datetime "created_at", null: false
    t.string "filename"
    t.string "kind", default: "file", null: false
    t.string "source_url"
    t.string "title", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.index ["attachable_type", "attachable_id", "created_at"], name: "index_documents_on_attachable_and_created_at"
    t.index ["attachable_type", "attachable_id", "source_url"], name: "index_documents_on_attachable_and_source_url", unique: true
    t.index ["user_id"], name: "index_documents_on_user_id"
  end

  create_table "epic_dependencies", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.integer "depends_on_epic_id"
    t.boolean "derived", default: false, null: false
    t.integer "epic_id", null: false
    t.datetime "updated_at", null: false
    t.integer "depends_on_job_id"
    t.bigint "unresolved_chat_proposal_id"
    t.string "satisfaction_mode", default: "success", null: false
    t.string "required_deployment_stage_name"
    t.index ["depends_on_epic_id"], name: "index_epic_dependencies_on_depends_on_epic_id"
    t.index ["depends_on_job_id"], name: "index_epic_dependencies_on_depends_on_job_id"
    t.index ["epic_id", "depends_on_epic_id", "derived"], name: "index_epic_deps_on_epic_and_depends_on_and_derived", unique: true
    t.index ["epic_id", "depends_on_epic_id", "id"], name: "idx_epic_dependencies_epic_epic_id"
    t.index ["epic_id", "depends_on_job_id", "id"], name: "idx_epic_dependencies_epic_job_id"
    t.index ["epic_id", "unresolved_chat_proposal_id"], name: "index_epic_deps_on_epic_and_unresolved_proposal", unique: true, where: "depends_on_epic_id IS NULL AND depends_on_job_id IS NULL AND unresolved_chat_proposal_id IS NOT NULL"
    t.index ["epic_id"], name: "index_epic_dependencies_on_epic_id"
    t.index ["unresolved_chat_proposal_id"], name: "index_epic_dependencies_on_unresolved_chat_proposal_id"
  end

  create_table "epic_versions", force: :cascade do |t|
    t.integer "epic_id", null: false
    t.integer "user_id"
    t.text "title_before"
    t.text "title_after"
    t.text "description_before"
    t.text "description_after"
    t.datetime "created_at", null: false
    t.index ["epic_id"], name: "index_epic_versions_on_epic_id"
    t.index ["user_id"], name: "index_epic_versions_on_user_id"
  end

  create_table "epics", force: :cascade do |t|
    t.datetime "archived_at"
    t.string "auto_approve_mode", default: "never", null: false
    t.datetime "claimed_at"
    t.datetime "created_at", null: false
    t.text "description"
    t.datetime "done_at"
    t.string "github_issue_url"
    t.integer "number", null: false
    t.integer "owner_id"
    t.integer "owner_user_id"
    t.json "pending_epic_dependency_refs", null: false
    t.integer "repository_id", null: false
    t.string "state", default: "backlog", null: false
    t.string "title", null: false
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.string "slug"
    t.string "epic_dependency_policy", default: "linear", null: false
    t.integer "chat_goal_id"
    t.json "goal_prompt_snapshot"
    t.string "origin", default: "operator", null: false
    t.string "proposer_type"
    t.integer "proposer_id"
    t.index ["chat_goal_id", "created_at"], name: "index_epics_on_chat_goal_id_and_created_at"
    t.index ["chat_goal_id"], name: "index_epics_on_chat_goal_id"
    t.index ["claimed_at"], name: "index_epics_on_claimed_at"
    t.index ["number"], name: "index_epics_on_number", unique: true
    t.index ["origin"], name: "index_epics_on_origin"
    t.index ["owner_id"], name: "index_epics_on_owner_id"
    t.index ["owner_user_id"], name: "index_epics_on_owner_user_id"
    t.index ["proposer_type", "proposer_id"], name: "index_epics_on_proposer"
    t.index ["repository_id"], name: "index_epics_on_repository_id"
    t.index ["slug"], name: "index_epics_on_slug", unique: true
    t.index ["user_id", "state"], name: "index_epics_on_user_id_and_state"
    t.index ["user_id"], name: "index_epics_on_user_id"
  end

  create_table "features", force: :cascade do |t|
    t.string "slug", null: false
    t.string "category", null: false
    t.string "name", null: false
    t.text "description"
    t.boolean "default_enabled", default: false, null: false
    t.boolean "enabled", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "experimental", default: false, null: false
    t.index ["slug"], name: "index_features_on_slug", unique: true
  end

  create_table "filter_usages", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.json "filter_node", null: false
    t.string "fingerprint", null: false
    t.string "label", null: false
    t.datetime "last_used_at", null: false
    t.string "subject", null: false
    t.string "surface", null: false
    t.datetime "updated_at", null: false
    t.integer "use_count", default: 0, null: false
    t.integer "user_id", null: false
    t.index ["user_id", "surface", "subject", "fingerprint"], name: "index_filter_usages_on_user_surface_subject_fingerprint", unique: true
    t.index ["user_id", "surface", "subject", "last_used_at"], name: "index_filter_usages_on_user_surface_subject_recent"
    t.index ["user_id"], name: "index_filter_usages_on_user_id"
  end

  create_table "github_api_usage_rollups", force: :cascade do |t|
    t.datetime "bucket_started_at", null: false
    t.string "auth_source", limit: 32, null: false
    t.string "credential_key", limit: 64, null: false
    t.integer "installation_id"
    t.integer "user_id"
    t.integer "repository_id"
    t.string "repository_key", limit: 96, null: false
    t.string "repo_slug"
    t.string "operation", limit: 96, null: false
    t.string "resource", limit: 32, null: false
    t.integer "request_count", default: 0, null: false
    t.integer "rate_limited_count", default: 0, null: false
    t.integer "last_status"
    t.integer "last_remaining"
    t.integer "last_limit"
    t.datetime "last_reset_at"
    t.datetime "last_seen_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["bucket_started_at", "auth_source", "credential_key", "repository_key", "operation", "resource"], name: "idx_github_api_usage_rollups_unique_bucket", unique: true
    t.index ["installation_id"], name: "index_github_api_usage_rollups_on_installation_id"
    t.index ["repository_id"], name: "index_github_api_usage_rollups_on_repository_id"
    t.index ["user_id"], name: "index_github_api_usage_rollups_on_user_id"
  end

  create_table "github_auth_fallback_diagnostics", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.integer "installation_id"
    t.integer "run_id"
    t.bigint "github_installation_id"
    t.string "operation_type", null: false
    t.string "error_class", null: false
    t.integer "error_status"
    t.text "error_message"
    t.boolean "refresh_attempted", default: false, null: false
    t.boolean "refresh_succeeded", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["installation_id", "created_at"], name: "index_github_auth_fallbacks_on_installation_and_created_at"
    t.index ["installation_id"], name: "index_github_auth_fallback_diagnostics_on_installation_id"
    t.index ["repository_id", "created_at"], name: "index_github_auth_fallbacks_on_repository_and_created_at"
    t.index ["repository_id"], name: "index_github_auth_fallback_diagnostics_on_repository_id"
    t.index ["run_id"], name: "index_github_auth_fallback_diagnostics_on_run_id"
  end

  create_table "github_collaborator_discrepancies", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.string "github_login", null: false
    t.string "github_permission", null: false
    t.datetime "checked_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["repository_id", "github_login"], name: "index_github_collab_discrepancies_on_repo_id_and_login", unique: true
    t.index ["repository_id"], name: "index_github_collaborator_discrepancies_on_repository_id"
  end

  create_table "github_source_issues", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.bigint "github_id", null: false
    t.integer "number", null: false
    t.string "title", null: false
    t.text "body"
    t.string "state", null: false
    t.string "html_url", null: false
    t.string "author_login"
    t.json "labels", null: false
    t.datetime "github_created_at"
    t.datetime "github_updated_at"
    t.datetime "synced_at"
    t.json "linked_open_pr"
    t.datetime "linked_open_pr_checked_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["repository_id", "github_id"], name: "index_github_source_issues_on_repository_id_and_github_id", unique: true
    t.index ["repository_id", "number"], name: "index_github_source_issues_on_repository_id_and_number", unique: true
    t.index ["repository_id", "state"], name: "index_github_source_issues_on_repository_id_and_state"
    t.index ["repository_id"], name: "index_github_source_issues_on_repository_id"
  end

  create_table "grader_conclusions", force: :cascade do |t|
    t.bigint "repository_id", null: false
    t.bigint "job_id"
    t.bigint "workflow_id"
    t.bigint "step_id"
    t.bigint "run_id"
    t.string "commit_sha", limit: 64, null: false
    t.string "grader_fingerprint", limit: 64, null: false
    t.string "grader_name", limit: 128, null: false
    t.boolean "required"
    t.string "status", limit: 32, null: false
    t.integer "exit_code"
    t.float "duration_s"
    t.boolean "timed_out", default: false, null: false
    t.string "log_path", limit: 1024
    t.bigint "log_bytes"
    t.datetime "checked_at", null: false
    t.json "metadata"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["repository_id", "commit_sha", "grader_fingerprint", "status"], name: "idx_grader_conclusions_success_lookup"
    t.index ["repository_id", "grader_name", "status", "created_at"], name: "idx_grader_conclusions_history_lookup"
    t.index ["run_id"], name: "index_grader_conclusions_on_run_id"
    t.index ["workflow_id"], name: "index_grader_conclusions_on_workflow_id"
  end

  create_table "handles", force: :cascade do |t|
    t.string "handle", null: false, collation: "NOCASE"
    t.string "owner_type"
    t.bigint "owner_id"
    t.datetime "created_at", null: false
    t.index ["handle"], name: "index_handles_on_handle", unique: true
    t.index ["owner_type", "owner_id"], name: "index_handles_on_owner_type_and_owner_id", unique: true
  end

  create_table "incident_chat_links", force: :cascade do |t|
    t.integer "incident_id", null: false
    t.bigint "group_id", null: false
    t.string "actor_kind", null: false
    t.bigint "user_id", null: false
    t.bigint "chat_session_id"
    t.bigint "run_id"
    t.bigint "coworker_id"
    t.string "request_key", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["group_id"], name: "index_incident_chat_links_on_group_id"
    t.index ["incident_id"], name: "index_incident_chat_links_on_incident_id", unique: true
  end

  create_table "incident_coworker_responders", force: :cascade do |t|
    t.integer "incident_id", null: false
    t.bigint "user_id", null: false
    t.bigint "coworker_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["incident_id", "coworker_id"], name: "idx_on_incident_id_coworker_id_1dccf01017", unique: true
  end

  create_table "incident_decision_events", force: :cascade do |t|
    t.integer "decision_request_id", null: false
    t.boolean "terminal", null: false
    t.string "outcome", null: false
    t.string "actor_kind", null: false
    t.bigint "user_id", null: false
    t.bigint "run_id"
    t.text "reason"
    t.bigint "result_incident_id"
    t.datetime "created_at", null: false
    t.bigint "chat_session_id"
    t.bigint "coworker_id"
    t.index ["decision_request_id", "terminal"], name: "idx_on_decision_request_id_terminal_248aad8a7f", unique: true
    t.index ["result_incident_id"], name: "index_incident_decision_events_on_result_incident_id"
  end

  create_table "incident_decision_requests", force: :cascade do |t|
    t.integer "incident_id"
    t.string "action", null: false
    t.string "idempotency_key", null: false
    t.string "revision", null: false
    t.json "proposal", null: false
    t.json "audience_preview"
    t.text "rationale", null: false
    t.text "evidence", null: false
    t.datetime "created_at", null: false
    t.bigint "replaces_id"
    t.index ["idempotency_key"], name: "index_incident_decision_requests_on_idempotency_key", unique: true
    t.index ["incident_id"], name: "index_incident_decision_requests_on_incident_id"
    t.index ["replaces_id"], name: "index_incident_decision_requests_on_replaces_id", unique: true
  end

  create_table "incident_follow_ups", force: :cascade do |t|
    t.integer "incident_id", null: false
    t.integer "work_link_id"
    t.integer "chat_proposal_id"
    t.bigint "repository_id"
    t.bigint "owner_user_id"
    t.date "due_on"
    t.string "disposition"
    t.text "rationale"
    t.json "author", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_proposal_id"], name: "index_incident_follow_ups_on_chat_proposal_id", unique: true
    t.index ["incident_id"], name: "index_incident_follow_ups_on_incident_id"
    t.index ["work_link_id"], name: "index_incident_follow_ups_on_work_link_id", unique: true
  end

  create_table "incident_graph_snapshots", force: :cascade do |t|
    t.integer "timeline_entry_id", null: false
    t.integer "version", null: false
    t.json "snapshot", null: false
    t.datetime "created_at", null: false
    t.index ["timeline_entry_id", "version"], name: "incident_graph_version", unique: true
    t.index ["timeline_entry_id"], name: "index_incident_graph_snapshots_on_timeline_entry_id"
  end

  create_table "incident_media", force: :cascade do |t|
    t.integer "timeline_entry_id", null: false
    t.string "upload_key", null: false
    t.string "fingerprint"
    t.index ["timeline_entry_id"], name: "index_incident_media_on_timeline_entry_id", unique: true
    t.index ["upload_key"], name: "index_incident_media_on_upload_key", unique: true
  end

  create_table "incident_mentions", force: :cascade do |t|
    t.integer "timeline_entry_id", null: false
    t.bigint "user_id", null: false
    t.datetime "created_at", null: false
    t.index ["timeline_entry_id"], name: "index_incident_mentions_on_timeline_entry_id"
    t.index ["user_id", "timeline_entry_id"], name: "index_incident_mentions_on_user_id_and_timeline_entry_id", unique: true
  end

  create_table "incident_notices", force: :cascade do |t|
    t.bigint "incident_id", null: false
    t.bigint "actor_id", null: false
    t.bigint "decision_request_id"
    t.bigint "mention_id"
    t.bigint "follow_up_id"
    t.string "batch_id", limit: 36
    t.string "topic", null: false
    t.boolean "milestone", default: false, null: false
    t.datetime "created_at", null: false
    t.index ["incident_id"], name: "index_incident_notices_on_incident_id"
  end

  create_table "incident_participation_events", force: :cascade do |t|
    t.integer "incident_id", null: false
    t.string "operation", null: false
    t.bigint "user_id", null: false
    t.string "actor_kind", null: false
    t.bigint "coworker_id"
    t.bigint "chat_session_id"
    t.bigint "run_id"
    t.string "previous_lead"
    t.string "target"
    t.text "reason"
    t.datetime "created_at", null: false
    t.index ["incident_id"], name: "index_incident_participation_events_on_incident_id"
  end

  create_table "incident_preferences", force: :cascade do |t|
    t.bigint "user_id", null: false
    t.json "repository_ids", null: false
    t.json "levels", null: false
    t.json "channels", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["user_id"], name: "index_incident_preferences_on_user_id", unique: true
  end

  create_table "incident_reminder_receipts", force: :cascade do |t|
    t.string "identity", limit: 191, null: false
    t.datetime "created_at", null: false
    t.index ["identity"], name: "index_incident_reminder_receipts_on_identity", unique: true
  end

  create_table "incident_repositories", force: :cascade do |t|
    t.integer "incident_id", null: false
    t.integer "repository_id", null: false
    t.index ["incident_id", "repository_id"], name: "index_incident_repositories_on_incident_id_and_repository_id", unique: true
    t.index ["repository_id"], name: "index_incident_repositories_on_repository_id"
  end

  create_table "incident_responders", force: :cascade do |t|
    t.integer "incident_id", null: false
    t.bigint "user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["incident_id", "user_id"], name: "index_incident_responders_on_incident_id_and_user_id", unique: true
  end

  create_table "incident_slugs", force: :cascade do |t|
    t.integer "incident_id", null: false
    t.string "slug", limit: 120, null: false
    t.index ["incident_id"], name: "index_incident_slugs_on_incident_id"
    t.index ["slug"], name: "index_incident_slugs_on_slug", unique: true
  end

  create_table "incident_subscriptions", force: :cascade do |t|
    t.integer "incident_id", null: false
    t.bigint "user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["incident_id", "user_id"], name: "index_incident_subscriptions_on_incident_id_and_user_id", unique: true
  end

  create_table "incident_timeline_changes", force: :cascade do |t|
    t.integer "timeline_entry_id", null: false
    t.bigint "user_id", null: false
    t.string "actor_kind", null: false
    t.bigint "coworker_id"
    t.bigint "chat_session_id"
    t.bigint "run_id"
    t.string "operation", null: false
    t.text "previous_body"
    t.string "reason"
    t.datetime "created_at", null: false
    t.index ["timeline_entry_id"], name: "index_incident_timeline_changes_on_timeline_entry_id"
  end

  create_table "incident_timeline_entries", force: :cascade do |t|
    t.integer "incident_id", null: false
    t.bigint "parent_id"
    t.bigint "user_id", null: false
    t.string "actor_kind", null: false
    t.bigint "coworker_id"
    t.bigint "chat_session_id"
    t.bigint "run_id"
    t.text "body"
    t.datetime "occurred_at", null: false
    t.datetime "created_at", null: false
    t.boolean "event", default: false, null: false
    t.boolean "highlighted", default: false, null: false
    t.boolean "suggested", default: false, null: false
    t.integer "lock_version", default: 0, null: false
    t.string "promotion_revision"
    t.bigint "graph_root_id"
    t.json "graph_revision"
    t.string "graph_request", limit: 64
    t.index ["graph_request"], name: "index_incident_timeline_entries_on_graph_request", unique: true
    t.index ["graph_root_id"], name: "index_incident_timeline_entries_on_graph_root_id"
    t.index ["incident_id", "occurred_at", "id"], name: "idx_on_incident_id_occurred_at_id_c918f8d12f"
    t.index ["incident_id", "parent_id", "id"], name: "idx_on_incident_id_parent_id_id_61f825b219"
    t.index ["promotion_revision"], name: "index_incident_timeline_entries_on_promotion_revision", unique: true
  end

  create_table "incident_work_links", force: :cascade do |t|
    t.integer "incident_id", null: false
    t.string "target_type", null: false
    t.text "target_ref", null: false
    t.string "target_key", null: false
    t.string "relationship", null: false
    t.string "certainty"
    t.text "rationale"
    t.boolean "show_recovery", default: false, null: false
    t.json "author", null: false
    t.json "removed_by"
    t.datetime "removed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["incident_id"], name: "index_incident_work_links_on_incident_id"
    t.index ["target_type", "target_key", "removed_at"], name: "idx_incident_work_backlinks"
  end

  create_table "incidents", force: :cascade do |t|
    t.string "title", null: false
    t.string "slug", limit: 120, null: false
    t.string "level", null: false
    t.text "impact"
    t.text "objective"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "lead_user_id"
    t.json "intake"
    t.bigint "lead_coworker_id"
    t.text "navigation_title"
    t.bigint "merged_into_id"
    t.index ["merged_into_id"], name: "index_incidents_on_merged_into_id"
  end

  create_table "input_sources", force: :cascade do |t|
    t.string "type", null: false
    t.integer "repository_id", null: false
    t.integer "user_id", null: false
    t.boolean "polling_enabled", default: true, null: false
    t.json "config", null: false
    t.text "credentials"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["repository_id", "type"], name: "index_input_sources_on_repository_and_type", unique: true
    t.index ["repository_id"], name: "index_input_sources_on_repository_id"
    t.index ["user_id"], name: "index_input_sources_on_user_id"
  end

  create_table "installations", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "account_login", null: false, collation: "NOCASE"
    t.string "account_type", null: false
    t.text "cached_token"
    t.datetime "cached_token_expires_at"
    t.datetime "created_at", null: false
    t.bigint "github_installation_id", null: false
    t.datetime "installed_at", null: false
    t.datetime "removed_at"
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.datetime "gh_api_blocked_at"
    t.text "gh_api_blocked_reason"
    t.integer "gh_rate_limit_remaining"
    t.integer "gh_rate_limit_limit"
    t.datetime "gh_rate_limit_reset_at"
    t.string "gh_rate_limit_resource", limit: 32
    t.datetime "gh_rate_limit_observed_at"
    t.string "repository_selection", default: "all", null: false
    t.json "selected_repository_ids"
    t.index ["github_installation_id"], name: "index_installations_on_github_installation_id", unique: true
    t.index ["user_id"], name: "index_installations_on_user_id"
  end

  create_table "instance_locks", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "name", limit: 100, null: false
    t.datetime "updated_at", null: false
    t.index ["name"], name: "index_instance_locks_on_name", unique: true
  end

  create_table "instance_versions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "finished_at"
    t.string "hostname", null: false
    t.datetime "last_heartbeat_at"
    t.string "outcome"
    t.string "role", null: false
    t.datetime "started_at", null: false
    t.datetime "updated_at", null: false
    t.string "version", null: false
    t.integer "data_root_used_percent"
    t.bigint "data_root_available_bytes"
    t.bigint "data_root_total_bytes"
    t.string "data_root_path"
    t.json "capabilities"
    t.json "capability_diagnostics"
    t.json "desired_version"
    t.json "macos_updater_status"
    t.integer "plugin_set_revision"
    t.string "plugin_set_digest"
    t.json "plugin_set_details"
    t.index ["finished_at"], name: "index_instance_versions_on_finished_at"
    t.index ["hostname", "role"], name: "index_instance_versions_on_hostname_and_role", unique: true
    t.index ["last_heartbeat_at"], name: "index_instance_versions_on_last_heartbeat_at"
  end

  create_table "invariant_violations", force: :cascade do |t|
    t.string "invariant_key", limit: 64, null: false
    t.string "fingerprint", limit: 255, null: false
    t.string "open_fingerprint", limit: 255
    t.string "severity", limit: 16, null: false
    t.string "subject_type", limit: 64, null: false
    t.bigint "subject_id"
    t.json "message_params"
    t.json "details"
    t.json "affected_ids"
    t.datetime "violating_since"
    t.datetime "first_detected_at", null: false
    t.datetime "last_detected_at", null: false
    t.datetime "resolved_at"
    t.integer "detection_count", default: 1, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["open_fingerprint"], name: "index_invariant_violations_on_open_fingerprint", unique: true
    t.index ["resolved_at", "invariant_key"], name: "index_invariant_violations_on_resolved_at_and_invariant_key"
    t.index ["subject_type", "subject_id"], name: "index_invariant_violations_on_subject_type_and_subject_id"
  end

  create_table "invitations", force: :cascade do |t|
    t.datetime "accepted_at"
    t.datetime "created_at", null: false
    t.string "email_address", null: false
    t.datetime "expires_at", null: false
    t.integer "invited_by_id", null: false
    t.string "token", null: false
    t.datetime "updated_at", null: false
    t.string "locale", null: false
    t.index ["email_address"], name: "index_invitations_on_email_address"
    t.index ["invited_by_id"], name: "index_invitations_on_invited_by_id"
    t.index ["token"], name: "index_invitations_on_token", unique: true
  end

  create_table "job_approvals", force: :cascade do |t|
    t.integer "job_id", null: false
    t.integer "user_id", null: false
    t.datetime "approved_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["approved_at"], name: "idx_job_approvals_approved_at"
    t.index ["job_id", "user_id"], name: "index_job_approvals_on_job_id_and_user_id", unique: true
    t.index ["job_id"], name: "index_job_approvals_on_job_id"
    t.index ["user_id"], name: "index_job_approvals_on_user_id"
  end

  create_table "job_chat_feedbacks", force: :cascade do |t|
    t.integer "job_id", null: false
    t.integer "workflow_id"
    t.text "feedback", null: false
    t.string "status", null: false
    t.datetime "applied_at"
    t.datetime "cancellation_notified_at"
    t.integer "chat_session_id"
    t.json "metadata"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_session_id"], name: "index_job_chat_feedbacks_on_chat_session_id"
    t.index ["job_id"], name: "index_job_chat_feedbacks_on_job_id"
    t.index ["workflow_id"], name: "index_job_chat_feedbacks_on_workflow_id"
  end

  create_table "job_classification_attempts", force: :cascade do |t|
    t.integer "job_id", null: false
    t.datetime "started_at", null: false
    t.datetime "finished_at"
    t.string "outcome", limit: 32
    t.json "decision"
    t.text "error"
    t.text "raw_output", limit: 16777216
    t.string "agent_provider", limit: 64
    t.integer "spawned_process_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["job_id", "finished_at"], name: "idx_job_classification_attempts_job_finished"
    t.index ["job_id", "started_at", "id"], name: "idx_job_classification_attempts_job_started"
    t.index ["job_id"], name: "index_job_classification_attempts_on_job_id"
    t.index ["spawned_process_id"], name: "index_job_classification_attempts_on_spawned_process_id"
  end

  create_table "job_dependencies", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.integer "created_by_user_id"
    t.integer "depends_on_job_id"
    t.integer "job_id", null: false
    t.string "source", null: false
    t.integer "unresolved_number"
    t.string "unresolved_owner"
    t.string "unresolved_repo"
    t.datetime "updated_at", null: false
    t.integer "depends_on_epic_id"
    t.integer "unresolved_chat_proposal_id"
    t.string "satisfaction_mode", default: "success", null: false
    t.string "required_deployment_stage_name"
    t.index ["created_by_user_id"], name: "index_job_dependencies_on_created_by_user_id"
    t.index ["depends_on_epic_id"], name: "index_job_dependencies_on_depends_on_epic_id"
    t.index ["depends_on_job_id", "job_id", "id"], name: "idx_job_dependencies_depends_on_job_job_id"
    t.index ["depends_on_job_id", "satisfaction_mode", "required_deployment_stage_name"], name: "idx_job_dependencies_on_deployment_stage_gate"
    t.index ["depends_on_job_id"], name: "index_job_dependencies_on_depends_on_job_id"
    t.index ["job_id", "depends_on_job_id"], name: "index_job_dependencies_on_job_id_and_depends_on_job_id", unique: true
    t.index ["job_id", "unresolved_chat_proposal_id"], name: "index_job_deps_on_unresolved_proposal_per_job", unique: true, where: "depends_on_job_id IS NULL AND unresolved_chat_proposal_id IS NOT NULL"
    t.index ["job_id", "unresolved_owner", "unresolved_repo", "unresolved_number"], name: "index_job_deps_on_unique_unresolved_per_job", unique: true, where: "depends_on_job_id IS NULL"
    t.index ["job_id"], name: "index_job_dependencies_on_job_id"
    t.index ["unresolved_chat_proposal_id"], name: "index_job_dependencies_on_unresolved_chat_proposal_id"
    t.index ["unresolved_owner", "unresolved_repo", "unresolved_number"], name: "index_job_deps_on_unresolved_reference", where: "unresolved_owner IS NOT NULL"
  end

  create_table "job_deployment_stage_statuses", force: :cascade do |t|
    t.integer "job_id", null: false
    t.string "stage_name", null: false
    t.datetime "reached_at", null: false
    t.string "tag_sha"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["job_id", "stage_name"], name: "index_job_deployment_stage_statuses_on_job_id_and_stage_name", unique: true
    t.index ["job_id"], name: "index_job_deployment_stage_statuses_on_job_id"
  end

  create_table "job_logs", force: :cascade do |t|
    t.text "chunk", limit: 16777215, null: false
    t.datetime "created_at", null: false
    t.string "kind"
    t.integer "run_id", null: false
    t.integer "sequence", null: false
    t.datetime "updated_at", null: false
    t.json "tool_metadata"
    t.index ["created_at"], name: "index_job_logs_on_created_at"
    t.index ["kind", "run_id"], name: "idx_job_logs_kind_run_id"
    t.index ["run_id", "sequence"], name: "index_job_logs_on_run_id_and_sequence", unique: true
  end

  create_table "job_pins", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.integer "job_id", null: false
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.index ["job_id"], name: "index_job_pins_on_job_id"
    t.index ["user_id", "created_at"], name: "index_job_pins_on_user_id_and_created_at"
    t.index ["user_id", "job_id"], name: "index_job_pins_on_user_id_and_job_id", unique: true
    t.index ["user_id"], name: "index_job_pins_on_user_id"
  end

  create_table "job_pr_links", force: :cascade do |t|
    t.integer "job_id", null: false
    t.string "role", limit: 32, null: false
    t.bigint "source_repository_id"
    t.string "source_ref"
    t.bigint "target_repository_id"
    t.string "target_ref"
    t.integer "pr_number"
    t.json "metadata"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["job_id", "role"], name: "index_job_pr_links_on_job_id_and_role", unique: true
    t.index ["job_id"], name: "index_job_pr_links_on_job_id"
    t.index ["source_repository_id"], name: "index_job_pr_links_on_source_repository_id"
    t.index ["target_repository_id"], name: "index_job_pr_links_on_target_repository_id"
  end

  create_table "job_tags", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.integer "job_id", null: false
    t.integer "tag_id", null: false
    t.datetime "updated_at", null: false
    t.index ["job_id", "tag_id"], name: "index_job_tags_on_job_id_and_tag_id", unique: true
    t.index ["job_id"], name: "index_job_tags_on_job_id"
    t.index ["tag_id"], name: "index_job_tags_on_tag_id"
  end

  create_table "jobs", force: :cascade do |t|
    t.string "agent_provider", null: false
    t.json "approval_evidence", null: false
    t.datetime "approved_at"
    t.integer "approved_by_user_id"
    t.string "approved_via"
    t.string "branch_name"
    t.datetime "claimed_at"
    t.integer "claimed_by_user_id"
    t.string "closure_reason"
    t.datetime "created_at", null: false
    t.string "credential_mode", default: "pat", null: false
    t.datetime "dependencies_overridden_at"
    t.integer "dependencies_overridden_by_user_id"
    t.integer "epic_id"
    t.integer "external_pr_number"
    t.integer "failure_count", default: 0, null: false
    t.datetime "finished_at"
    t.boolean "github_mergeable"
    t.string "github_mergeable_state"
    t.json "invalidation_evidence", null: false
    t.text "invalidation_reason"
    t.text "issue_body"
    t.integer "issue_number"
    t.string "issue_title"
    t.string "kind", default: "issue", null: false
    t.text "landing_failure_reason"
    t.string "last_ci_handled_sha"
    t.datetime "last_feedback_addressed_at"
    t.datetime "last_seen_comment_at"
    t.string "local_mergeability_base_sha"
    t.datetime "local_mergeability_checked_at"
    t.string "local_mergeability_head_sha"
    t.boolean "local_mergeable"
    t.string "local_mergeable_state"
    t.string "mergeability_base_ref"
    t.string "mergeability_base_sha"
    t.datetime "mergeability_checked_at"
    t.string "mergeability_head_sha"
    t.integer "owner_user_id"
    t.integer "parent_job_id"
    t.json "pending_epic_reference", null: false
    t.boolean "pr_mergeable"
    t.datetime "pr_mergeable_checked_at"
    t.integer "pr_number"
    t.string "priority", default: "medium", null: false
    t.integer "repository_id", null: false
    t.integer "scheduled_task_id"
    t.boolean "skip_prepare", default: false, null: false
    t.string "stack_base", default: "auto", null: false
    t.datetime "started_at"
    t.string "state", default: "triaging", null: false
    t.string "triaging_reason", default: "classifier_pending", null: false
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.string "validity", default: "valid", null: false
    t.string "epic_title"
    t.boolean "title_pending", default: false, null: false
    t.datetime "branch_deleted_at"
    t.bigint "target_repository_id"
    t.bigint "pr_repository_id"
    t.integer "fork_review_pr_number"
    t.datetime "last_seen_fork_review_comment_at"
    t.boolean "needs_attention", default: false, null: false
    t.string "needs_attention_reason"
    t.datetime "needs_attention_since"
    t.datetime "grace_period_expires_at"
    t.string "slug"
    t.integer "input_source_id"
    t.string "external_ref"
    t.integer "linked_chat_id"
    t.string "pr_checks_sha"
    t.string "pr_checks_state"
    t.datetime "pr_checks_checked_at"
    t.integer "landing_queue_position"
    t.string "landing_queue_entry_key"
    t.json "landing_queue_blocker_job_ids"
    t.json "landing_queue_waiting_job_ids"
    t.json "landing_queue_dependency_edges"
    t.datetime "landing_queue_cached_at"
    t.integer "landing_queue_entry_position"
    t.string "system_kind"
    t.integer "commits_behind_base"
    t.string "commits_behind_base_sha"
    t.string "landed_sha"
    t.boolean "auto_merge_enabled", default: false, null: false
    t.string "job_provider_setting", default: "default", null: false
    t.json "landing_queue_blocked_reason"
    t.string "external_pr_author"
    t.boolean "external_pr_fork", default: false
    t.string "landing_blocker_override_key"
    t.text "landing_blocker_override_reason"
    t.datetime "landing_blocker_override_requested_at"
    t.bigint "landing_blocker_override_requested_by_user_id"
    t.datetime "landing_blocker_override_used_at"
    t.boolean "manual_paused", default: false, null: false
    t.datetime "manual_paused_at"
    t.integer "manual_paused_by_user_id"
    t.datetime "reopened_at"
    t.string "runaway_protection"
    t.datetime "runaway_protection_at"
    t.string "target_branch"
    t.string "skill_name"
    t.json "skill_args"
    t.string "delivery_track"
    t.integer "chat_goal_id"
    t.json "goal_prompt_snapshot"
    t.string "source_ref"
    t.string "origin", limit: 64, null: false
    t.string "origin_id", limit: 191
    t.json "diff_fixture"
    t.text "triaging_uncertainty_reason"
    t.integer "classifier_attempts", default: 0, null: false
    t.json "pr_checks_failing_names"
    t.string "pr_checks_base_sha"
    t.boolean "investigation", default: false, null: false
    t.string "model"
    t.string "effort_level"
    t.datetime "emergency_landed_at"
    t.bigint "emergency_landed_by_user_id"
    t.string "emergency_landed_by_membership_tier"
    t.bigint "entity_revision", default: 0, null: false
    t.datetime "linked_open_pr_checked_at"
    t.string "planned_execution_project_label"
    t.string "planned_execution_target_label"
    t.json "planned_execution_capabilities"
    t.string "planned_execution_source"
    t.datetime "approval_withdrawn_at"
    t.string "landing_failure_code"
    t.datetime "branch_cleanup_attempted_at"
    t.json "placement_recommendation"
    t.string "placement_recommendation_status"
    t.string "emergency_land_source_sha"
    t.json "emergency_land_skipped_controls"
    t.datetime "pr_feedback_poll_selected_at"
    t.integer "rollback_of_id"
    t.integer "rollback_epic_id"
    t.integer "canonical_job_id"
    t.string "proposer_type"
    t.integer "proposer_id"
    t.json "landing_blocker_override_params"
    t.string "question_eagerness"
    t.integer "question_answer_timeout_seconds"
    t.text "question_eagerness_reason"
    t.json "external_pr_bot_recovery"
    t.integer "filed_by_coworker_id"
    t.boolean "bug_fix", default: false, null: false
    t.bigint "scheduled_task_occurrence_id"
    t.datetime "source_issue_closed_at"
    t.datetime "branch_deletion_claimed_at"
    t.string "branch_deletion_claimed_sha"
    t.string "branch_deleted_sha"
    t.string "landing_queue_lock_key"
    t.index ["approved_by_user_id"], name: "index_jobs_on_approved_by_user_id"
    t.index ["canonical_job_id"], name: "index_jobs_on_canonical_job_id"
    t.index ["chat_goal_id", "created_at"], name: "index_jobs_on_chat_goal_id_and_created_at"
    t.index ["chat_goal_id"], name: "index_jobs_on_chat_goal_id"
    t.index ["claimed_at"], name: "index_jobs_on_claimed_at"
    t.index ["claimed_by_user_id"], name: "index_jobs_on_claimed_by_user_id"
    t.index ["closure_reason", "id"], name: "idx_jobs_spending_closure"
    t.index ["credential_mode"], name: "index_jobs_on_credential_mode"
    t.index ["dependencies_overridden_by_user_id"], name: "index_jobs_on_dependencies_overridden_by_user_id"
    t.index ["emergency_landed_at"], name: "index_jobs_on_emergency_landed_at"
    t.index ["emergency_landed_by_user_id"], name: "index_jobs_on_emergency_landed_by_user_id"
    t.index ["epic_id"], name: "index_jobs_on_epic_id"
    t.index ["external_pr_number"], name: "index_jobs_on_external_pr_number"
    t.index ["filed_by_coworker_id"], name: "index_jobs_on_filed_by_coworker_id"
    t.index ["grace_period_expires_at"], name: "index_jobs_on_grace_period_expires_at"
    t.index ["input_source_id"], name: "index_jobs_on_input_source_id"
    t.index ["landing_blocker_override_key"], name: "index_jobs_on_landing_blocker_override_key"
    t.index ["landing_blocker_override_requested_by_user_id"], name: "index_jobs_on_landing_blocker_override_requested_by_user_id"
    t.index ["landing_failure_code"], name: "index_jobs_on_landing_failure_code"
    t.index ["landing_queue_cached_at", "state"], name: "index_jobs_on_landing_queue_cached_at_and_state"
    t.index ["landing_queue_entry_key"], name: "index_jobs_on_landing_queue_entry_key"
    t.index ["linked_chat_id"], name: "index_jobs_on_linked_chat_id"
    t.index ["manual_paused", "state", "id"], name: "index_jobs_on_manual_paused_state_id"
    t.index ["manual_paused_by_user_id"], name: "index_jobs_on_manual_paused_by_user_id"
    t.index ["needs_attention"], name: "index_jobs_on_needs_attention"
    t.index ["owner_user_id"], name: "index_jobs_on_owner_user_id"
    t.index ["parent_job_id"], name: "index_jobs_on_parent_job_id"
    t.index ["pr_repository_id"], name: "index_jobs_on_pr_repository_id"
    t.index ["proposer_type", "proposer_id"], name: "index_jobs_on_proposer"
    t.index ["repository_id", "external_pr_number"], name: "index_jobs_on_repository_id_and_external_pr_number_unique", unique: true
    t.index ["repository_id", "finished_at", "id", "landed_sha"], name: "idx_jobs_deployment_stage_poll"
    t.index ["repository_id", "issue_number", "state"], name: "index_jobs_on_repository_id_and_issue_number_and_state"
    t.index ["repository_id", "origin", "origin_id", "state"], name: "index_jobs_on_repository_origin_state"
    t.index ["repository_id", "owner_user_id", "kind", "state"], name: "idx_jobs_dashboard_repo_owner_kind_state"
    t.index ["repository_id", "state", "closure_reason", "finished_at"], name: "idx_jobs_repo_state_closure_finished"
    t.index ["repository_id", "state"], name: "index_jobs_on_repository_id_and_state"
    t.index ["repository_id", "system_kind", "state"], name: "index_jobs_on_repository_id_system_kind_state"
    t.index ["repository_id", "updated_at", "id"], name: "idx_jobs_repo_updated_latest"
    t.index ["repository_id", "user_id", "kind", "state"], name: "idx_jobs_dashboard_repo_user_kind_state"
    t.index ["repository_id", "validity", "created_at", "id"], name: "idx_jobs_classifier_candidates"
    t.index ["repository_id"], name: "index_jobs_on_repository_id"
    t.index ["rollback_epic_id"], name: "index_jobs_on_rollback_epic_id"
    t.index ["rollback_of_id"], name: "index_jobs_on_rollback_of_id"
    t.index ["scheduled_task_id"], name: "index_jobs_on_scheduled_task_id"
    t.index ["scheduled_task_occurrence_id"], name: "index_jobs_on_scheduled_task_occurrence_id", unique: true
    t.index ["slug"], name: "index_jobs_on_slug", unique: true
    t.index ["source_ref"], name: "index_jobs_on_source_ref"
    t.index ["stack_base"], name: "index_jobs_on_stack_base"
    t.index ["state", "approved_at", "id"], name: "index_jobs_on_state_and_approved_at_and_id"
    t.index ["state", "branch_deleted_at", "branch_cleanup_attempted_at", "finished_at"], name: "idx_jobs_branch_cleanup_candidates"
    t.index ["state", "landing_queue_entry_position", "id"], name: "index_jobs_on_state_and_landing_queue_entry_position_and_id"
    t.index ["state", "landing_queue_position", "id"], name: "index_jobs_on_state_and_landing_queue_position_and_id"
    t.index ["target_repository_id"], name: "index_jobs_on_target_repository_id"
    t.index ["triaging_reason"], name: "index_jobs_on_triaging_reason"
    t.index ["user_id", "closure_reason"], name: "idx_jobs_user_closure_reason"
    t.index ["user_id", "state", "closure_reason", "finished_at"], name: "idx_jobs_user_state_closure_finished"
    t.index ["user_id", "updated_at", "id"], name: "idx_jobs_user_updated_recent"
    t.index ["user_id"], name: "index_jobs_on_user_id"
    t.index ["validity"], name: "index_jobs_on_validity"
    t.check_constraint "investigation = FALSE OR epic_id IS NULL", name: "chk_jobs_investigation_without_epic"
  end

  create_table "kubernetes_clusters", force: :cascade do |t|
    t.string "label", null: false
    t.string "api_server_url", null: false
    t.text "credentials"
    t.boolean "agentic_access_enabled", default: false, null: false
    t.boolean "allow_writes", default: false, null: false
    t.boolean "insecure_skip_tls_verify", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "credential_store_credential_id"
    t.string "credential_kind"
    t.string "credential_refresh_status"
    t.string "credential_refresh_error"
    t.datetime "credential_refresh_attempted_at"
    t.index ["credential_store_credential_id"], name: "idx_kubernetes_clusters_credential_store_credential"
  end

  create_table "landed_commits", force: :cascade do |t|
    t.string "landable_type", null: false
    t.integer "landable_id", null: false
    t.string "sha", null: false
    t.string "kind", null: false
    t.integer "position", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["landable_type", "landable_id", "position"], name: "idx_on_landable_type_landable_id_position_4087ee989f"
    t.index ["landable_type", "landable_id"], name: "index_landed_commits_on_landable"
    t.index ["sha", "landable_type", "landable_id"], name: "index_landed_commits_on_sha_and_landable", unique: true
  end

  create_table "live_activities", force: :cascade do |t|
    t.integer "user_id", null: false
    t.integer "job_id", null: false
    t.integer "mobile_device_id", null: false
    t.string "activity_id", null: false
    t.string "push_token", null: false
    t.datetime "started_at", null: false
    t.datetime "expires_at", null: false
    t.datetime "ended_at"
    t.string "last_state"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["activity_id"], name: "index_live_activities_on_activity_id", unique: true
    t.index ["expires_at"], name: "index_live_activities_on_expires_at"
    t.index ["job_id"], name: "index_live_activities_on_job_id"
    t.index ["mobile_device_id"], name: "index_live_activities_on_mobile_device_id"
    t.index ["user_id"], name: "index_live_activities_on_user_id"
  end

  create_table "local_backups_backups", force: :cascade do |t|
    t.string "uuid", null: false
    t.string "state", null: false
    t.string "reason"
    t.string "artifact_relative_path", null: false
    t.string "manifest_version", null: false
    t.string "database_adapter"
    t.bigint "logical_bytes", default: 0, null: false
    t.bigint "stored_bytes", default: 0, null: false
    t.bigint "blob_count", default: 0, null: false
    t.datetime "started_at"
    t.datetime "completed_at"
    t.datetime "validated_at"
    t.datetime "failed_at"
    t.datetime "expires_at"
    t.string "error_class"
    t.text "error_summary"
    t.boolean "pinned", default: false, null: false
    t.string "verification_state"
    t.string "source_application_version"
    t.string "artifact_checksum"
    t.string "checksum_algorithm", default: "sha256", null: false
    t.string "encryption_key_fingerprint"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["state"], name: "index_local_backups_backups_on_state"
    t.index ["uuid"], name: "index_local_backups_backups_on_uuid", unique: true
  end

  create_table "local_backups_object_holds", force: :cascade do |t|
    t.integer "backup_id", null: false
    t.bigint "active_storage_blob_id", null: false
    t.string "storage_key", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["active_storage_blob_id"], name: "index_local_backups_object_holds_on_active_storage_blob_id"
    t.index ["backup_id", "active_storage_blob_id"], name: "idx_local_backup_holds_backup_blob", unique: true
    t.index ["backup_id"], name: "index_local_backups_object_holds_on_backup_id"
  end

  create_table "local_backups_replications", force: :cascade do |t|
    t.integer "backup_id", null: false
    t.string "destination_identity", null: false
    t.string "remote_reference"
    t.string "state", null: false
    t.datetime "uploaded_at"
    t.datetime "verified_at"
    t.string "remote_checksum"
    t.text "failure_summary"
    t.string "lease_token"
    t.datetime "lease_expires_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["backup_id", "destination_identity"], name: "idx_local_backup_replications_identity", unique: true
  end

  create_table "local_daemon_sessions", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.integer "user_id", null: false
    t.string "auth_token", null: false
    t.string "daemon_repo"
    t.string "daemon_branch"
    t.datetime "last_heartbeat_at"
    t.datetime "disconnected_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "connection_id"
    t.string "daemon_workspace_root"
    t.index ["auth_token"], name: "index_local_daemon_sessions_on_auth_token", unique: true
    t.index ["chat_session_id"], name: "index_local_daemon_sessions_on_chat_session_id"
    t.index ["user_id"], name: "index_local_daemon_sessions_on_user_id"
  end

  create_table "local_tool_calls", force: :cascade do |t|
    t.integer "local_daemon_session_id", null: false
    t.integer "chat_session_id", null: false
    t.string "tool_use_id", null: false
    t.string "tool_name", null: false
    t.json "tool_input"
    t.json "result"
    t.string "state", null: false
    t.string "error"
    t.datetime "dispatched_at"
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "deadline_at"
    t.index ["chat_session_id"], name: "index_local_tool_calls_on_chat_session_id"
    t.index ["local_daemon_session_id", "state"], name: "index_local_tool_calls_on_local_daemon_session_id_and_state"
    t.index ["local_daemon_session_id"], name: "index_local_tool_calls_on_local_daemon_session_id"
    t.index ["tool_use_id"], name: "index_local_tool_calls_on_tool_use_id"
  end

  create_table "local_tunnel_sessions", force: :cascade do |t|
    t.integer "user_id", null: false
    t.string "repo_slug"
    t.string "branch"
    t.string "status", default: "connected", null: false
    t.integer "chat_session_id"
    t.datetime "connected_at"
    t.datetime "disconnected_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["user_id", "status"], name: "index_local_tunnel_sessions_on_user_id_and_status"
    t.index ["user_id"], name: "index_local_tunnel_sessions_on_user_id"
  end

  create_table "macos_worker_drains", force: :cascade do |t|
    t.string "worker_storage_key"
    t.string "hostname"
    t.string "state", null: false
    t.string "desired_git_sha"
    t.json "desired_version"
    t.datetime "force_terminate_at"
    t.datetime "drain_started_at"
    t.datetime "update_started_at"
    t.datetime "completed_at"
    t.datetime "failed_at"
    t.text "last_error"
    t.json "metadata"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["hostname"], name: "index_macos_worker_drains_on_hostname", unique: true
    t.index ["state", "updated_at"], name: "index_macos_worker_drains_on_state_and_updated_at"
    t.index ["worker_storage_key"], name: "index_macos_worker_drains_on_worker_storage_key", unique: true
  end

  create_table "main_branch_health_concern_reports", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.integer "job_id", null: false
    t.integer "workflow_id", null: false
    t.integer "run_id", null: false
    t.text "reason", null: false
    t.json "failing_tests"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "observed_sha"
    t.index ["job_id"], name: "index_main_branch_health_concern_reports_on_job_id"
    t.index ["repository_id", "created_at"], name: "idx_on_repository_id_created_at_6d590816fb"
    t.index ["repository_id"], name: "index_main_branch_health_concern_reports_on_repository_id"
    t.index ["run_id"], name: "index_main_branch_health_concern_reports_on_run_id"
    t.index ["workflow_id"], name: "index_main_branch_health_concern_reports_on_workflow_id"
  end

  create_table "main_branch_health_health_checks", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.string "sha", null: false
    t.datetime "checked_at", null: false
    t.string "ci_health", default: "unknown", null: false
    t.string "grader_health", default: "unknown", null: false
    t.json "ci_failed_checks"
    t.json "grader_failed_names"
    t.string "source", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "workflow_id"
    t.string "branch", null: false
    t.index ["repository_id", "branch", "sha"], name: "idx_mbhc_repo_branch_sha"
    t.index ["repository_id", "checked_at"], name: "idx_mbhc_repo_checked_at"
    t.index ["repository_id", "sha", "ci_health"], name: "idx_mbhc_repo_sha_ci_health"
    t.index ["repository_id", "sha", "grader_health"], name: "idx_mbhc_repo_sha_grader_health"
    t.index ["repository_id", "sha", "source", "checked_at"], name: "idx_mbhc_repo_sha_source_checked_at"
    t.index ["repository_id"], name: "index_main_branch_health_health_checks_on_repository_id"
    t.index ["workflow_id"], name: "index_main_branch_health_health_checks_on_workflow_id"
  end

  create_table "main_branch_health_repository_states", force: :cascade do |t|
    t.bigint "repository_id", null: false
    t.string "ci_health", default: "unknown", null: false
    t.string "grader_health", default: "unknown", null: false
    t.string "last_health_checked_sha"
    t.boolean "landing_paused", default: false, null: false
    t.boolean "main_branch_health_enabled", default: false, null: false
    t.boolean "main_branch_repair_enabled", default: false, null: false
    t.string "last_graded_sha"
    t.string "last_ci_evaluated_sha"
    t.boolean "main_branch_repair_auto_approve", default: false, null: false
    t.integer "main_health_poll_error_streak", default: 0, null: false
    t.datetime "last_main_health_poll_error_at"
    t.boolean "main_branch_repair_blocks_work", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["repository_id"], name: "index_main_branch_health_repository_states_on_repository_id", unique: true
  end

  create_table "main_branch_health_settings", force: :cascade do |t|
    t.integer "main_concern_report_threshold", default: 2, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
  end

  create_table "maintenance_task_events", force: :cascade do |t|
    t.integer "maintenance_task_id", null: false
    t.string "level", default: "info", null: false
    t.string "step_key"
    t.string "step_title"
    t.text "message", null: false
    t.bigint "units_done"
    t.bigint "units_total"
    t.json "metadata", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["maintenance_task_id", "created_at", "id"], name: "idx_maintenance_task_events_task_created"
    t.index ["maintenance_task_id"], name: "index_maintenance_task_events_on_maintenance_task_id"
  end

  create_table "maintenance_tasks", force: :cascade do |t|
    t.string "definition_key", null: false
    t.string "task_key", null: false
    t.string "state", default: "pending", null: false
    t.string "recurrence", null: false
    t.string "category", null: false
    t.string "title", null: false
    t.string "summary", null: false
    t.string "trigger_kind", null: false
    t.string "trigger_key", null: false
    t.string "required_role", default: "admin", null: false
    t.string "concurrency_key"
    t.string "current_step_key"
    t.string "current_step_title"
    t.bigint "total_units", default: 0, null: false
    t.bigint "completed_units", default: 0, null: false
    t.bigint "failed_units", default: 0, null: false
    t.integer "batch_size", default: 250, null: false
    t.integer "max_parallelism", default: 1, null: false
    t.integer "eta_seconds"
    t.datetime "started_at"
    t.datetime "finished_at"
    t.datetime "paused_at"
    t.datetime "cancelled_at"
    t.datetime "dismissed_at"
    t.bigint "requested_by_user_id"
    t.bigint "dismissed_by_user_id"
    t.text "last_error"
    t.json "checkpoint", null: false
    t.json "metadata", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "chain_token", default: 0, null: false
    t.index ["definition_key"], name: "index_maintenance_tasks_on_definition_key"
    t.index ["state", "updated_at"], name: "idx_maintenance_tasks_state_updated"
    t.index ["state"], name: "index_maintenance_tasks_on_state"
    t.index ["task_key"], name: "index_maintenance_tasks_on_task_key", unique: true
    t.index ["trigger_kind", "trigger_key"], name: "idx_maintenance_tasks_trigger"
  end

  create_table "mcp_bridge_tokens", force: :cascade do |t|
    t.integer "user_id", null: false
    t.integer "chat_session_id"
    t.string "name", null: false
    t.string "token_digest", null: false
    t.string "token_prefix", null: false
    t.datetime "last_used_at"
    t.datetime "revoked_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_session_id"], name: "index_mcp_bridge_tokens_on_chat_session_id"
    t.index ["token_digest"], name: "index_mcp_bridge_tokens_on_token_digest", unique: true
    t.index ["user_id"], name: "index_mcp_bridge_tokens_on_user_id"
  end

  create_table "mcp_startup_phase_events", force: :cascade do |t|
    t.datetime "occurred_at", null: false
    t.string "phase", null: false
    t.string "source", null: false
    t.string "provider"
    t.string "server_name"
    t.string "tier"
    t.integer "chat_session_id"
    t.integer "chat_message_id"
    t.integer "run_id"
    t.string "hostname"
    t.integer "pid"
    t.string "app_revision"
    t.json "metadata", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_message_id"], name: "index_mcp_startup_phase_events_on_chat_message_id"
    t.index ["chat_session_id", "chat_message_id", "occurred_at"], name: "idx_mcp_startup_phase_chat_message_occurred"
    t.index ["chat_session_id"], name: "index_mcp_startup_phase_events_on_chat_session_id"
    t.index ["occurred_at"], name: "index_mcp_startup_phase_events_on_occurred_at"
    t.index ["phase", "occurred_at"], name: "idx_mcp_startup_phase_phase_occurred"
    t.index ["run_id"], name: "index_mcp_startup_phase_events_on_run_id"
    t.index ["server_name", "occurred_at"], name: "idx_mcp_startup_phase_server_occurred"
  end

  create_table "mcp_tool_usages", force: :cascade do |t|
    t.string "surface", null: false
    t.string "provider"
    t.string "session_id"
    t.string "tool_use_id"
    t.string "raw_tool_name", null: false
    t.string "server_name"
    t.string "tool_name", null: false
    t.string "normalized_tool_name", null: false
    t.string "status", null: false
    t.boolean "error", default: false, null: false
    t.string "error_class"
    t.string "error_message_summary", limit: 512
    t.integer "input_bytes"
    t.integer "result_bytes"
    t.datetime "started_at"
    t.datetime "completed_at"
    t.integer "user_id"
    t.integer "repository_id"
    t.integer "job_id"
    t.integer "workflow_id"
    t.integer "run_id"
    t.integer "chat_session_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "sidecar_mode"
    t.string "daemon_worker_id"
    t.text "backtrace_excerpt"
    t.string "authority"
    t.index ["authority", "created_at"], name: "idx_mcp_tool_usages_authority_window"
    t.index ["chat_session_id", "tool_use_id"], name: "index_mcp_tool_usages_on_chat_session_id_and_tool_use_id"
    t.index ["chat_session_id"], name: "index_mcp_tool_usages_on_chat_session_id"
    t.index ["created_at"], name: "index_mcp_tool_usages_on_created_at"
    t.index ["daemon_worker_id", "created_at"], name: "idx_mcp_tool_usages_daemon_worker_window"
    t.index ["error", "started_at"], name: "idx_mcp_tool_usages_error_started_at"
    t.index ["job_id"], name: "index_mcp_tool_usages_on_job_id"
    t.index ["normalized_tool_name", "created_at"], name: "idx_mcp_tool_usages_tool_window"
    t.index ["repository_id"], name: "index_mcp_tool_usages_on_repository_id"
    t.index ["run_id", "tool_use_id"], name: "index_mcp_tool_usages_on_run_id_and_tool_use_id"
    t.index ["run_id"], name: "index_mcp_tool_usages_on_run_id"
    t.index ["server_name", "created_at"], name: "idx_mcp_tool_usages_server_window"
    t.index ["server_name", "normalized_tool_name", "created_at"], name: "idx_mcp_tool_usages_server_tool_window"
    t.index ["surface", "created_at"], name: "index_mcp_tool_usages_on_surface_and_created_at"
    t.index ["surface", "normalized_tool_name", "created_at"], name: "idx_mcp_tool_usages_surface_tool_window"
    t.index ["surface", "sidecar_mode", "created_at"], name: "idx_mcp_tool_usages_surface_sidecar_mode_window"
    t.index ["user_id"], name: "index_mcp_tool_usages_on_user_id"
    t.index ["workflow_id"], name: "index_mcp_tool_usages_on_workflow_id"
  end

  create_table "memory_purge_operations", force: :cascade do |t|
    t.integer "user_id", null: false
    t.string "provider_key", null: false
    t.string "provider_name", null: false
    t.string "state", default: "pending", null: false
    t.integer "attempts", default: 0, null: false
    t.text "last_error"
    t.datetime "completed_at"
    t.datetime "overridden_at"
    t.integer "overridden_by_user_id"
    t.text "override_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["user_id", "provider_key"], name: "index_memory_purges_on_user_and_provider", unique: true
    t.index ["user_id"], name: "index_memory_purge_operations_on_user_id"
  end

  create_table "merge_train_members", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "head_sha"
    t.integer "job_id", null: false
    t.integer "merge_train_id", null: false
    t.integer "position", default: 0, null: false
    t.string "reason", limit: 500
    t.string "state", default: "included", null: false
    t.datetime "updated_at", null: false
    t.index ["job_id", "merge_train_id"], name: "idx_merge_train_members_job_train"
    t.index ["job_id"], name: "index_merge_train_members_on_job_id"
    t.index ["merge_train_id", "job_id"], name: "index_merge_train_members_on_merge_train_id_and_job_id", unique: true
    t.index ["merge_train_id", "position"], name: "index_merge_train_members_on_merge_train_id_and_position", unique: true
    t.index ["merge_train_id"], name: "index_merge_train_members_on_merge_train_id"
  end

  create_table "merge_trains", force: :cascade do |t|
    t.string "base_branch", null: false
    t.datetime "created_at", null: false
    t.integer "epic_id"
    t.string "failure_reason", limit: 500
    t.datetime "finished_at"
    t.string "integration_branch"
    t.string "integration_sha"
    t.integer "repository_id", null: false
    t.string "state", default: "building", null: false
    t.datetime "updated_at", null: false
    t.string "priority"
    t.string "failure_code"
    t.datetime "branch_cleanup_attempted_at"
    t.datetime "branch_deleted_at"
    t.index ["epic_id"], name: "index_merge_trains_on_epic_id"
    t.index ["failure_code"], name: "index_merge_trains_on_failure_code"
    t.index ["repository_id", "finished_at"], name: "idx_merge_trains_repo_finished_at"
    t.index ["repository_id"], name: "index_merge_trains_on_repository_id"
    t.index ["state", "branch_deleted_at", "branch_cleanup_attempted_at", "finished_at"], name: "idx_merge_trains_branch_cleanup_candidates"
    t.index ["state", "id"], name: "idx_merge_trains_state_id"
  end

  create_table "metric_counter_contributors", force: :cascade do |t|
    t.string "identity", limit: 191, null: false
    t.bigint "last_applied_sequence", default: 0, null: false
    t.datetime "last_success_at"
    t.datetime "last_error_at"
    t.string "last_error", limit: 500
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["identity"], name: "index_metric_counter_contributors_on_identity", unique: true
    t.index ["updated_at"], name: "index_metric_counter_contributors_on_updated_at"
  end

  create_table "metric_counter_totals", force: :cascade do |t|
    t.string "name", limit: 191, null: false
    t.string "labels_digest", limit: 64, null: false
    t.json "labels"
    t.decimal "value", precision: 30, scale: 6, default: "0.0", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["name", "labels_digest"], name: "index_metric_counter_totals_on_name_and_labels_digest", unique: true
  end

  create_table "metrics_dashboard_samples", force: :cascade do |t|
    t.string "metric", limit: 190, null: false
    t.json "labels"
    t.string "series_key", limit: 190, null: false
    t.float "value", null: false
    t.datetime "recorded_at", null: false
    t.index ["metric", "recorded_at"], name: "idx_metrics_dashboard_metric_recorded_at"
    t.index ["metric", "series_key", "recorded_at"], name: "idx_metrics_dashboard_series_minute", unique: true
    t.index ["recorded_at"], name: "index_metrics_dashboard_samples_on_recorded_at"
  end

  create_table "mobile_devices", force: :cascade do |t|
    t.bigint "user_id", null: false
    t.bigint "session_id"
    t.string "platform", default: "ios", null: false
    t.string "token", limit: 191, null: false
    t.string "apns_environment", default: "production", null: false
    t.string "bundle_id", null: false
    t.string "device_name"
    t.string "app_version"
    t.string "os_version"
    t.datetime "last_registered_at", null: false
    t.datetime "last_delivered_at"
    t.datetime "disabled_at"
    t.string "disabled_reason"
    t.string "server_identifier", limit: 64
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["platform", "token"], name: "index_mobile_devices_on_platform_and_token", unique: true
    t.index ["session_id"], name: "index_mobile_devices_on_session_id"
    t.index ["user_id"], name: "index_mobile_devices_on_user_id"
  end

  create_table "mockups", force: :cascade do |t|
    t.integer "preview_panel_id", null: false
    t.integer "user_id", null: false
    t.integer "chat_session_id"
    t.string "title", limit: 200, null: false
    t.datetime "published_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_session_id"], name: "index_mockups_on_chat_session_id"
    t.index ["preview_panel_id"], name: "index_mockups_on_preview_panel_id", unique: true
    t.index ["user_id", "updated_at"], name: "index_mockups_on_user_recent"
    t.index ["user_id"], name: "index_mockups_on_user_id"
  end

  create_table "monitors_artifacts", force: :cascade do |t|
    t.integer "step_result_id", null: false
    t.string "kind", null: false
    t.string "content_type"
    t.text "content", limit: 16777216
    t.binary "payload_blob", limit: 16777216
    t.integer "byte_size", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["step_result_id"], name: "index_monitors_artifacts_on_step_result_id"
  end

  create_table "monitors_deploy_events", force: :cascade do |t|
    t.integer "target_id", null: false
    t.string "old_revision"
    t.string "new_revision", null: false
    t.string "source", null: false
    t.datetime "occurred_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["target_id", "occurred_at"], name: "idx_monitors_deploy_events_by_target"
  end

  create_table "monitors_incidents", force: :cascade do |t|
    t.integer "monitor_id", null: false
    t.string "fingerprint", null: false
    t.string "step_id", null: false
    t.string "outcome_code", null: false
    t.string "state", default: "open", null: false
    t.string "open_fingerprint"
    t.bigint "first_run_id", null: false
    t.bigint "last_run_id", null: false
    t.integer "failure_count", default: 1, null: false
    t.integer "consecutive_passes", default: 0, null: false
    t.datetime "opened_at", null: false
    t.datetime "last_failure_at", null: false
    t.datetime "closed_at"
    t.datetime "acknowledged_at"
    t.bigint "acknowledged_by_id"
    t.text "acknowledgement_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "opened_alerted_at"
    t.index ["monitor_id", "open_fingerprint"], name: "idx_monitors_incidents_one_open", unique: true
    t.index ["monitor_id", "state", "opened_at"], name: "idx_monitors_incidents_by_monitor"
  end

  create_table "monitors_investigations", force: :cascade do |t|
    t.integer "incident_id", null: false
    t.bigint "job_id"
    t.string "state", default: "started", null: false
    t.string "verdict"
    t.text "summary"
    t.json "evidence"
    t.json "proposal"
    t.string "decision"
    t.bigint "decided_by_id"
    t.datetime "decided_at"
    t.bigint "fix_job_id"
    t.string "escalation_reason"
    t.datetime "escalated_at"
    t.string "started_by", default: "alert_policy", null: false
    t.string "failure_code"
    t.datetime "reported_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["incident_id"], name: "idx_monitors_investigations_one_per_incident", unique: true
    t.index ["job_id"], name: "idx_monitors_investigations_by_job"
  end

  create_table "monitors_monitor_versions", force: :cascade do |t|
    t.integer "monitor_id", null: false
    t.integer "number", null: false
    t.bigint "base_version_id"
    t.json "definition", null: false
    t.string "approval_state", default: "not_required", null: false
    t.boolean "loosening", default: false, null: false
    t.json "changes_summary", null: false
    t.bigint "created_by_user_id"
    t.bigint "decided_by_user_id"
    t.datetime "decided_at"
    t.string "decision_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["monitor_id", "approval_state"], name: "idx_monitors_versions_approval"
    t.index ["monitor_id", "number"], name: "idx_monitors_versions_number", unique: true
  end

  create_table "monitors_monitors", force: :cascade do |t|
    t.string "name", null: false
    t.integer "target_id", null: false
    t.bigint "current_version_id"
    t.boolean "enabled", default: true, null: false
    t.string "disabled_reason"
    t.datetime "disabled_until"
    t.integer "interval_minutes", default: 5, null: false
    t.boolean "after_deploy", default: false, null: false
    t.string "alert_policy", default: "investigate", null: false
    t.json "notification_channels", null: false
    t.string "product_regression_handling", default: "offer_fix", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "skipped_runs_count", default: 0, null: false
    t.datetime "last_skipped_at"
    t.integer "flake_count", default: 0, null: false
    t.datetime "last_flake_at"
    t.integer "template_id"
    t.json "template_variables"
    t.index ["enabled", "disabled_until"], name: "idx_monitors_monitors_disable_expiry"
    t.index ["name"], name: "index_monitors_monitors_on_name", unique: true
    t.index ["target_id"], name: "index_monitors_monitors_on_target_id"
    t.index ["template_id"], name: "index_monitors_monitors_on_template_id"
  end

  create_table "monitors_runs", force: :cascade do |t|
    t.integer "monitor_id"
    t.bigint "monitor_version_id"
    t.string "trigger", null: false
    t.string "state", default: "queued", null: false
    t.string "target_revision"
    t.bigint "repeat_of_run_id"
    t.bigint "in_flight_monitor_id"
    t.json "required_capabilities", null: false
    t.string "worker_hostname"
    t.string "interruption_reason"
    t.string "cancellation_reason"
    t.datetime "queued_at", null: false
    t.datetime "started_at"
    t.datetime "finished_at"
    t.datetime "last_heartbeat_at"
    t.datetime "cancel_requested_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "target_id"
    t.json "dry_run_definition"
    t.string "definition_digest"
    t.string "confirmation_state"
    t.datetime "teardown_alerted_at"
    t.index ["in_flight_monitor_id"], name: "idx_monitors_runs_one_in_flight", unique: true
    t.index ["monitor_id", "created_at"], name: "idx_monitors_runs_by_monitor"
    t.index ["state", "worker_hostname"], name: "idx_monitors_runs_state_worker"
    t.index ["target_id", "definition_digest", "state"], name: "idx_monitors_runs_dry_run_proof"
    t.index ["trigger", "created_at"], name: "idx_monitors_runs_trigger_created"
  end

  create_table "monitors_shared_module_versions", force: :cascade do |t|
    t.integer "shared_module_id", null: false
    t.integer "number", null: false
    t.text "source", null: false
    t.bigint "created_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["shared_module_id", "number"], name: "idx_monitors_module_versions_number", unique: true
  end

  create_table "monitors_shared_modules", force: :cascade do |t|
    t.string "name", null: false
    t.string "description"
    t.bigint "current_version_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["name"], name: "index_monitors_shared_modules_on_name", unique: true
  end

  create_table "monitors_step_results", force: :cascade do |t|
    t.integer "run_id", null: false
    t.string "step_id", null: false
    t.string "phase", default: "steps", null: false
    t.integer "position", null: false
    t.string "outcome", null: false
    t.json "fields", null: false
    t.integer "duration_ms", default: 0, null: false
    t.datetime "started_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["run_id", "phase", "step_id"], name: "idx_monitors_step_results_step", unique: true
    t.index ["run_id", "position"], name: "idx_monitors_step_results_order"
  end

  create_table "monitors_targets", force: :cascade do |t|
    t.string "name", null: false
    t.string "base_url", null: false
    t.json "allowed_hosts", null: false
    t.json "credential_refs", null: false
    t.json "revision_source"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "observed_revision"
    t.datetime "observed_revision_at"
    t.bigint "repository_id"
    t.index ["name"], name: "index_monitors_targets_on_name", unique: true
  end

  create_table "monitors_template_versions", force: :cascade do |t|
    t.integer "template_id", null: false
    t.integer "number", null: false
    t.json "definition", null: false
    t.json "variable_names", null: false
    t.bigint "created_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["template_id", "number"], name: "idx_monitors_template_versions_number", unique: true
  end

  create_table "monitors_templates", force: :cascade do |t|
    t.string "name", null: false
    t.bigint "current_version_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["name"], name: "index_monitors_templates_on_name", unique: true
  end

  create_table "mysql_connections", force: :cascade do |t|
    t.string "label", null: false
    t.string "host", null: false
    t.integer "port", default: 3306, null: false
    t.string "username", null: false
    t.string "default_database"
    t.text "credentials"
    t.boolean "agentic_access_enabled", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "allow_writes", default: false, null: false
    t.bigint "credential_store_credential_id"
    t.string "engine", default: "mysql", null: false
    t.string "default_schema"
    t.json "search_path"
    t.string "tls_mode"
    t.index ["credential_store_credential_id"], name: "index_mysql_connections_on_credential_store_credential_id"
  end

  create_table "mysql_query_audits", force: :cascade do |t|
    t.integer "mysql_connection_id", null: false
    t.integer "user_id", null: false
    t.text "statement", null: false
    t.boolean "read_only", default: true, null: false
    t.boolean "success", default: true, null: false
    t.integer "row_count"
    t.text "error_message"
    t.integer "duration_ms"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "agent_actor_type"
    t.integer "agent_actor_id"
    t.index ["agent_actor_type", "agent_actor_id"], name: "index_mysql_query_audits_on_agent_actor"
    t.index ["mysql_connection_id", "created_at"], name: "index_mysql_query_audits_on_mysql_connection_id_and_created_at"
    t.index ["mysql_connection_id"], name: "index_mysql_query_audits_on_mysql_connection_id"
    t.index ["user_id"], name: "index_mysql_query_audits_on_user_id"
  end

  create_table "navigation_favorites", force: :cascade do |t|
    t.integer "user_id", null: false
    t.string "owner", null: false
    t.string "target_id", limit: 400, null: false
    t.integer "position", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["user_id", "position"], name: "index_navigation_favorites_on_user_id_and_position", unique: true
    t.index ["user_id", "target_id"], name: "index_navigation_favorites_on_user_id_and_target_id", unique: true
  end

  create_table "navigation_usages", force: :cascade do |t|
    t.integer "user_id", null: false
    t.string "owner", null: false
    t.string "target_id", limit: 400, null: false
    t.string "parent_id", limit: 400
    t.float "visits", default: 0.0, null: false
    t.float "selections", default: 0.0, null: false
    t.datetime "last_visited_at"
    t.datetime "last_selected_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["user_id", "target_id"], name: "index_navigation_usages_on_user_id_and_target_id", unique: true
    t.index ["user_id", "updated_at"], name: "index_navigation_usages_on_user_id_and_updated_at"
  end

  create_table "notifications", force: :cascade do |t|
    t.integer "user_id", null: false
    t.string "kind", null: false
    t.datetime "read_at"
    t.integer "job_id"
    t.string "pr_url"
    t.string "body", null: false
    t.datetime "created_at", null: false
    t.integer "repository_id"
    t.string "dedupe_key", limit: 191
    t.string "target_path"
    t.index ["job_id"], name: "index_notifications_on_job_id"
    t.index ["repository_id"], name: "index_notifications_on_repository_id"
    t.index ["user_id", "kind", "repository_id", "dedupe_key"], name: "idx_notifications_dedupe_identity", unique: true
    t.index ["user_id", "read_at"], name: "idx_notifications_user_read_at"
    t.index ["user_id"], name: "index_notifications_on_user_id"
  end

  create_table "observability_event_filings", force: :cascade do |t|
    t.string "event_type", null: false
    t.integer "event_id", null: false
    t.integer "job_id"
    t.text "issue_url"
    t.string "mode", null: false
    t.integer "user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["event_type", "event_id"], name: "index_observability_event_filings_on_event_type_and_event_id", unique: true
    t.index ["job_id"], name: "index_observability_event_filings_on_job_id"
    t.index ["user_id"], name: "index_observability_event_filings_on_user_id"
  end

  create_table "operational_log_events", force: :cascade do |t|
    t.datetime "occurred_at", null: false
    t.string "level", null: false
    t.string "role", null: false
    t.string "hostname", null: false
    t.string "app_revision"
    t.integer "pid"
    t.string "source", null: false
    t.string "request_id"
    t.integer "job_id"
    t.integer "workflow_id"
    t.integer "run_id"
    t.text "message", null: false
    t.json "context", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "event_uid", limit: 64
    t.index ["event_uid"], name: "idx_operational_log_events_event_uid", unique: true
    t.index ["hostname"], name: "index_operational_log_events_on_hostname"
    t.index ["job_id"], name: "index_operational_log_events_on_job_id"
    t.index ["level"], name: "index_operational_log_events_on_level"
    t.index ["occurred_at"], name: "index_operational_log_events_on_occurred_at"
    t.index ["request_id"], name: "index_operational_log_events_on_request_id"
    t.index ["role"], name: "index_operational_log_events_on_role"
    t.index ["run_id"], name: "index_operational_log_events_on_run_id"
    t.index ["workflow_id"], name: "index_operational_log_events_on_workflow_id"
  end

  create_table "operator_briefing_briefings", force: :cascade do |t|
    t.integer "job_id", null: false
    t.integer "repository_id", null: false
    t.integer "owner_user_id", null: false
    t.datetime "window_start"
    t.datetime "window_end"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["job_id"], name: "index_operator_briefing_briefings_on_job_id", unique: true
    t.index ["owner_user_id", "repository_id", "created_at"], name: "idx_operator_briefings_owner_repo_created"
    t.index ["owner_user_id"], name: "index_operator_briefing_briefings_on_owner_user_id"
    t.index ["repository_id"], name: "index_operator_briefing_briefings_on_repository_id"
  end

  create_table "operator_briefing_feedbacks", force: :cascade do |t|
    t.integer "briefing_id"
    t.integer "briefing_item_id"
    t.integer "user_id", null: false
    t.string "sentiment"
    t.text "note"
    t.float "weight", default: 0.65, null: false
    t.integer "memory_entry_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["briefing_id"], name: "index_operator_briefing_feedbacks_on_briefing_id"
    t.index ["briefing_item_id"], name: "index_operator_briefing_feedbacks_on_briefing_item_id"
    t.index ["created_at"], name: "index_operator_briefing_feedbacks_on_created_at"
    t.index ["memory_entry_id"], name: "index_operator_briefing_feedbacks_on_memory_entry_id"
    t.index ["user_id"], name: "index_operator_briefing_feedbacks_on_user_id"
  end

  create_table "operator_briefing_items", force: :cascade do |t|
    t.bigint "briefing_id"
    t.string "severity", null: false
    t.string "source_type"
    t.bigint "source_id"
    t.text "narrative", null: false
    t.json "evidence"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["briefing_id"], name: "index_operator_briefing_items_on_briefing_id"
    t.index ["severity", "created_at"], name: "idx_operator_briefing_items_severity"
    t.index ["source_type", "source_id"], name: "idx_operator_briefing_items_source"
  end

  create_table "operator_briefing_revisions", force: :cascade do |t|
    t.integer "briefing_id", null: false
    t.integer "revision_number", null: false
    t.datetime "generated_at", null: false
    t.json "content_blocks"
    t.integer "generation_run_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["briefing_id", "revision_number"], name: "idx_operator_briefing_revisions_number", unique: true
    t.index ["briefing_id"], name: "index_operator_briefing_revisions_on_briefing_id"
    t.index ["generation_run_id"], name: "index_operator_briefing_revisions_on_generation_run_id"
  end

  create_table "operator_briefing_settings", force: :cascade do |t|
    t.integer "user_id", null: false
    t.string "cadence_expression", null: false
    t.boolean "budget_check_enabled", default: false, null: false
    t.string "agent_provider"
    t.datetime "last_scheduled_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["user_id"], name: "index_operator_briefing_settings_on_user_id", unique: true
  end

  create_table "operator_briefing_source_preferences", force: :cascade do |t|
    t.integer "user_id", null: false
    t.string "source_key", null: false
    t.boolean "enabled", default: true, null: false
    t.float "weight", default: 1.0, null: false
    t.string "suggested_by", default: "system", null: false
    t.datetime "confirmed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["user_id", "source_key", "confirmed_at"], name: "idx_operator_briefing_source_preferences_effective"
    t.index ["user_id", "source_key", "suggested_by", "created_at"], name: "idx_operator_briefing_source_preferences_suggestions"
    t.index ["user_id"], name: "index_operator_briefing_source_preferences_on_user_id"
  end

  create_table "operator_briefing_subscriptions", force: :cascade do |t|
    t.integer "user_id", null: false
    t.integer "repository_id", null: false
    t.boolean "enabled", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["repository_id"], name: "index_operator_briefing_subscriptions_on_repository_id"
    t.index ["user_id", "repository_id"], name: "idx_operator_briefing_subscriptions_identity", unique: true
    t.index ["user_id"], name: "index_operator_briefing_subscriptions_on_user_id"
  end

  create_table "operator_briefing_topic_links", force: :cascade do |t|
    t.integer "topic_id", null: false
    t.integer "briefing_id", null: false
    t.integer "workflow_id"
    t.string "source_span"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["briefing_id"], name: "index_operator_briefing_topic_links_on_briefing_id"
    t.index ["topic_id", "briefing_id", "workflow_id"], name: "idx_operator_briefing_topic_links_identity", unique: true
    t.index ["topic_id"], name: "index_operator_briefing_topic_links_on_topic_id"
    t.index ["workflow_id"], name: "index_operator_briefing_topic_links_on_workflow_id"
  end

  create_table "operator_briefing_topic_revisions", force: :cascade do |t|
    t.integer "topic_id", null: false
    t.integer "briefing_id"
    t.integer "workflow_id"
    t.integer "run_id"
    t.integer "revision_number", null: false
    t.datetime "generated_at", null: false
    t.text "narrative", null: false
    t.json "findings"
    t.json "references"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["briefing_id"], name: "index_operator_briefing_topic_revisions_on_briefing_id"
    t.index ["run_id"], name: "index_operator_briefing_topic_revisions_on_run_id"
    t.index ["topic_id", "revision_number"], name: "idx_operator_briefing_topic_revisions_number", unique: true
    t.index ["topic_id"], name: "index_operator_briefing_topic_revisions_on_topic_id"
    t.index ["workflow_id"], name: "index_operator_briefing_topic_revisions_on_workflow_id"
  end

  create_table "operator_briefing_topics", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.integer "first_seen_briefing_item_id"
    t.string "slug", null: false
    t.string "title", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["first_seen_briefing_item_id"], name: "index_operator_briefing_topics_on_first_seen_briefing_item_id"
    t.index ["repository_id", "slug"], name: "idx_operator_briefing_topics_repo_slug", unique: true
    t.index ["repository_id"], name: "index_operator_briefing_topics_on_repository_id"
  end

  create_table "passkey_challenges", force: :cascade do |t|
    t.string "challenge", null: false
    t.integer "user_id"
    t.string "challenge_type", null: false
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["expires_at"], name: "index_passkey_challenges_on_expires_at"
    t.index ["user_id", "challenge_type"], name: "index_passkey_challenges_on_user_id_and_challenge_type"
  end

  create_table "passkeys", force: :cascade do |t|
    t.integer "user_id", null: false
    t.string "external_id", null: false
    t.string "public_key", null: false
    t.integer "sign_count", default: 0, null: false
    t.string "nickname"
    t.datetime "last_used_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["external_id"], name: "index_passkeys_on_external_id", unique: true
    t.index ["user_id"], name: "index_passkeys_on_user_id"
  end

  create_table "pending_action_groups", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.integer "repository_id"
    t.integer "user_id", null: false
    t.text "reason"
    t.string "state", default: "pending", null: false
    t.datetime "confirmed_at"
    t.datetime "rejected_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "dismissed_at"
    t.integer "outcome_message_id"
    t.datetime "outcome_wake_enqueued_at"
    t.boolean "legacy_outcome", default: false, null: false
    t.index ["chat_session_id", "state"], name: "index_pending_action_groups_on_chat_session_id_and_state"
    t.index ["chat_session_id"], name: "index_pending_action_groups_on_chat_session_id"
    t.index ["outcome_message_id"], name: "index_pending_action_groups_on_outcome_message_id"
    t.index ["repository_id"], name: "index_pending_action_groups_on_repository_id"
    t.index ["user_id"], name: "index_pending_action_groups_on_user_id"
  end

  create_table "pending_action_item_prerequisites", force: :cascade do |t|
    t.integer "pending_action_item_id", null: false
    t.integer "prerequisite_id", null: false
    t.datetime "created_at", null: false
    t.index ["pending_action_item_id", "prerequisite_id"], name: "idx_pending_action_item_prerequisites_unique", unique: true
    t.index ["prerequisite_id"], name: "index_pending_action_item_prerequisites_on_prerequisite_id"
  end

  create_table "pending_action_items", force: :cascade do |t|
    t.integer "chat_pending_action_id", null: false
    t.string "kind", null: false
    t.string "state", default: "pending", null: false
    t.string "capability", null: false
    t.integer "capability_version", default: 1, null: false
    t.string "operation"
    t.integer "operation_version"
    t.string "resource_type", null: false
    t.json "resource_scope", null: false
    t.json "normalized_arguments", null: false
    t.string "invocation_fingerprint"
    t.json "effects", null: false
    t.string "risk"
    t.string "classifier_confidence"
    t.json "policy_chain", null: false
    t.json "decisive_rule", null: false
    t.text "purpose"
    t.json "requested_durations", null: false
    t.string "selected_duration"
    t.string "decision_principal_type"
    t.integer "decision_principal_id"
    t.string "resulting_authority_type"
    t.integer "resulting_authority_id"
    t.datetime "decided_at"
    t.text "decision_reason"
    t.datetime "non_actionable_at"
    t.text "non_actionable_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_pending_action_id", "state"], name: "idx_pending_action_items_request_state"
    t.index ["chat_pending_action_id"], name: "index_pending_action_items_on_chat_pending_action_id"
    t.index ["decision_principal_type", "decision_principal_id"], name: "index_pending_action_items_on_decision_principal"
    t.index ["invocation_fingerprint"], name: "index_pending_action_items_on_invocation_fingerprint"
    t.index ["resulting_authority_type", "resulting_authority_id"], name: "index_pending_action_items_on_resulting_authority"
  end

  create_table "pending_action_occurrences", force: :cascade do |t|
    t.integer "chat_pending_action_id", null: false
    t.string "origin_type", null: false
    t.integer "origin_id", null: false
    t.json "metadata", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_pending_action_id", "origin_type", "origin_id"], name: "idx_pending_action_occurrences_unique_origin", unique: true
    t.index ["origin_type", "origin_id", "created_at"], name: "idx_pending_action_occurrences_origin_time"
    t.index ["origin_type", "origin_id"], name: "index_pending_action_occurrences_on_origin"
  end

  create_table "pending_action_transitions", force: :cascade do |t|
    t.integer "chat_pending_action_id", null: false
    t.integer "pending_action_item_id"
    t.integer "sequence", null: false
    t.string "event_type", null: false
    t.string "from_state"
    t.string "to_state", null: false
    t.string "actor_type"
    t.integer "actor_id"
    t.json "metadata", null: false
    t.datetime "created_at", null: false
    t.index ["actor_type", "actor_id"], name: "index_pending_action_transitions_on_actor"
    t.index ["chat_pending_action_id", "sequence"], name: "idx_pending_action_transitions_sequence", unique: true
    t.index ["chat_pending_action_id"], name: "index_pending_action_transitions_on_chat_pending_action_id"
    t.index ["pending_action_item_id", "created_at"], name: "idx_pending_action_item_transitions"
    t.index ["pending_action_item_id"], name: "index_pending_action_transitions_on_pending_action_item_id"
  end

  create_table "performance_log_events", force: :cascade do |t|
    t.datetime "occurred_at", null: false
    t.string "app_revision"
    t.string "event_name", null: false
    t.string "request_id"
    t.string "method", limit: 20
    t.string "path", limit: 500
    t.string "controller", limit: 200
    t.string "action", limit: 100
    t.string "phase", limit: 200
    t.string "name", limit: 200
    t.string "trace_id", limit: 100
    t.string "sql_fingerprint", limit: 1000
    t.float "duration_ms"
    t.integer "sql_count"
    t.float "sql_duration_ms"
    t.integer "slow_sql_count"
    t.json "payload", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["app_revision", "occurred_at", "id"], name: "idx_perf_events_revision_occurred_id"
    t.index ["event_name", "occurred_at"], name: "idx_perf_events_name_occurred"
    t.index ["occurred_at", "id"], name: "idx_perf_events_occurred_at_id"
  end

  create_table "permission_leases", force: :cascade do |t|
    t.integer "owner_user_id", null: false
    t.string "subject_selector_type", null: false
    t.string "subject_selector_id"
    t.integer "subject_repository_id"
    t.string "capability", null: false
    t.string "operation"
    t.string "resource_type", null: false
    t.json "resource_scope", null: false
    t.json "constraints", null: false
    t.json "effects", null: false
    t.string "duration_kind", null: false
    t.integer "chat_session_id"
    t.integer "job_id"
    t.string "invocation_fingerprint"
    t.string "source_type"
    t.integer "source_id"
    t.integer "issued_by_user_id", null: false
    t.integer "revoked_by_user_id"
    t.integer "max_uses"
    t.integer "used_count", default: 0, null: false
    t.datetime "expires_at"
    t.datetime "revoked_at"
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["capability", "operation", "revoked_at", "expires_at"], name: "idx_permission_leases_current_capability"
    t.index ["chat_session_id"], name: "index_permission_leases_on_chat_session_id"
    t.index ["issued_by_user_id"], name: "index_permission_leases_on_issued_by_user_id"
    t.index ["job_id"], name: "index_permission_leases_on_job_id"
    t.index ["owner_user_id", "subject_selector_type", "subject_selector_id", "revoked_at"], name: "idx_permission_leases_current_subject"
    t.index ["owner_user_id"], name: "index_permission_leases_on_owner_user_id"
    t.index ["revoked_by_user_id"], name: "index_permission_leases_on_revoked_by_user_id"
    t.index ["source_type", "source_id"], name: "index_permission_leases_on_source"
    t.index ["subject_repository_id", "revoked_at"], name: "idx_permission_leases_current_repository"
    t.index ["subject_repository_id"], name: "index_permission_leases_on_subject_repository_id"
  end

  create_table "permission_rule_audit_events", force: :cascade do |t|
    t.integer "permission_rule_id", null: false
    t.integer "sequence", null: false
    t.string "event_type", null: false
    t.integer "actor_user_id", null: false
    t.json "snapshot", null: false
    t.json "changed_fields", null: false
    t.datetime "created_at", null: false
    t.index ["actor_user_id", "created_at"], name: "idx_permission_rule_audits_actor"
    t.index ["actor_user_id"], name: "index_permission_rule_audit_events_on_actor_user_id"
    t.index ["permission_rule_id", "sequence"], name: "idx_permission_rule_audits_sequence", unique: true
    t.index ["permission_rule_id"], name: "index_permission_rule_audit_events_on_permission_rule_id"
  end

  create_table "permission_rules", force: :cascade do |t|
    t.integer "owner_user_id", null: false
    t.string "subject_selector_type", null: false
    t.string "subject_selector_id"
    t.json "subject_role_keys", null: false
    t.integer "subject_repository_id"
    t.string "capability", null: false
    t.string "operation"
    t.string "resource_type", null: false
    t.json "resource_scope", null: false
    t.string "policy", null: false
    t.json "constraints", null: false
    t.string "policy_layer", null: false
    t.string "source", null: false
    t.json "provenance", null: false
    t.boolean "dynamic_future_roles", default: false, null: false
    t.boolean "delegable", default: true, null: false
    t.text "rationale"
    t.integer "created_by_user_id", null: false
    t.integer "updated_by_user_id", null: false
    t.datetime "revoked_at"
    t.integer "revoked_by_user_id"
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["capability", "operation", "revoked_at"], name: "idx_permission_rules_current_capability"
    t.index ["created_by_user_id"], name: "index_permission_rules_on_created_by_user_id"
    t.index ["owner_user_id", "subject_selector_type", "subject_selector_id", "revoked_at"], name: "idx_permission_rules_current_subject"
    t.index ["owner_user_id"], name: "index_permission_rules_on_owner_user_id"
    t.index ["revoked_by_user_id"], name: "index_permission_rules_on_revoked_by_user_id"
    t.index ["subject_repository_id", "revoked_at"], name: "idx_permission_rules_current_repository"
    t.index ["subject_repository_id"], name: "index_permission_rules_on_subject_repository_id"
    t.index ["updated_by_user_id"], name: "index_permission_rules_on_updated_by_user_id"
  end

  create_table "planned_execution_overrides", force: :cascade do |t|
    t.integer "job_id", null: false
    t.integer "workflow_id"
    t.integer "user_id", null: false
    t.string "profile", null: false
    t.text "reason", null: false
    t.json "previous_placement", null: false
    t.json "replacement_placement", null: false
    t.string "provenance", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["job_id"], name: "index_planned_execution_overrides_on_job_id"
    t.index ["user_id"], name: "index_planned_execution_overrides_on_user_id"
    t.index ["workflow_id"], name: "index_planned_execution_overrides_on_workflow_id"
  end

  create_table "platform_identities", force: :cascade do |t|
    t.integer "user_id", null: false
    t.string "platform", null: false
    t.string "external_id", null: false
    t.string "external_handle"
    t.datetime "linked_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["platform", "external_id"], name: "index_platform_identities_on_platform_and_external_id", unique: true
    t.index ["user_id"], name: "index_platform_identities_on_user_id"
  end

  create_table "plugin_changes", force: :cascade do |t|
    t.string "plugin_name", null: false
    t.string "action", null: false
    t.integer "plugin_release_id"
    t.json "capability_manifest"
    t.string "status", null: false
    t.integer "staged_by_id", null: false
    t.integer "confirmed_by_id"
    t.datetime "confirmed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["confirmed_by_id"], name: "index_plugin_changes_on_confirmed_by_id"
    t.index ["plugin_name", "status"], name: "index_plugin_changes_on_plugin_name_and_status"
    t.index ["plugin_release_id"], name: "index_plugin_changes_on_plugin_release_id"
    t.index ["staged_by_id"], name: "index_plugin_changes_on_staged_by_id"
  end

  create_table "plugin_config_audit_events", force: :cascade do |t|
    t.string "plugin_name", limit: 191, null: false
    t.bigint "actor_user_id"
    t.string "actor_label", limit: 191
    t.string "source", limit: 16, null: false
    t.json "changed_keys"
    t.json "old_values"
    t.json "new_values"
    t.datetime "occurred_at", null: false
    t.datetime "created_at", null: false
    t.index ["occurred_at"], name: "idx_plugin_cfg_audit_time"
    t.index ["plugin_name", "occurred_at"], name: "idx_plugin_cfg_audit_plugin_time"
  end

  create_table "plugin_desired_states", force: :cascade do |t|
    t.integer "singleton_key", null: false
    t.bigint "revision", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "apply_revision"
    t.datetime "apply_requested_at"
    t.json "apply_processes"
    t.json "divergence_episodes"
    t.index ["singleton_key"], name: "index_plugin_desired_states_on_singleton_key", unique: true
  end

  create_table "plugin_installations", force: :cascade do |t|
    t.string "plugin_name", null: false
    t.bigint "plugin_release_id", null: false
    t.boolean "enabled_for_sync", default: true, null: false
    t.boolean "fleet_quarantined", default: false, null: false
    t.json "roles"
    t.datetime "desired_since", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["plugin_name"], name: "index_plugin_installations_on_plugin_name", unique: true
    t.index ["plugin_release_id"], name: "index_plugin_installations_on_plugin_release_id"
  end

  create_table "plugin_records", force: :cascade do |t|
    t.string "name", null: false
    t.boolean "enabled", default: true, null: false
    t.json "config", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "default_enabled", default: true, null: false
    t.boolean "disableable", default: true, null: false
    t.string "display_name"
    t.text "description"
    t.string "category"
    t.datetime "last_ticked_at"
    t.string "author"
    t.text "extension_points"
    t.boolean "ever_enabled", default: false, null: false
    t.boolean "experimental", default: false, null: false
    t.bigint "request_count", default: 0, null: false
    t.datetime "last_error_at"
    t.index ["name"], name: "index_plugin_records_on_name", unique: true
  end

  create_table "plugin_registries", force: :cascade do |t|
    t.string "name", null: false
    t.string "url", null: false
    t.boolean "enabled", default: true, null: false
    t.boolean "environment_managed", default: false, null: false
    t.datetime "removed_at"
    t.integer "created_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_by_id"], name: "index_plugin_registries_on_created_by_id"
    t.index ["name"], name: "index_plugin_registries_on_name", unique: true
    t.index ["url"], name: "index_plugin_registries_on_url", unique: true
  end

  create_table "plugin_releases", force: :cascade do |t|
    t.string "name", null: false
    t.string "version", null: false
    t.string "content_digest", null: false
    t.string "source", null: false
    t.string "trust_label", null: false
    t.bigint "uploaded_by_id"
    t.bigint "size_bytes", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "publisher_key_fingerprint"
    t.text "signature"
    t.integer "plugin_registry_id"
    t.index ["content_digest"], name: "index_plugin_releases_on_content_digest"
    t.index ["name", "version", "content_digest", "plugin_registry_id"], name: "idx_plugin_releases_identity", unique: true
    t.index ["plugin_registry_id"], name: "index_plugin_releases_on_plugin_registry_id"
    t.index ["publisher_key_fingerprint"], name: "index_plugin_releases_on_publisher_key_fingerprint"
    t.index ["uploaded_by_id"], name: "index_plugin_releases_on_uploaded_by_id"
  end

  create_table "pr_review_comments", force: :cascade do |t|
    t.integer "job_id", null: false
    t.string "pr_type", null: false
    t.string "comment_kind", null: false
    t.bigint "github_comment_id", null: false
    t.string "github_handle"
    t.string "attributed_to"
    t.boolean "actionable"
    t.text "body"
    t.datetime "actioned_at"
    t.string "actioned_by"
    t.datetime "comment_created_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "handling_workflow_id"
    t.string "handling_state"
    t.datetime "handling_started_at"
    t.datetime "handling_failed_at"
    t.string "handling_failure_reason"
    t.datetime "handled_at"
    t.datetime "ignored_at"
    t.string "path"
    t.string "side"
    t.integer "line"
    t.integer "start_line"
    t.integer "original_line"
    t.integer "original_start_line"
    t.string "classification_decision"
    t.string "classification_reason"
    t.string "classification_source"
    t.string "classifier_version"
    t.string "classification_error"
    t.boolean "qualified_for_workflow"
    t.string "qualification_gate"
    t.index ["actioned_at"], name: "index_pr_review_comments_on_actioned_at"
    t.index ["handling_state"], name: "index_pr_review_comments_on_handling_state"
    t.index ["handling_workflow_id"], name: "index_pr_review_comments_on_handling_workflow_id"
    t.index ["job_id", "actionable", "attributed_to", "handling_state", "comment_created_at", "id"], name: "idx_pr_review_comments_pending_feedback"
    t.index ["job_id", "pr_type", "comment_kind", "github_comment_id"], name: "index_pr_review_comments_uniqueness", unique: true
    t.index ["job_id"], name: "index_pr_review_comments_on_job_id"
  end

  create_table "preview_capability_grants", force: :cascade do |t|
    t.integer "user_id", null: false
    t.integer "chat_session_id", null: false
    t.integer "repository_id"
    t.integer "preview_panel_id", null: false
    t.string "viewer_id", limit: 32
    t.string "capability", limit: 32, null: false
    t.string "scope_key", limit: 512, null: false
    t.string "duration", limit: 16, null: false
    t.datetime "expires_at"
    t.datetime "consumed_at"
    t.datetime "revoked_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_session_id"], name: "index_preview_capability_grants_on_chat_session_id"
    t.index ["preview_panel_id", "viewer_id"], name: "idx_preview_capability_grants_viewer"
    t.index ["repository_id"], name: "index_preview_capability_grants_on_repository_id"
    t.index ["user_id", "capability", "duration", "revoked_at"], name: "idx_preview_capability_grants_lookup"
    t.index ["user_id"], name: "index_preview_capability_grants_on_user_id"
  end

  create_table "preview_environments", force: :cascade do |t|
    t.integer "job_id"
    t.string "state", default: "starting", null: false
    t.integer "port"
    t.string "internal_host"
    t.string "workspace_path"
    t.datetime "expires_at"
    t.datetime "last_activity_at"
    t.text "error_message"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "repository_id"
    t.string "error_reason"
    t.string "project_id"
    t.string "active_owner_key"
    t.string "failed_phase", limit: 32
    t.index ["active_owner_key"], name: "idx_preview_environments_active_owner_key_unique", unique: true
    t.index ["expires_at"], name: "index_preview_environments_on_expires_at"
    t.index ["job_id", "created_at", "id"], name: "idx_preview_environments_job_latest"
    t.index ["job_id", "project_id", "created_at", "id"], name: "idx_preview_environments_job_project_latest"
    t.index ["job_id", "state", "created_at", "id"], name: "idx_preview_environments_job_state_latest"
    t.index ["job_id"], name: "index_preview_environments_on_job_id"
    t.index ["job_id"], name: "index_preview_environments_on_job_id_active", where: "state IN ('starting','seeding','running','stopping')"
    t.index ["repository_id", "created_at", "id"], name: "idx_preview_environments_repository_latest"
    t.index ["repository_id", "created_at"], name: "index_preview_environments_on_repository_id_and_created_at"
    t.index ["repository_id"], name: "index_preview_environments_on_repository_id"
    t.index ["state"], name: "index_preview_environments_on_state"
  end

  create_table "preview_panel_versions", force: :cascade do |t|
    t.integer "preview_panel_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "entry_file", default: "index.html", null: false
    t.integer "file_count", null: false
    t.string "entry_viewer_kind", null: false
    t.string "source_revision", limit: 128
    t.index ["preview_panel_id"], name: "index_preview_panel_versions_on_preview_panel_id"
  end

  create_table "preview_panels", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.string "title", null: false
    t.string "state", default: "open", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "visibility", default: "private", null: false
    t.string "source_kind", limit: 32, default: "mockup", null: false
    t.string "source_path", limit: 1024
    t.index ["chat_session_id"], name: "index_preview_panels_on_chat_session_id"
    t.index ["state"], name: "index_preview_panels_on_state"
  end

  create_table "provider_accounts", force: :cascade do |t|
    t.integer "user_id", null: false
    t.string "public_id", limit: 36, null: false
    t.string "provider_key", limit: 64, null: false
    t.string "label", limit: 100
    t.string "authentication_kind", limit: 64, null: false
    t.text "credential_payload", null: false
    t.boolean "enabled", default: true, null: false
    t.integer "position", default: 0, null: false
    t.decimal "weight", precision: 8, scale: 3
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.decimal "proactive_pause_threshold", precision: 5, scale: 2
    t.integer "credential_generation", default: 1, null: false
    t.integer "recovered_credential_generation", default: 0, null: false
    t.integer "max_concurrent_runs"
    t.index ["public_id"], name: "index_provider_accounts_on_public_id", unique: true
    t.index ["user_id", "provider_key", "enabled", "position"], name: "idx_provider_accounts_enabled_order"
    t.index ["user_id", "provider_key", "label"], name: "idx_provider_accounts_user_provider_label", unique: true
    t.index ["user_id", "provider_key", "position"], name: "idx_provider_accounts_user_provider_position", unique: true
    t.index ["user_id"], name: "index_provider_accounts_on_user_id"
  end

  create_table "provider_availability_evidences", force: :cascade do |t|
    t.integer "user_id", null: false
    t.integer "run_id"
    t.integer "chat_session_id"
    t.integer "chat_message_id"
    t.string "provider", limit: 32, null: false
    t.string "account_id", limit: 128
    t.string "model", limit: 100
    t.string "status", limit: 64, null: false
    t.string "source", limit: 64, null: false
    t.datetime "observed_at", null: false
    t.integer "http_status"
    t.json "details"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "repair_status", limit: 32
    t.text "repair_reason"
    t.datetime "repaired_at"
    t.integer "repaired_by_user_id"
    t.integer "credential_generation"
    t.index ["chat_message_id"], name: "index_provider_availability_evidences_on_chat_message_id"
    t.index ["chat_session_id"], name: "index_provider_availability_evidences_on_chat_session_id"
    t.index ["provider", "status", "observed_at"], name: "idx_provider_evidence_provider_status_observed"
    t.index ["provider", "status", "repair_status", "observed_at"], name: "idx_provider_evidence_circuit_repair"
    t.index ["repaired_by_user_id"], name: "index_provider_availability_evidences_on_repaired_by_user_id"
    t.index ["run_id"], name: "index_provider_availability_evidences_on_run_id"
    t.index ["user_id", "provider", "account_id", "model", "observed_at"], name: "idx_provider_evidence_scope_observed"
    t.index ["user_id", "provider", "account_id", "observed_at", "id"], name: "idx_provider_evidence_account_recent"
    t.index ["user_id", "provider", "observed_at", "id"], name: "idx_provider_evidence_provider_recent"
    t.index ["user_id", "provider", "source", "observed_at", "id"], name: "idx_provider_evidence_user_provider_source_recent"
    t.index ["user_id", "provider", "status", "observed_at", "id"], name: "idx_provider_evidence_user_provider_status_recent"
    t.index ["user_id", "provider", "status", "repair_status", "observed_at", "id"], name: "idx_provider_evidence_user_status_repair_recent"
    t.index ["user_id"], name: "index_provider_availability_evidences_on_user_id"
  end

  create_table "provider_probes", force: :cascade do |t|
    t.integer "user_id", null: false
    t.string "provider", null: false
    t.string "worker_os", null: false
    t.string "state", default: "queued", null: false
    t.string "result_code"
    t.string "provider_error_code"
    t.json "details"
    t.datetime "started_at"
    t.datetime "finished_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["user_id", "created_at"], name: "index_provider_probes_on_user_id_and_created_at"
    t.index ["user_id"], name: "index_provider_probes_on_user_id"
  end

  create_table "provider_reservation_locks", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.index ["user_id"], name: "index_provider_reservation_locks_on_user_id", unique: true
  end

  create_table "provider_routing_holds", force: :cascade do |t|
    t.integer "workflow_id", null: false
    t.integer "step_id"
    t.integer "provider_routing_rule_id"
    t.string "status", default: "active", null: false
    t.string "resumption_mode", null: false
    t.text "reason"
    t.json "condition_evidence", null: false
    t.json "matched_scope", null: false
    t.datetime "next_reevaluation_at"
    t.datetime "released_at"
    t.integer "released_by_user_id"
    t.text "release_reason"
    t.string "release_kind"
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.virtual "active_workflow_id", type: :bigint, as: "CASE WHEN status = 'active' THEN workflow_id ELSE NULL END", stored: true
    t.index ["active_workflow_id"], name: "idx_provider_routing_holds_active_workflow_id", unique: true
    t.index ["provider_routing_rule_id"], name: "index_provider_routing_holds_on_provider_routing_rule_id"
    t.index ["released_by_user_id"], name: "index_provider_routing_holds_on_released_by_user_id"
    t.index ["status", "next_reevaluation_at"], name: "idx_provider_routing_holds_wakeup"
    t.index ["step_id"], name: "index_provider_routing_holds_on_step_id"
    t.index ["workflow_id"], name: "index_provider_routing_holds_on_workflow_id"
  end

  create_table "provider_routing_rules", force: :cascade do |t|
    t.string "scope_type", limit: 32, null: false
    t.bigint "scope_id", null: false
    t.string "task_key", null: false
    t.json "candidates", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.bigint "repository_id"
    t.bigint "job_id"
    t.integer "position", null: false
    t.json "trigger", null: false
    t.json "conditions", null: false
    t.json "action", null: false
    t.boolean "enabled", default: true, null: false
    t.index ["job_id"], name: "index_provider_routing_rules_on_job_id"
    t.index ["repository_id"], name: "index_provider_routing_rules_on_repository_id"
    t.index ["scope_type", "scope_id", "position"], name: "idx_provider_routing_rules_scope_position_unique", unique: true
    t.index ["user_id"], name: "index_provider_routing_rules_on_user_id"
  end

  create_table "provider_sessions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "provider", default: "claude", null: false
    t.integer "resumable_id"
    t.string "resumable_type"
    t.integer "run_id"
    t.string "session_id", null: false
    t.text "transcript_jsonl", limit: 67108864
    t.datetime "updated_at", null: false
    t.json "normalized_messages"
    t.boolean "transcript_pruned", default: false, null: false
    t.integer "provider_account_id"
    t.index ["created_at"], name: "index_provider_sessions_on_created_at"
    t.index ["provider_account_id"], name: "index_provider_sessions_on_provider_account_id"
    t.index ["resumable_type", "resumable_id"], name: "index_provider_sessions_on_resumable", unique: true
    t.index ["resumable_type", "updated_at", "resumable_id"], name: "index_provider_sessions_on_resumable_type_updated_at"
    t.index ["run_id"], name: "index_provider_sessions_on_run_id", unique: true
    t.index ["session_id"], name: "index_provider_sessions_on_session_id"
  end

  create_table "recovery_interventions", force: :cascade do |t|
    t.integer "job_id", null: false
    t.integer "source_workflow_id"
    t.integer "source_step_id"
    t.integer "source_run_id"
    t.integer "resulting_workflow_id"
    t.integer "resulting_step_id"
    t.integer "resulting_run_id"
    t.string "source_loop_id"
    t.string "resulting_loop_id"
    t.string "actor_type", null: false
    t.integer "actor_id"
    t.string "actor_display"
    t.string "origin", null: false
    t.string "action", null: false
    t.string "recovery_kind", null: false
    t.string "recovery_mode", null: false
    t.text "reason"
    t.text "guidance"
    t.string "source_revision"
    t.string "resulting_revision"
    t.string "failure_classification"
    t.json "failure_evidence"
    t.datetime "performed_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["job_id", "performed_at"], name: "idx_recovery_interventions_job_time"
    t.index ["resulting_workflow_id"], name: "index_recovery_interventions_on_resulting_workflow_id"
    t.index ["source_workflow_id"], name: "index_recovery_interventions_on_source_workflow_id"
  end

  create_table "ref_movement_actions", force: :cascade do |t|
    t.bigint "repository_id", null: false
    t.bigint "job_id"
    t.bigint "requested_by_user_id", null: false
    t.string "action_name", limit: 64, null: false
    t.string "source_kind", limit: 32
    t.string "source_ref"
    t.bigint "target_repository_id"
    t.string "target_kind", limit: 32
    t.string "target_ref"
    t.boolean "target_inferred", default: false, null: false
    t.string "mode", limit: 32
    t.json "grade_phases"
    t.string "state", limit: 32, default: "blocked", null: false
    t.string "blocked_reason"
    t.bigint "workflow_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["action_name"], name: "index_ref_movement_actions_on_action_name"
    t.index ["job_id"], name: "index_ref_movement_actions_on_job_id"
    t.index ["repository_id"], name: "index_ref_movement_actions_on_repository_id"
    t.index ["requested_by_user_id"], name: "index_ref_movement_actions_on_requested_by_user_id"
    t.index ["target_repository_id"], name: "index_ref_movement_actions_on_target_repository_id"
    t.index ["workflow_id"], name: "index_ref_movement_actions_on_workflow_id"
  end

  create_table "repair_ladder_cursors", force: :cascade do |t|
    t.integer "job_id", null: false
    t.string "agent_provider", null: false
    t.string "problem_code", null: false
    t.integer "rung_index", default: 0, null: false
    t.integer "waits_used", default: 0, null: false
    t.string "canonical_code"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["job_id", "agent_provider", "problem_code"], name: "idx_repair_ladder_cursors_scope", unique: true
  end

  create_table "repositories", force: :cascade do |t|
    t.boolean "approval_propagates_to_github", default: true
    t.datetime "archived_at"
    t.string "auto_approve_mode", default: "never", null: false
    t.boolean "auto_merge_enabled", default: false, null: false
    t.datetime "created_at", null: false
    t.string "default_branch", default: "main", null: false
    t.bigint "github_owner_id"
    t.bigint "github_repository_id"
    t.integer "installation_id"
    t.text "last_poll_error"
    t.datetime "last_poll_started_at"
    t.string "last_poll_status"
    t.string "name", null: false, collation: "NOCASE"
    t.string "owner", null: false, collation: "NOCASE"
    t.boolean "polling_enabled", default: true, null: false
    t.boolean "pr_cost_footer_enabled", default: false, null: false
    t.boolean "prepare_enabled", default: true, null: false
    t.string "trigger_label", default: "syrus", null: false
    t.boolean "trust_clean_rebase_grade", default: false, null: false
    t.datetime "updated_at", null: false
    t.string "upstream_default_branch"
    t.string "upstream_name"
    t.string "upstream_owner"
    t.integer "user_id"
    t.bigint "upstream_repository_id"
    t.string "review_policy", default: "self", null: false
    t.string "feedback_policy", default: "confirm", null: false
    t.integer "fork_pr_grace_period_hours", default: 24, null: false
    t.integer "upstream_pr_grace_period_days", default: 7, null: false
    t.boolean "treat_grader_timeouts_as_failures", default: false, null: false
    t.boolean "fork_auto_sync_enabled", default: false, null: false
    t.string "epic_dependency_policy", default: "linear", null: false
    t.boolean "external_pr_ingestion_enabled", default: false, null: false
    t.integer "untagged_open_issue_count", default: 0, null: false
    t.datetime "untagged_open_issues_checked_at"
    t.string "risk_profile", default: "production", null: false
    t.json "plugin_signals"
    t.datetime "plugin_signals_observed_at"
    t.boolean "distributed_workflow_dag_enabled", default: false, null: false
    t.boolean "known_flaky_failure_dismissal_enabled", default: false, null: false
    t.float "known_flaky_failure_min_score"
    t.boolean "new_test_flakiness_gate_enabled", default: false, null: false
    t.integer "new_test_flakiness_gate_repeats"
    t.boolean "isolated_repro_dismissal_enabled", default: false, null: false
    t.json "poll_issue_errors"
    t.datetime "last_full_poll_at"
    t.json "poll_external_pr_errors"
    t.string "vcs", default: "git", null: false
    t.boolean "ci_repair_enabled", default: true, null: false
    t.datetime "github_issues_synced_at"
    t.datetime "github_issues_full_synced_at"
    t.string "pr_check_gate", default: "all", null: false
    t.boolean "land_on_inherited_check_failure", default: false, null: false
    t.integer "landing_concurrency", default: 1, null: false
    t.string "question_eagerness"
    t.integer "question_answer_timeout_seconds"
    t.json "worker_environment_requirements"
    t.index ["archived_at"], name: "index_repositories_on_archived_at"
    t.index ["github_owner_id"], name: "index_repositories_on_github_owner_id"
    t.index ["github_repository_id"], name: "index_repositories_on_github_repository_id"
    t.index ["installation_id"], name: "index_repositories_on_installation_id"
    t.index ["owner", "name"], name: "index_repositories_on_owner_and_name", unique: true
    t.index ["upstream_repository_id"], name: "index_repositories_on_upstream_repository_id"
    t.index ["user_id"], name: "index_repositories_on_user_id"
    t.index ["vcs", "archived_at", "id"], name: "idx_repositories_vcs_active_scan"
  end

  create_table "repository_config_issues", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.string "kind", limit: 40, null: false
    t.string "state", limit: 16, default: "open", null: false
    t.json "evidence"
    t.datetime "detected_at"
    t.datetime "last_probed_at"
    t.datetime "cleared_at"
    t.string "last_probe_code", limit: 60
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["repository_id", "kind"], name: "idx_repository_config_issues_kind", unique: true
  end

  create_table "repository_execution_probes", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.integer "requested_by_id", null: false
    t.string "status", default: "queued", null: false
    t.string "revision"
    t.json "result", null: false
    t.datetime "started_at"
    t.datetime "completed_at"
    t.boolean "warning_override", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "in_flight", default: true
    t.index ["repository_id", "in_flight"], name: "idx_repository_execution_probes_single_flight", unique: true
    t.index ["repository_id"], name: "index_repository_execution_probes_on_repository_id"
    t.index ["requested_by_id"], name: "index_repository_execution_probes_on_requested_by_id"
  end

  create_table "repository_final_approvers", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.integer "user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["repository_id", "user_id"], name: "index_repo_final_approvers_on_repository_and_user", unique: true
    t.index ["repository_id"], name: "index_repository_final_approvers_on_repository_id"
    t.index ["user_id"], name: "index_repository_final_approvers_on_user_id"
  end

  create_table "repository_memberships", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.integer "user_id", null: false
    t.string "role", default: "read", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "installation_id"
    t.string "github_permission_mismatch_reason"
    t.datetime "github_permission_mismatch_checked_at"
    t.index ["installation_id"], name: "index_repository_memberships_on_installation_id"
    t.index ["repository_id", "user_id"], name: "index_repository_memberships_on_repository_id_and_user_id", unique: true
    t.index ["repository_id"], name: "index_repository_memberships_on_repository_id"
    t.index ["user_id"], name: "index_repository_memberships_on_user_id"
  end

  create_table "repository_preview_preferences", force: :cascade do |t|
    t.integer "user_id", null: false
    t.integer "repository_id", null: false
    t.string "mode", limit: 16, default: "ask", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["repository_id"], name: "index_repository_preview_preferences_on_repository_id"
    t.index ["user_id", "repository_id"], name: "idx_repository_preview_preferences_owner", unique: true
    t.index ["user_id"], name: "index_repository_preview_preferences_on_user_id"
  end

  create_table "retention_archives", force: :cascade do |t|
    t.string "retention_key", null: false
    t.datetime "pruned_before", null: false
    t.integer "row_count", null: false
    t.bigint "byte_size", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["retention_key", "pruned_before"], name: "index_retention_archives_on_retention_key_and_pruned_before"
  end

  create_table "retention_policy_settings", force: :cascade do |t|
    t.string "retention_key", null: false
    t.bigint "retention_seconds"
    t.boolean "archive_before_delete"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["retention_key"], name: "index_retention_policy_settings_on_retention_key", unique: true
  end

  create_table "review_evidences", force: :cascade do |t|
    t.integer "run_id", null: false
    t.integer "workflow_id", null: false
    t.integer "step_id", null: false
    t.string "review_kind", null: false
    t.string "provider", null: false
    t.string "model"
    t.string "reviewer_type"
    t.bigint "reviewer_id"
    t.string "reviewed_base_sha", null: false
    t.string "reviewed_head_sha", null: false
    t.string "canonical_diff_sha256", null: false
    t.string "prompt_version", null: false
    t.string "checklist_version", null: false
    t.string "tool_policy_version", null: false
    t.string "state", default: "pending", null: false
    t.datetime "submitted_at"
    t.datetime "stale_at"
    t.datetime "failed_at"
    t.string "terminal_failure_code"
    t.json "terminal_failure_details"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.json "target_envelope"
    t.json "target_snapshot"
    t.json "context_envelope"
    t.json "persistence_envelope"
    t.index ["reviewer_type", "reviewer_id"], name: "index_review_evidences_on_reviewer_type_and_reviewer_id"
    t.index ["run_id"], name: "index_review_evidences_on_run_id", unique: true
    t.index ["step_id"], name: "index_review_evidences_on_step_id"
    t.index ["workflow_id", "review_kind", "state"], name: "idx_on_workflow_id_review_kind_state_8f0cb545b5"
    t.index ["workflow_id"], name: "index_review_evidences_on_workflow_id"
  end

  create_table "run_checkpoints", force: :cascade do |t|
    t.integer "run_id", null: false
    t.integer "workflow_id", null: false
    t.integer "step_id", null: false
    t.integer "job_id", null: false
    t.integer "repository_id", null: false
    t.integer "user_id", null: false
    t.string "step_kind", null: false
    t.string "commit_sha", null: false
    t.string "base_sha"
    t.string "remote_ref", null: false
    t.string "status", default: "pending", null: false
    t.text "error_message"
    t.datetime "published_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["job_id", "created_at"], name: "idx_run_checkpoints_job_created"
    t.index ["remote_ref"], name: "idx_run_checkpoints_remote_ref_unique", unique: true
    t.index ["repository_id", "created_at"], name: "idx_run_checkpoints_repository_created"
    t.index ["run_id"], name: "idx_run_checkpoints_run_unique", unique: true
    t.index ["workflow_id", "step_id"], name: "idx_run_checkpoints_workflow_step"
  end

  create_table "run_diagnostics", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.text "environment_snapshot"
    t.text "error_backtrace"
    t.string "error_class", null: false
    t.text "error_message"
    t.text "git_snapshot"
    t.text "repo_snapshot"
    t.integer "run_id", null: false
    t.datetime "updated_at", null: false
    t.string "problem_code"
    t.json "problem_evidence"
    t.string "problem_provenance", limit: 32
    t.string "failure_fingerprint_v1", limit: 16
    t.index ["created_at"], name: "index_run_diagnostics_on_created_at"
    t.index ["problem_code"], name: "index_run_diagnostics_on_problem_code"
    t.index ["run_id"], name: "index_run_diagnostics_on_run_id", unique: true
  end

  create_table "run_diffs", force: :cascade do |t|
    t.bigint "run_id", null: false
    t.text "agent_diff", limit: 16777215
    t.text "step_agent_diff", limit: 16777215
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["run_id"], name: "index_run_diffs_on_run_id", unique: true
  end

  create_table "run_failure_classifications", force: :cascade do |t|
    t.string "classification", null: false
    t.datetime "classified_at"
    t.text "classifier_inputs"
    t.decimal "confidence", precision: 5, scale: 4
    t.datetime "created_at", null: false
    t.text "diagnostic_summary"
    t.text "reason"
    t.boolean "retryable", null: false
    t.integer "run_id", null: false
    t.datetime "updated_at", null: false
    t.string "repair_status", limit: 32
    t.text "repair_reason"
    t.datetime "repaired_at"
    t.integer "repaired_by_user_id"
    t.string "provenance", limit: 32
    t.json "problem_evidence"
    t.string "failure_fingerprint_v1", limit: 16
    t.index ["classification", "repair_status", "classified_at"], name: "idx_run_failure_circuit_repair"
    t.index ["classification"], name: "index_run_failure_classifications_on_classification"
    t.index ["classified_at"], name: "index_run_failure_classifications_on_classified_at"
    t.index ["repaired_by_user_id"], name: "index_run_failure_classifications_on_repaired_by_user_id"
    t.index ["retryable"], name: "index_run_failure_classifications_on_retryable"
    t.index ["run_id"], name: "index_run_failure_classifications_on_run_id", unique: true
  end

  create_table "run_health_snapshots", force: :cascade do |t|
    t.integer "agent_diff_bytes"
    t.string "agent_outcome"
    t.integer "agent_turns"
    t.boolean "branch_on_origin"
    t.text "claude_process_info"
    t.boolean "claude_process_running"
    t.datetime "created_at", null: false
    t.string "head_sha"
    t.string "health_status"
    t.integer "heartbeat_age_seconds"
    t.text "hint"
    t.datetime "last_heartbeat_at"
    t.datetime "last_log_at"
    t.text "last_log_preview"
    t.integer "log_count"
    t.boolean "mcp_sidecar_alive"
    t.integer "run_id", null: false
    t.string "run_state", null: false
    t.text "sq_error_backtrace"
    t.text "sq_error_class"
    t.text "sq_error_message"
    t.string "sq_job_state"
    t.datetime "updated_at", null: false
    t.boolean "worktree_exists"
    t.text "worktree_git_status"
    t.text "worktree_recent_commits"
    t.index ["created_at"], name: "index_run_health_snapshots_on_created_at"
    t.index ["run_id", "created_at", "id"], name: "idx_run_health_snapshots_run_created"
    t.index ["run_id", "id"], name: "idx_run_health_snapshots_run_latest"
    t.index ["run_id"], name: "index_run_health_snapshots_on_run_id"
  end

  create_table "run_resource_summaries", force: :cascade do |t|
    t.bigint "run_id", null: false
    t.bigint "job_id", null: false
    t.bigint "workflow_id"
    t.bigint "step_id"
    t.bigint "repository_id"
    t.bigint "user_id", null: false
    t.string "agent_provider", limit: 64, null: false
    t.string "trigger_kind", limit: 64, null: false
    t.string "step_kind", limit: 64
    t.string "grader_name", limit: 128
    t.string "hostname", limit: 255
    t.datetime "started_at"
    t.datetime "finished_at"
    t.float "duration_seconds"
    t.integer "host_sample_count", default: 0, null: false
    t.string "host_sample_confidence", limit: 32, null: false
    t.float "host_usage_avg_cpu_used_percent"
    t.float "host_usage_max_cpu_used_percent"
    t.float "host_pressure_avg_cpu_some_percent"
    t.float "host_pressure_max_cpu_some_percent"
    t.float "host_usage_avg_memory_used_percent"
    t.float "host_usage_max_memory_used_percent"
    t.float "host_pressure_avg_io_some_percent"
    t.float "host_pressure_max_io_some_percent"
    t.float "host_usage_max_data_root_used_percent"
    t.integer "spawned_process_count", default: 0, null: false
    t.integer "command_span_count", default: 0, null: false
    t.string "host_pressure_level", limit: 32, null: false
    t.json "host_pressure_reasons", null: false
    t.boolean "retention_limited", default: false, null: false
    t.integer "summary_version", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "process_attributed_sample_count", default: 0, null: false
    t.float "process_attributed_duration_seconds"
    t.float "process_attributed_cpu_seconds"
    t.float "process_attributed_cpu_percent"
    t.bigint "process_attributed_memory_bytes"
    t.bigint "process_attributed_io_bytes"
    t.string "process_attribution_method", limit: 64, default: "unknown", null: false
    t.integer "process_attribution_version", default: 1, null: false
    t.string "process_attribution_confidence", limit: 32, default: "unknown", null: false
    t.integer "process_sample_count", default: 0, null: false
    t.float "process_cpu_time_seconds"
    t.float "process_wall_time_seconds"
    t.bigint "process_max_rss_bytes"
    t.bigint "process_read_io_bytes"
    t.bigint "process_write_io_bytes"
    t.integer "process_descendant_process_count", default: 0, null: false
    t.json "process_exit_statuses"
    t.string "process_attribution_unavailable_reason", limit: 255
    t.boolean "process_resource_fallback", default: false, null: false
    t.index ["hostname", "started_at"], name: "idx_run_resource_summaries_host_started"
    t.index ["job_id"], name: "index_run_resource_summaries_on_job_id"
    t.index ["process_attributed_duration_seconds", "created_at"], name: "idx_run_resource_summaries_process_duration_created"
    t.index ["repository_id", "step_kind", "created_at"], name: "idx_run_resource_summaries_repo_step_created"
    t.index ["retention_limited", "created_at", "id"], name: "idx_run_resource_summaries_refresh_created"
    t.index ["retention_limited", "finished_at", "id"], name: "idx_run_resource_summaries_refresh_finished"
    t.index ["run_id"], name: "index_run_resource_summaries_on_run_id", unique: true
    t.index ["workflow_id"], name: "index_run_resource_summaries_on_workflow_id"
  end

  create_table "runs", force: :cascade do |t|
    t.string "agent_outcome"
    t.text "agent_pr_body"
    t.string "agent_pr_title"
    t.string "agent_provider", default: "claude", null: false
    t.datetime "agent_slot_deferred_at"
    t.datetime "agent_slot_waiting_since"
    t.text "agent_summary"
    t.integer "agent_turns"
    t.bigint "cache_creation_input_tokens"
    t.bigint "cache_read_input_tokens"
    t.decimal "cost_usd", precision: 12, scale: 6
    t.datetime "created_at", null: false
    t.datetime "finished_at"
    t.string "head_sha"
    t.bigint "input_tokens"
    t.integer "iteration", default: 1, null: false
    t.integer "job_id", null: false
    t.datetime "last_heartbeat_at"
    t.bigint "output_tokens"
    t.string "parent_session_id"
    t.text "prompt"
    t.datetime "started_at"
    t.string "state", default: "queued", null: false
    t.integer "step_id"
    t.string "trigger_kind", null: false
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.string "base_sha"
    t.string "live_session_id"
    t.string "skill_source"
    t.string "skill_resolved_path"
    t.string "skill_resolved_class"
    t.datetime "effective_at", null: false
    t.string "model"
    t.string "effort_level"
    t.bigint "entity_revision", default: 0, null: false
    t.datetime "coworker_wake_enqueued_at"
    t.integer "provider_account_id"
    t.json "artifacts"
    t.integer "execution_attempt", default: 0, null: false
    t.string "app_revision", limit: 255
    t.integer "provider_credential_generation"
    t.index ["agent_provider", "cost_usd"], name: "idx_runs_spending_provider_cost"
    t.index ["agent_provider", "created_at", "cost_usd"], name: "idx_runs_spending_provider_window"
    t.index ["agent_provider", "state", "finished_at"], name: "idx_runs_provider_state_finished"
    t.index ["cost_usd", "created_at"], name: "idx_runs_spending_top_cost"
    t.index ["created_at", "cost_usd"], name: "index_runs_on_created_at_and_cost_usd"
    t.index ["created_at", "job_id", "cost_usd"], name: "idx_runs_spending_window_jobs"
    t.index ["effective_at", "id"], name: "idx_runs_effective_latest"
    t.index ["finished_at", "created_at", "id"], name: "idx_runs_active_created"
    t.index ["job_id", "cost_usd"], name: "idx_runs_job_cost"
    t.index ["job_id", "created_at", "id"], name: "idx_runs_job_latest"
    t.index ["job_id", "id"], name: "idx_runs_job_id_id"
    t.index ["job_id", "state", "updated_at"], name: "idx_runs_job_state_updated_for_repository_detail"
    t.index ["job_id", "state"], name: "index_runs_on_job_id_and_state"
    t.index ["job_id"], name: "index_runs_on_job_id"
    t.index ["parent_session_id"], name: "index_runs_on_parent_session_id"
    t.index ["provider_account_id"], name: "index_runs_on_provider_account_id"
    t.index ["started_at", "id"], name: "idx_runs_started_latest"
    t.index ["state", "agent_provider", "finished_at", "updated_at", "id"], name: "idx_runs_provider_failed_recent"
    t.index ["state", "agent_slot_deferred_at"], name: "idx_runs_agent_slot_waiters"
    t.index ["state", "finished_at", "step_id"], name: "idx_runs_throughput_state_finished"
    t.index ["state", "finished_at"], name: "idx_runs_state_finished_at"
    t.index ["state", "job_id", "updated_at"], name: "idx_runs_state_job_updated"
    t.index ["state", "last_heartbeat_at"], name: "index_runs_on_state_and_last_heartbeat_at"
    t.index ["state", "started_at", "id"], name: "idx_runs_state_started_id"
    t.index ["state", "step_id"], name: "idx_runs_state_step_id"
    t.index ["state", "updated_at", "id"], name: "idx_runs_state_updated_id"
    t.index ["step_id", "created_at", "id"], name: "idx_runs_step_created"
    t.index ["step_id", "state", "created_at", "id"], name: "idx_runs_step_state_created_latest"
    t.index ["step_id", "state", "finished_at", "id"], name: "idx_runs_step_state_finished_for_throughput"
    t.index ["step_id", "state", "id"], name: "idx_runs_step_state_id"
    t.index ["step_id"], name: "index_runs_on_step_id"
    t.index ["trigger_kind", "id"], name: "idx_runs_trigger_kind_id"
    t.index ["user_id", "agent_provider", "finished_at", "updated_at", "id"], name: "idx_runs_provider_latest_finished"
    t.index ["user_id", "agent_provider", "state", "finished_at", "updated_at", "id"], name: "idx_runs_user_provider_state_recent"
    t.index ["user_id", "agent_provider", "state", "finished_at"], name: "idx_runs_user_provider_state_finished"
    t.index ["user_id", "created_at", "cost_usd"], name: "idx_runs_spending_user_window"
    t.index ["user_id", "state", "agent_provider", "finished_at", "updated_at", "id"], name: "idx_runs_user_state_provider_recent"
    t.index ["user_id"], name: "index_runs_on_user_id"
  end

  create_table "runtime_control_leases", force: :cascade do |t|
    t.integer "runtime_session_id", null: false
    t.string "owner", default: "none", null: false
    t.string "owner_ref"
    t.string "mode", null: false
    t.string "state", default: "active", null: false
    t.text "reason"
    t.text "cancel_reason"
    t.datetime "acquired_at"
    t.datetime "expires_at"
    t.datetime "released_at"
    t.boolean "cancellable", default: true, null: false
    t.string "active_group_key"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["active_group_key"], name: "idx_runtime_control_leases_active_group_key_unique", unique: true
    t.index ["runtime_session_id", "mode", "state"], name: "index_runtime_control_leases_on_session_mode_state"
    t.index ["runtime_session_id", "state"], name: "index_runtime_control_leases_on_runtime_session_id_and_state"
    t.index ["runtime_session_id"], name: "index_runtime_control_leases_on_runtime_session_id"
  end

  create_table "runtime_image_audit_events", force: :cascade do |t|
    t.bigint "runtime_image_id"
    t.bigint "runtime_image_namespace_id"
    t.string "event_type", limit: 64, null: false
    t.string "outcome", limit: 32, null: false
    t.string "digest", limit: 191
    t.string "actor", limit: 100
    t.json "details"
    t.datetime "occurred_at", null: false
    t.datetime "created_at", null: false
    t.index ["event_type", "occurred_at"], name: "idx_ri_audit_type_time"
    t.index ["occurred_at"], name: "idx_ri_audit_time"
    t.index ["runtime_image_id", "occurred_at"], name: "idx_ri_audit_image_time"
  end

  create_table "runtime_image_build_attempts", force: :cascade do |t|
    t.bigint "runtime_image_build_request_id", null: false
    t.integer "number", null: false
    t.string "state", limit: 24, default: "building", null: false
    t.string "worker_hostname", limit: 191
    t.datetime "lease_expires_at"
    t.datetime "started_at", null: false
    t.datetime "finished_at"
    t.string "error_code", limit: 64
    t.string "error_message", limit: 500
    t.boolean "retryable", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "execution_started_at"
    t.datetime "publication_started_at"
    t.index ["runtime_image_build_request_id", "number"], name: "idx_ri_build_attempts_number", unique: true
    t.index ["state", "lease_expires_at"], name: "idx_ri_build_attempts_lease"
  end

  create_table "runtime_image_build_evidences", force: :cascade do |t|
    t.bigint "runtime_image_build_request_id", null: false
    t.bigint "runtime_image_build_attempt_id", null: false
    t.bigint "runtime_image_id"
    t.string "outcome", limit: 24, null: false
    t.string "error_code", limit: 64
    t.string "source_digest", limit: 71, null: false
    t.string "recipe_digest", limit: 71
    t.string "platform", limit: 64
    t.string "image_digest", limit: 71
    t.string "policy_digest", limit: 71
    t.string "builder_version", limit: 191
    t.json "base_images"
    t.json "policy_snapshot"
    t.json "destinations"
    t.json "layer_digests"
    t.json "resources"
    t.integer "log_bytes", default: 0, null: false
    t.integer "log_dropped_bytes", default: 0, null: false
    t.text "log", limit: 16777215
    t.datetime "finished_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["runtime_image_build_attempt_id"], name: "idx_ri_build_evidence_attempt", unique: true
    t.index ["runtime_image_build_request_id"], name: "idx_ri_build_evidence_request"
    t.index ["runtime_image_id"], name: "idx_ri_build_evidence_image"
  end

  create_table "runtime_image_build_network_rules", force: :cascade do |t|
    t.string "source_class", limit: 32, null: false
    t.string "host", limit: 253, null: false
    t.integer "port", default: 443, null: false
    t.string "path_prefix", limit: 255, default: "", null: false
    t.string "ecosystem", limit: 32, default: "", null: false
    t.boolean "required", default: false, null: false
    t.boolean "enabled", default: true, null: false
    t.string "note", limit: 500
    t.string "actor", limit: 191
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["source_class", "host", "port", "path_prefix"], name: "idx_ri_build_net_rules_identity", unique: true
  end

  create_table "runtime_image_build_requests", force: :cascade do |t|
    t.bigint "runtime_image_namespace_id", null: false
    t.string "state", limit: 24, default: "queued", null: false
    t.string "platform", limit: 64, null: false
    t.string "dedup_key", limit: 64, null: false
    t.string "active_dedup_key", limit: 64
    t.string "source_kind", limit: 64, null: false
    t.string "source_ref", limit: 500, null: false
    t.string "source_digest", limit: 71, null: false
    t.json "source_manifest"
    t.string "recipe_digest", limit: 71, null: false
    t.json "recipe"
    t.string "requester_kind", limit: 64, null: false
    t.string "requester_ref", limit: 191, null: false
    t.integer "attempts_count", default: 0, null: false
    t.integer "max_attempts", default: 3, null: false
    t.datetime "next_attempt_at"
    t.datetime "cancel_requested_at"
    t.string "cancel_reason", limit: 500
    t.datetime "started_at"
    t.datetime "finished_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["active_dedup_key"], name: "idx_ri_build_requests_active_dedup", unique: true
    t.index ["dedup_key"], name: "idx_ri_build_requests_dedup"
    t.index ["requester_kind", "requester_ref"], name: "idx_ri_build_requests_requester"
    t.index ["runtime_image_namespace_id"], name: "idx_ri_build_requests_namespace"
    t.index ["state", "next_attempt_at"], name: "idx_ri_build_requests_state"
  end

  create_table "runtime_image_build_results", force: :cascade do |t|
    t.bigint "runtime_image_build_request_id", null: false
    t.bigint "runtime_image_id"
    t.string "outcome", limit: 24, null: false
    t.string "digest", limit: 71
    t.string "error_code", limit: 64
    t.string "message", limit: 500
    t.integer "attempts_used", default: 0, null: false
    t.json "details"
    t.datetime "finished_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["runtime_image_build_request_id"], name: "idx_ri_build_results_request", unique: true
    t.index ["runtime_image_id"], name: "idx_ri_build_results_image"
  end

  create_table "runtime_image_cache_entries", force: :cascade do |t|
    t.string "hostname", limit: 191, null: false
    t.bigint "runtime_image_id", null: false
    t.string "digest", limit: 191, null: false
    t.string "state", limit: 32, default: "present", null: false
    t.bigint "size_bytes"
    t.boolean "prefetched", default: false, null: false
    t.datetime "pulled_at"
    t.datetime "last_used_at"
    t.datetime "leased_until"
    t.integer "lease_count", default: 0, null: false
    t.string "claim_token", limit: 32
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "lease_epoch", default: 0, null: false
    t.index ["hostname", "runtime_image_id"], name: "idx_ri_cache_entries_host_image", unique: true
    t.index ["hostname", "state", "last_used_at"], name: "idx_ri_cache_entries_lru"
  end

  create_table "runtime_image_namespaces", force: :cascade do |t|
    t.string "name", limit: 191, null: false
    t.string "owner_kind", limit: 100, null: false
    t.string "owner_ref", limit: 191, null: false
    t.string "provider_key", limit: 100, null: false
    t.integer "retention_days"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["name"], name: "idx_runtime_image_namespaces_name", unique: true
    t.index ["owner_kind", "owner_ref"], name: "idx_runtime_image_namespaces_owner"
  end

  create_table "runtime_image_policy_evidences", force: :cascade do |t|
    t.integer "runtime_image_verification_attempt_id", null: false
    t.string "image_digest", limit: 71, null: false
    t.json "safe_summary", null: false
    t.string "report_digest", limit: 71, null: false
    t.datetime "scanned_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["runtime_image_verification_attempt_id"], name: "idx_ri_policy_evidence_attempt", unique: true
  end

  create_table "runtime_image_pull_events", force: :cascade do |t|
    t.string "hostname", limit: 191, null: false
    t.bigint "runtime_image_id"
    t.string "digest", limit: 191, null: false
    t.string "outcome", limit: 32, null: false
    t.boolean "cache_hit", default: false, null: false
    t.boolean "prefetch", default: false, null: false
    t.integer "duration_ms"
    t.string "error_class", limit: 191
    t.string "error_message", limit: 500
    t.datetime "created_at", null: false
    t.index ["hostname", "created_at"], name: "idx_ri_pull_events_host_time"
    t.index ["outcome", "created_at"], name: "idx_ri_pull_events_outcome_time"
  end

  create_table "runtime_image_revocation_candidates", force: :cascade do |t|
    t.integer "runtime_image_id", null: false
    t.integer "prior_attestation_id", null: false
    t.integer "triggering_attestation_id", null: false
    t.string "reason_code", limit: 100, null: false
    t.json "safe_summary"
    t.string "state", limit: 24, default: "pending", null: false
    t.datetime "detected_at", null: false
    t.datetime "resolved_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["prior_attestation_id"], name: "idx_runtime_image_revocations_prior"
    t.index ["runtime_image_id", "state"], name: "idx_runtime_image_revocation_candidates_state"
    t.index ["triggering_attestation_id"], name: "idx_runtime_image_revocations_trigger", unique: true
  end

  create_table "runtime_image_scan_evidences", force: :cascade do |t|
    t.integer "runtime_image_verification_attempt_id", null: false
    t.string "image_digest", limit: 71, null: false
    t.string "scanner_name", limit: 100, null: false
    t.string "scanner_version", limit: 100, null: false
    t.string "database_version", limit: 191, null: false
    t.string "sbom_format", limit: 64, null: false
    t.string "sbom_digest", limit: 71, null: false
    t.string "report_digest", limit: 71, null: false
    t.json "finding_summary"
    t.json "exemptions"
    t.json "decision_evidence"
    t.datetime "scanned_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["image_digest"], name: "idx_ri_scan_evidence_digest"
    t.index ["runtime_image_verification_attempt_id"], name: "idx_ri_scan_evidence_attempt", unique: true
  end

  create_table "runtime_image_verification_attempts", force: :cascade do |t|
    t.integer "runtime_image_id", null: false
    t.integer "number", null: false
    t.string "image_digest", limit: 71, null: false
    t.string "state", limit: 24, default: "running", null: false
    t.string "decision", limit: 24
    t.string "failure_class", limit: 64
    t.string "failure_code", limit: 64
    t.string "message", limit: 500
    t.json "policy_snapshot"
    t.string "policy_digest", limit: 71, null: false
    t.datetime "started_at", null: false
    t.datetime "finished_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["runtime_image_id", "number"], name: "idx_ri_verification_attempt_number", unique: true
    t.index ["state", "started_at"], name: "idx_ri_verification_attempt_state"
  end

  create_table "runtime_image_verification_attestations", force: :cascade do |t|
    t.integer "runtime_image_id", null: false
    t.integer "runtime_image_verification_attempt_id", null: false
    t.string "image_digest", limit: 71, null: false
    t.string "policy_digest", limit: 71, null: false
    t.string "evidence_digest", limit: 71, null: false
    t.string "outcome", limit: 24, null: false
    t.json "safe_summary"
    t.string "vulnerability_database_version", limit: 191
    t.datetime "issued_at", null: false
    t.datetime "expires_at", null: false
    t.datetime "invalidated_at"
    t.datetime "exact_evidence_purged_at"
    t.string "invalidation_reason", limit: 100
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["outcome", "invalidated_at", "expires_at"], name: "idx_runtime_image_attestations_validity"
    t.index ["runtime_image_id", "issued_at"], name: "idx_runtime_image_attestations_image_issued"
    t.index ["runtime_image_verification_attempt_id"], name: "idx_runtime_image_attestations_attempt", unique: true
  end

  create_table "runtime_image_verification_checks", force: :cascade do |t|
    t.integer "runtime_image_verification_attempt_id", null: false
    t.integer "position", null: false
    t.string "verifier_key", limit: 100, null: false
    t.boolean "required", default: true, null: false
    t.string "state", limit: 24, default: "pending", null: false
    t.string "failure_class", limit: 64
    t.string "failure_code", limit: 64
    t.string "message", limit: 500
    t.json "evidence_references"
    t.datetime "started_at"
    t.datetime "finished_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["runtime_image_verification_attempt_id", "position"], name: "idx_ri_verification_check_order", unique: true
  end

  create_table "runtime_images", force: :cascade do |t|
    t.bigint "runtime_image_namespace_id", null: false
    t.string "digest", limit: 191, null: false
    t.string "platform", limit: 64, default: "linux/amd64", null: false
    t.string "locator", limit: 1000
    t.string "source_kind", limit: 100, null: false
    t.string "source_ref", limit: 191, null: false
    t.string "source_digest", limit: 191
    t.json "provenance", null: false
    t.string "availability", limit: 32, default: "pending", null: false
    t.datetime "published_at"
    t.datetime "revoked_at"
    t.string "revoked_reason", limit: 500
    t.string "retention_state", limit: 32, default: "default", null: false
    t.datetime "retain_until"
    t.string "retention_reason", limit: 500
    t.datetime "deleted_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "cleanup_failure_count", default: 0, null: false
    t.datetime "cleanup_failed_at"
    t.string "cleanup_last_error", limit: 500
    t.string "verification_state", limit: 24, default: "unverified", null: false
    t.index ["availability", "retention_state"], name: "idx_runtime_images_state"
    t.index ["runtime_image_namespace_id", "digest", "platform"], name: "idx_runtime_images_identity", unique: true
    t.index ["source_kind", "source_ref"], name: "idx_runtime_images_source"
  end

  create_table "runtime_relay_calls", force: :cascade do |t|
    t.string "call_id", limit: 64, null: false
    t.string "worker_key", limit: 128, null: false
    t.string "session_ref"
    t.string "handler_key", limit: 128, null: false
    t.string "method_name", limit: 128, null: false
    t.string "state", limit: 16, default: "pending", null: false
    t.string "connection_id"
    t.json "params"
    t.json "result"
    t.json "error"
    t.datetime "deadline_at", null: false
    t.datetime "dispatched_at"
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["call_id"], name: "index_runtime_relay_calls_on_call_id", unique: true
    t.index ["connection_id", "state"], name: "index_runtime_relay_calls_on_connection_id_and_state"
    t.index ["deadline_at"], name: "index_runtime_relay_calls_on_deadline_at"
    t.index ["worker_key", "state"], name: "index_runtime_relay_calls_on_worker_key_and_state"
  end

  create_table "runtime_relay_chunks", force: :cascade do |t|
    t.string "session_ref", limit: 512, null: false
    t.string "stream", limit: 32, default: "log", null: false
    t.bigint "seq", null: false
    t.string "encoding", limit: 8, default: "text", null: false
    t.text "data", limit: 16777215
    t.datetime "created_at", null: false
    t.index ["session_ref", "seq"], name: "index_runtime_relay_chunks_on_session_ref_and_seq", unique: true
  end

  create_table "runtime_relay_daemons", force: :cascade do |t|
    t.string "worker_key", limit: 128, null: false
    t.string "hostname"
    t.string "connection_id", limit: 64
    t.string "hub_host"
    t.integer "protocol_version"
    t.json "capabilities"
    t.json "handlers"
    t.json "sessions"
    t.datetime "connected_at"
    t.datetime "last_seen_at"
    t.datetime "disconnected_at"
    t.datetime "revoked_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["worker_key"], name: "index_runtime_relay_daemons_on_worker_key", unique: true
  end

  create_table "runtime_sessions", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.integer "chat_session_id"
    t.integer "job_id"
    t.integer "workflow_id"
    t.integer "run_id"
    t.string "workspace_ref", null: false
    t.string "provider_key", null: false
    t.string "display_name", null: false
    t.string "state", default: "starting", null: false
    t.boolean "primary", default: false, null: false
    t.json "capabilities", null: false
    t.string "stream_url"
    t.string "latest_frame_url"
    t.datetime "latest_frame_at"
    t.text "last_error"
    t.json "metadata", null: false
    t.datetime "expires_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_session_id"], name: "index_runtime_sessions_on_chat_session_id"
    t.index ["job_id"], name: "index_runtime_sessions_on_job_id"
    t.index ["provider_key"], name: "index_runtime_sessions_on_provider_key"
    t.index ["repository_id", "state"], name: "index_runtime_sessions_on_repository_id_and_state"
    t.index ["repository_id"], name: "index_runtime_sessions_on_repository_id"
    t.index ["run_id"], name: "index_runtime_sessions_on_run_id"
    t.index ["workflow_id"], name: "index_runtime_sessions_on_workflow_id"
  end

  create_table "runtime_terminal_session_links", force: :cascade do |t|
    t.integer "runtime_session_id", null: false
    t.bigint "terminal_session_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["runtime_session_id"], name: "index_runtime_terminal_session_links_on_runtime_session_id", unique: true
    t.index ["terminal_session_id"], name: "index_runtime_terminal_session_links_on_terminal_session_id", unique: true
  end

  create_table "scheduled_chat_messages", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.integer "user_id", null: false
    t.text "body", null: false
    t.datetime "fire_at", null: false
    t.datetime "sent_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "fire_job_claimed_until"
    t.index ["chat_session_id"], name: "index_scheduled_chat_messages_on_chat_session_id"
    t.index ["sent_at", "fire_at", "fire_job_claimed_until"], name: "idx_on_sent_at_fire_at_fire_job_claimed_until_de3ffb0c66"
    t.index ["sent_at", "fire_at"], name: "index_scheduled_chat_messages_on_sent_at_and_fire_at"
    t.index ["user_id"], name: "index_scheduled_chat_messages_on_user_id"
  end

  create_table "scheduled_task_cron_templates", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "cron_expression"
    t.text "description"
    t.boolean "enabled", default: true, null: false
    t.string "name", null: false
    t.string "pr_pileup_policy", default: "skip", null: false
    t.text "prompt"
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.string "schedule_input"
    t.string "schedule_format", default: "rrule", null: false
    t.text "schedule_expression"
    t.string "schedule_timezone", default: "UTC", null: false
    t.string "legacy_cron_expression"
    t.string "skill_name"
    t.json "skill_args"
    t.index ["user_id"], name: "index_scheduled_task_cron_templates_on_user_id"
  end

  create_table "scheduled_task_occurrences", force: :cascade do |t|
    t.integer "scheduled_task_id", null: false
    t.datetime "due_at", null: false
    t.integer "job_id"
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "failed_at"
    t.index ["job_id"], name: "index_scheduled_task_occurrences_on_job_id", unique: true
    t.index ["scheduled_task_id", "due_at"], name: "index_scheduled_task_occurrences_on_task_and_due_at", unique: true
  end

  create_table "scheduled_tasks", force: :cascade do |t|
    t.datetime "archived_at"
    t.string "auto_approve_mode", default: "never", null: false
    t.integer "consecutive_failure_count", default: 0, null: false
    t.datetime "created_at", null: false
    t.string "cron_expression"
    t.integer "cron_template_id"
    t.datetime "fire_at"
    t.string "kind", null: false
    t.datetime "last_fired_at"
    t.datetime "last_successful_fire_at"
    t.integer "minute_offset", default: 0, null: false
    t.string "name", null: false
    t.string "pr_pileup_policy", default: "skip", null: false
    t.text "prompt"
    t.integer "repository_id", null: false
    t.string "state", default: "scheduled", null: false
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.string "schedule_input"
    t.string "schedule_format", default: "rrule", null: false
    t.text "schedule_expression"
    t.string "schedule_timezone", default: "UTC", null: false
    t.string "legacy_cron_expression"
    t.string "skill_name"
    t.json "skill_args"
    t.integer "coworker_id"
    t.string "after_run", default: "quiet", null: false
    t.string "system_key"
    t.date "last_journaled_on"
    t.string "last_system_result"
    t.date "last_system_result_on"
    t.string "last_system_result_reason"
    t.json "system_result_history"
    t.index ["archived_at"], name: "index_scheduled_tasks_on_archived_at"
    t.index ["coworker_id", "system_key"], name: "index_scheduled_tasks_on_coworker_and_system_key", unique: true
    t.index ["coworker_id"], name: "index_scheduled_tasks_on_coworker_id"
    t.index ["cron_template_id"], name: "index_scheduled_tasks_on_cron_template_id"
    t.index ["repository_id"], name: "index_scheduled_tasks_on_repository_id"
    t.index ["state", "archived_at"], name: "index_scheduled_tasks_on_state_and_archived_at"
    t.index ["user_id"], name: "index_scheduled_tasks_on_user_id"
  end

  create_table "sessions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "ip_address"
    t.datetime "updated_at", null: false
    t.string "user_agent"
    t.integer "user_id", null: false
    t.index ["user_id"], name: "index_sessions_on_user_id"
  end

  create_table "sign_in_identities", force: :cascade do |t|
    t.integer "user_id", null: false
    t.string "provider", null: false
    t.string "subject", null: false
    t.string "email"
    t.string "name"
    t.json "groups"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["provider", "subject"], name: "index_sign_in_identities_on_provider_and_subject", unique: true
    t.index ["user_id"], name: "index_sign_in_identities_on_user_id"
  end

  create_table "smart_folders", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.json "filter", null: false
    t.string "kind", null: false
    t.string "name", null: false
    t.integer "position", default: 0, null: false
    t.string "subject_type", limit: 16, default: "job", null: false
    t.datetime "updated_at", null: false
    t.integer "user_id"
    t.index ["kind"], name: "index_smart_folders_on_kind"
    t.index ["subject_type", "user_id"], name: "index_smart_folders_on_subject_type_and_user_id"
    t.index ["user_id", "name", "subject_type"], name: "index_smart_folders_on_user_id_name_subject_type", unique: true
    t.index ["user_id", "position"], name: "index_smart_folders_on_user_id_and_position"
    t.index ["user_id"], name: "index_smart_folders_on_user_id"
  end

  create_table "solid_queue_claimed_executions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "job_id", null: false
    t.bigint "process_id"
  end

  create_table "solid_queue_failed_executions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.text "error"
    t.bigint "job_id", null: false
  end

  create_table "solid_queue_jobs", force: :cascade do |t|
    t.string "active_job_id"
    t.text "arguments"
    t.string "class_name", null: false
    t.string "concurrency_key"
    t.datetime "created_at", null: false
    t.datetime "finished_at"
    t.integer "priority", default: 0, null: false
    t.string "queue_name", null: false
    t.datetime "scheduled_at"
    t.datetime "updated_at", null: false
  end

  create_table "solid_queue_pauses", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "queue_name", null: false
  end

  create_table "solid_queue_processes", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "hostname"
    t.string "kind", null: false
    t.datetime "last_heartbeat_at", null: false
    t.text "metadata"
    t.string "name", null: false
    t.integer "pid", null: false
    t.bigint "supervisor_id"
  end

  create_table "solid_queue_ready_executions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "job_id", null: false
    t.integer "priority", default: 0, null: false
    t.string "queue_name", null: false
  end

  create_table "solid_queue_scheduled_executions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "job_id", null: false
    t.integer "priority", default: 0, null: false
    t.string "queue_name", null: false
    t.datetime "scheduled_at", null: false
  end

  create_table "spawned_processes", force: :cascade do |t|
    t.string "command", limit: 4096, null: false
    t.datetime "created_at", null: false
    t.integer "exit_status"
    t.datetime "finished_at"
    t.string "hostname", limit: 255, null: false
    t.datetime "kill_requested_at"
    t.integer "kill_requested_by_user_id"
    t.string "kind", limit: 32, null: false
    t.datetime "last_chunk_at"
    t.string "outcome", limit: 32
    t.integer "pgid"
    t.integer "pid"
    t.integer "run_id"
    t.integer "silent_timeout_s"
    t.datetime "started_at", null: false
    t.datetime "updated_at", null: false
    t.integer "wall_timeout_s"
    t.string "workdir", limit: 4096
    t.integer "workflow_id"
    t.json "resource_attribution"
    t.bigint "chat_session_id"
    t.bigint "agent_id"
    t.integer "job_id"
    t.index ["agent_id", "chat_session_id"], name: "idx_spawned_processes_agent_chat_backfill"
    t.index ["agent_id", "run_id"], name: "idx_spawned_processes_agent_run_backfill"
    t.index ["agent_id"], name: "index_spawned_processes_on_agent_id"
    t.index ["chat_session_id"], name: "index_spawned_processes_on_chat_session_id"
    t.index ["finished_at", "hostname", "pid", "last_chunk_at"], name: "idx_spawned_processes_active_host_pid"
    t.index ["finished_at", "kind"], name: "idx_spawned_processes_active_kind"
    t.index ["finished_at", "last_chunk_at"], name: "idx_spawned_processes_active"
    t.index ["finished_at"], name: "index_spawned_processes_on_finished_at"
    t.index ["hostname"], name: "index_spawned_processes_on_hostname"
    t.index ["job_id"], name: "index_spawned_processes_on_job_id"
    t.index ["kill_requested_by_user_id"], name: "index_spawned_processes_on_kill_requested_by_user_id"
    t.index ["kind", "agent_id", "started_at", "id"], name: "idx_spawned_processes_agent_activity_recency"
    t.index ["kind", "outcome", "agent_id", "started_at", "id"], name: "idx_spawned_processes_agent_activity_outcome"
    t.index ["kind", "workdir", "finished_at"], name: "idx_spawned_processes_kind_workdir_active"
    t.index ["kind"], name: "index_spawned_processes_on_kind"
    t.index ["outcome", "started_at"], name: "idx_spawned_processes_outcome_started"
    t.index ["run_id", "finished_at", "started_at", "id"], name: "idx_spawned_processes_run_active_started"
    t.index ["run_id"], name: "index_spawned_processes_on_run_id"
    t.index ["started_at", "hostname"], name: "idx_spawned_processes_started_hostname"
    t.index ["workflow_id"], name: "index_spawned_processes_on_workflow_id"
  end

  create_table "state_transitions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "event_name"
    t.string "from_state", null: false
    t.json "metadata"
    t.bigint "run_id"
    t.string "source", default: "aasm", null: false
    t.integer "subject_id", null: false
    t.string "subject_type", null: false
    t.string "to_state", null: false
    t.bigint "user_id"
    t.index ["created_at"], name: "index_state_transitions_on_created_at"
    t.index ["run_id"], name: "index_state_transitions_on_run_id"
    t.index ["subject_type", "subject_id", "created_at"], name: "idx_state_transitions_on_subject_created"
    t.index ["subject_type", "subject_id"], name: "index_state_transitions_on_subject"
    t.index ["user_id"], name: "index_state_transitions_on_user_id"
  end

  create_table "step_detail_values", force: :cascade do |t|
    t.integer "step_id", null: false
    t.string "key", null: false
    t.text "value", limit: 16777215, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["step_id", "key"], name: "index_step_detail_values_on_step_id_and_key", unique: true
  end

  create_table "steps", force: :cascade do |t|
    t.string "cancellation_reason"
    t.datetime "created_at", null: false
    t.json "details", null: false
    t.datetime "finished_at"
    t.integer "iteration", default: 1, null: false
    t.string "kind", null: false
    t.string "loop_id"
    t.bigint "next_step_id"
    t.integer "position", default: 0, null: false
    t.datetime "started_at"
    t.string "state", default: "queued", null: false
    t.datetime "updated_at", null: false
    t.integer "workflow_id", null: false
    t.json "depends_on_ids", null: false
    t.string "placement_policy", default: "pinned_workflow_workspace", null: false
    t.bigint "entity_revision", default: 0, null: false
    t.index ["kind", "state", "finished_at", "workflow_id"], name: "idx_steps_throughput_kind_state_finished"
    t.index ["kind", "workflow_id"], name: "idx_steps_kind_workflow_id"
    t.index ["next_step_id"], name: "index_steps_on_next_step_id"
    t.index ["placement_policy"], name: "index_steps_on_placement_policy"
    t.index ["state", "finished_at", "kind", "started_at"], name: "idx_steps_worker_duration_metric"
    t.index ["state", "updated_at", "id"], name: "idx_steps_state_updated_id"
    t.index ["state", "workflow_id", "id"], name: "idx_steps_state_workflow_id"
    t.index ["workflow_id", "loop_id", "iteration"], name: "index_steps_on_workflow_id_and_loop_id_and_iteration"
    t.index ["workflow_id", "position"], name: "index_steps_on_workflow_id_and_position"
    t.index ["workflow_id", "state", "position", "id"], name: "idx_steps_workflow_state_position_for_repository_detail"
    t.index ["workflow_id"], name: "index_steps_on_workflow_id"
  end

  create_table "syrus_coverage_hit_maps", force: :cascade do |t|
    t.integer "workflow_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_at"], name: "idx_syrus_coverage_hit_maps_created"
    t.index ["workflow_id"], name: "idx_syrus_coverage_hit_maps_workflow", unique: true
  end

  create_table "syrus_coverage_snapshots", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.integer "workflow_id", null: false
    t.integer "job_id"
    t.string "sha", null: false
    t.string "branch", null: false
    t.decimal "lines_pct", precision: 5, scale: 2
    t.decimal "branches_pct", precision: 5, scale: 2
    t.decimal "functions_pct", precision: 5, scale: 2
    t.decimal "pr_delta_pct", precision: 5, scale: 2
    t.integer "file_count"
    t.json "data"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "project_id"
    t.string "project_label"
    t.string "target_label"
    t.index ["job_id"], name: "index_syrus_coverage_snapshots_on_job_id"
    t.index ["repository_id", "branch", "created_at", "lines_pct", "branches_pct", "functions_pct"], name: "idx_coverage_snapshots_repo_branch_trend"
    t.index ["repository_id", "branch", "created_at"], name: "idx_coverage_snapshots_repo_branch_created"
    t.index ["repository_id", "branch"], name: "index_syrus_coverage_snapshots_on_repository_id_and_branch"
    t.index ["repository_id", "created_at"], name: "index_syrus_coverage_snapshots_on_repository_id_and_created_at"
    t.index ["repository_id", "project_id", "branch", "created_at"], name: "idx_coverage_snapshots_project_branch"
    t.index ["repository_id"], name: "index_syrus_coverage_snapshots_on_repository_id"
    t.index ["workflow_id"], name: "index_syrus_coverage_snapshots_on_workflow_id"
  end

  create_table "syrus_dev_permission_factory_resets", force: :cascade do |t|
    t.integer "initiated_by_user_id", null: false
    t.string "scope_type", null: false
    t.string "scope_id"
    t.string "default_version", null: false
    t.string "outcome", null: false
    t.json "counts", null: false
    t.text "error_message"
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["initiated_by_user_id"], name: "idx_on_initiated_by_user_id_e5cdfec8e8"
    t.index ["scope_type", "scope_id", "created_at"], name: "idx_syrus_dev_permission_resets_scope"
  end

  create_table "system_alert_notifications", force: :cascade do |t|
    t.string "dismissal_key", null: false
    t.string "alert_id", null: false
    t.string "severity", null: false
    t.string "title", null: false
    t.json "payload"
    t.datetime "delivered_at"
    t.string "delivery_error_class"
    t.text "delivery_error_message"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "delivery_attempts", default: 0, null: false
    t.datetime "next_attempt_at"
    t.datetime "dead_lettered_at"
    t.index ["created_at"], name: "index_system_alert_notifications_on_created_at"
    t.index ["delivered_at", "dead_lettered_at", "next_attempt_at"], name: "idx_system_alert_notifications_retry_due"
    t.index ["dismissal_key"], name: "index_system_alert_notifications_on_dismissal_key", unique: true
  end

  create_table "tags", force: :cascade do |t|
    t.string "color", default: "gray", null: false
    t.datetime "created_at", null: false
    t.string "name", null: false
    t.integer "team_id"
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.index ["team_id"], name: "index_tags_on_team_id"
    t.index ["user_id", "name"], name: "index_tags_on_user_id_and_name", unique: true
    t.index ["user_id"], name: "index_tags_on_user_id"
  end

  create_table "target_health_records", force: :cascade do |t|
    t.bigint "repository_id", null: false
    t.bigint "workflow_id"
    t.bigint "step_id"
    t.bigint "run_id"
    t.string "target_label", limit: 255, null: false
    t.string "project_id", limit: 128, null: false
    t.string "commit_sha", limit: 64, null: false
    t.string "input_fingerprint", limit: 64, null: false
    t.string "command_fingerprint", limit: 64, null: false
    t.string "environment_fingerprint", limit: 64, null: false
    t.string "status", limit: 32, null: false
    t.datetime "checked_at", null: false
    t.datetime "started_at"
    t.datetime "finished_at"
    t.float "duration_s"
    t.integer "exit_code"
    t.string "log_path", limit: 1024
    t.bigint "log_bytes"
    t.json "artifacts"
    t.json "metadata"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["repository_id", "project_id", "status", "checked_at"], name: "idx_target_health_records_project_status"
    t.index ["repository_id", "target_label", "commit_sha", "input_fingerprint", "command_fingerprint", "environment_fingerprint"], name: "idx_target_health_records_identity", unique: true
    t.index ["repository_id", "target_label", "commit_sha"], name: "idx_target_health_records_repo_target_sha"
    t.index ["repository_id", "target_label", "input_fingerprint", "command_fingerprint", "environment_fingerprint", "checked_at", "created_at"], name: "idx_target_health_records_reusable_inputs"
    t.index ["run_id"], name: "index_target_health_records_on_run_id"
    t.index ["workflow_id"], name: "index_target_health_records_on_workflow_id"
  end

  create_table "team_memberships", force: :cascade do |t|
    t.integer "team_id", null: false
    t.integer "user_id", null: false
    t.string "role", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["team_id", "user_id"], name: "index_team_memberships_on_team_id_and_user_id", unique: true
    t.index ["team_id"], name: "index_team_memberships_on_team_id"
    t.index ["user_id"], name: "index_team_memberships_on_user_id"
  end

  create_table "team_repositories", force: :cascade do |t|
    t.integer "team_id", null: false
    t.integer "repository_id", null: false
    t.string "role", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["repository_id"], name: "index_team_repositories_on_repository_id"
    t.index ["team_id", "repository_id"], name: "index_team_repositories_on_team_id_and_repository_id", unique: true
    t.index ["team_id"], name: "index_team_repositories_on_team_id"
  end

  create_table "teams", force: :cascade do |t|
    t.string "name", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
  end

  create_table "terminal_sessions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.integer "workflow_id"
    t.string "name", null: false
    t.string "working_directory", null: false
    t.string "relay_address"
    t.string "auth_token", null: false
    t.datetime "started_at", null: false
    t.datetime "finished_at"
    t.string "outcome"
    t.bigint "chat_session_id"
    t.string "worker_hostname"
    t.string "worker_storage_key"
    t.string "queue_name"
    t.string "workspace_kind"
    t.datetime "relay_started_at"
    t.index ["chat_session_id"], name: "index_terminal_sessions_on_chat_session_id"
    t.index ["finished_at"], name: "index_terminal_sessions_on_finished_at"
    t.index ["queue_name"], name: "index_terminal_sessions_on_queue_name"
    t.index ["user_id"], name: "index_terminal_sessions_on_user_id"
    t.index ["worker_storage_key"], name: "index_terminal_sessions_on_worker_storage_key"
    t.index ["workflow_id"], name: "index_terminal_sessions_on_workflow_id"
  end

  create_table "test_insight_cases", force: :cascade do |t|
    t.bigint "test_run_id", null: false
    t.bigint "repository_id", null: false
    t.string "name", null: false
    t.string "suite_name", null: false
    t.string "file_path"
    t.string "status", limit: 32, null: false
    t.integer "duration_ms"
    t.text "output"
    t.text "failure_message"
    t.text "failure_backtrace"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "test_identity_id"
    t.boolean "wip_repair_failure", default: false, null: false
    t.string "grader_name"
    t.index ["created_at", "id"], name: "idx_cases_retention"
    t.index ["repository_id", "test_identity_id", "id"], name: "idx_test_cases_repo_identity_id"
    t.index ["test_identity_id", "created_at", "id"], name: "idx_test_cases_identity_created_id"
    t.index ["test_identity_id", "duration_ms", "created_at", "id"], name: "idx_test_cases_identity_duration_created_id"
    t.index ["test_identity_id", "grader_name", "created_at", "id"], name: "idx_test_cases_identity_grader_created_id"
    t.index ["test_identity_id", "id"], name: "idx_test_cases_identity_id_latest"
    t.index ["test_identity_id", "status", "created_at"], name: "idx_test_cases_identity_status_created"
    t.index ["test_identity_id", "wip_repair_failure", "created_at", "id"], name: "idx_test_cases_identity_scored_created_id"
    t.index ["test_identity_id", "wip_repair_failure", "status", "created_at"], name: "idx_test_cases_identity_scored_status_created"
    t.index ["test_run_id", "status", "suite_name", "name"], name: "idx_test_cases_run_status_case"
    t.index ["test_run_id", "test_identity_id"], name: "idx_test_cases_run_identity"
  end

  create_table "test_insight_identities", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.string "fingerprint", limit: 64, null: false
    t.string "suite_name", null: false
    t.string "name", null: false
    t.string "file_path"
    t.string "last_status", limit: 32
    t.datetime "last_seen_at"
    t.datetime "last_failed_at"
    t.datetime "last_passed_at"
    t.integer "last_duration_ms"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "recent_sample_count", default: 0, null: false
    t.integer "recent_failed_count", default: 0, null: false
    t.integer "recent_passed_count", default: 0, null: false
    t.integer "recent_avg_duration_ms"
    t.index ["repository_id", "fingerprint"], name: "idx_test_identities_repo_fingerprint", unique: true
    t.index ["repository_id", "last_duration_ms", "last_seen_at", "id"], name: "idx_test_identities_repo_last_duration"
    t.index ["repository_id", "last_failed_at", "id"], name: "idx_test_identities_repo_last_failed"
    t.index ["repository_id", "last_passed_at", "id"], name: "idx_test_identities_repo_last_passed"
    t.index ["repository_id"], name: "index_test_insight_identities_on_repository_id"
  end

  create_table "test_insight_isolated_repro_attempts", force: :cascade do |t|
    t.bigint "repository_id", null: false
    t.bigint "job_id"
    t.bigint "workflow_id"
    t.bigint "run_id"
    t.string "grader_name", limit: 128, null: false
    t.string "suite_name", limit: 255, null: false
    t.string "name", limit: 255, null: false
    t.string "sha", limit: 64, null: false
    t.boolean "reproduced", null: false
    t.text "command"
    t.text "output"
    t.integer "exit_status"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_at", "id"], name: "idx_isolated_repro_attempts_retention"
    t.index ["repository_id", "sha"], name: "idx_isolated_repro_attempts_on_repo_and_sha"
  end

  create_table "test_insight_runs", force: :cascade do |t|
    t.bigint "run_id", null: false
    t.bigint "repository_id", null: false
    t.string "grader_name", limit: 128, null: false
    t.integer "total_count", default: 0, null: false
    t.integer "passed_count", default: 0, null: false
    t.integer "failed_count", default: 0, null: false
    t.integer "skipped_count", default: 0, null: false
    t.integer "error_count", default: 0, null: false
    t.integer "duration_ms"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_at", "id"], name: "idx_runs_retention"
    t.index ["repository_id"], name: "index_test_insight_runs_on_repository_id"
    t.index ["run_id", "grader_name"], name: "idx_test_runs_run_grader_unique", unique: true
    t.index ["run_id"], name: "index_test_insight_runs_on_run_id"
  end

  create_table "test_insight_runtime_summaries", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.integer "test_identity_id", null: false
    t.string "grader_name", limit: 128, null: false
    t.string "window", limit: 32, null: false
    t.integer "sample_count", default: 0, null: false
    t.integer "avg_duration_ms"
    t.integer "p50_duration_ms"
    t.integer "p95_duration_ms"
    t.integer "min_duration_ms"
    t.integer "max_duration_ms"
    t.datetime "last_observed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["repository_id", "grader_name", "window", "avg_duration_ms", "test_identity_id"], name: "idx_test_runtime_summary_avg"
    t.index ["repository_id", "grader_name", "window", "p95_duration_ms", "test_identity_id"], name: "idx_test_runtime_summary_p95"
    t.index ["repository_id"], name: "index_test_insight_runtime_summaries_on_repository_id"
    t.index ["test_identity_id", "grader_name", "window"], name: "idx_test_runtime_summary_identity_grader_window", unique: true
    t.index ["test_identity_id"], name: "index_test_insight_runtime_summaries_on_test_identity_id"
  end

  create_table "test_insight_shard_runtime_snapshots", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.string "grader_key", limit: 191, null: false
    t.bigint "source_snapshot_id", null: false
    t.text "profile", limit: 16777215, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_at", "id"], name: "idx_shard_runtime_snapshots_retention"
    t.index ["repository_id", "grader_key", "source_snapshot_id"], name: "idx_test_insight_shard_runtime_snapshot_key", unique: true
  end

  create_table "theme_action_receipts", force: :cascade do |t|
    t.string "submission_digest", limit: 64, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["submission_digest"], name: "index_theme_action_receipts_on_submission_digest", unique: true
  end

  create_table "themes", force: :cascade do |t|
    t.string "name", null: false
    t.string "slug", null: false
    t.boolean "built_in", default: false, null: false
    t.integer "owner_user_id"
    t.json "tokens"
    t.text "prompt"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "position"
    t.index ["owner_user_id", "position"], name: "index_themes_on_owner_user_id_and_position"
    t.index ["owner_user_id"], name: "index_themes_on_owner_user_id"
    t.index ["slug"], name: "index_themes_on_slug", unique: true
  end

  create_table "ui_engagement_samples", force: :cascade do |t|
    t.bigint "user_id", null: false
    t.string "route_id", null: false
    t.json "route_params", null: false
    t.datetime "started_at", null: false
    t.datetime "ended_at", null: false
    t.integer "active_ms", null: false
    t.integer "visible_ms", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["user_id", "started_at"], name: "index_ui_engagement_samples_on_user_id_and_started_at"
    t.index ["user_id"], name: "index_ui_engagement_samples_on_user_id"
  end

  create_table "user_api_tokens", force: :cascade do |t|
    t.integer "user_id", null: false
    t.string "name", limit: 100, null: false
    t.string "token_digest", limit: 64, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["token_digest"], name: "index_user_api_tokens_on_token_digest", unique: true
    t.index ["user_id", "name"], name: "index_user_api_tokens_on_user_id_and_name", unique: true
  end

  create_table "users", force: :cascade do |t|
    t.integer "agent_max_turns", default: 200, null: false
    t.string "agent_provider", default: "claude", null: false
    t.text "api_token"
    t.string "auto_approve_mode", default: "never", null: false
    t.string "avatar_url"
    t.text "claude_oauth_token"
    t.text "codex_api_key"
    t.text "codex_auth_json"
    t.string "codex_auth_mode", default: "api_key", null: false
    t.datetime "created_at", null: false
    t.json "dashboard_preferences"
    t.string "email_address", null: false
    t.integer "epic_reopen_window", default: 30, null: false
    t.string "first_name"
    t.datetime "gh_api_blocked_at"
    t.text "gh_api_blocked_reason"
    t.integer "gh_rate_limit_limit"
    t.datetime "gh_rate_limit_observed_at"
    t.integer "gh_rate_limit_remaining"
    t.datetime "gh_rate_limit_reset_at"
    t.string "gh_rate_limit_resource", limit: 32
    t.string "github_handle"
    t.text "github_token"
    t.boolean "landing_paused", default: false, null: false
    t.string "last_name"
    t.string "name"
    t.string "password_digest", null: false
    t.text "profile_bio"
    t.string "profile_company"
    t.string "profile_location"
    t.string "profile_website"
    t.boolean "scheduling_paused", default: false, null: false
    t.string "theme", default: "light", null: false
    t.datetime "updated_at", null: false
    t.json "notification_preferences", null: false
    t.string "chat_provider"
    t.string "role", default: "developer", null: false
    t.string "locale", null: false
    t.text "gemini_api_key"
    t.json "ui_preferences", null: false
    t.string "codex_usage_status"
    t.datetime "codex_usage_observed_at"
    t.json "codex_usage_snapshot"
    t.json "provider_availability_overrides"
    t.json "provider_availability_pause_thresholds"
    t.string "webauthn_id", null: false
    t.string "global_role", default: "user", null: false
    t.integer "color_theme_id"
    t.text "muse_api_key"
    t.integer "recent_chats_group_size", default: 10, null: false
    t.bigint "app_event_sequence", default: 0, null: false
    t.json "approval_delivery_preferences"
    t.string "time_zone", default: "Etc/UTC", null: false
    t.string "time_zone_mode", default: "automatic", null: false
    t.string "question_eagerness"
    t.integer "question_answer_timeout_seconds"
    t.string "memory_store_provider"
    t.index ["api_token"], name: "index_users_on_api_token", unique: true
    t.index ["color_theme_id"], name: "index_users_on_color_theme_id"
    t.index ["email_address"], name: "index_users_on_email_address", unique: true
    t.index ["landing_paused"], name: "index_users_on_landing_paused"
    t.index ["webauthn_id"], name: "index_users_on_webauthn_id", unique: true
  end

  create_table "video_walkthroughs", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.integer "user_id", null: false
    t.string "state", default: "uploaded", null: false
    t.string "title"
    t.integer "duration_seconds"
    t.bigint "byte_size"
    t.string "content_type"
    t.string "gemini_file_uri"
    t.datetime "gemini_file_active_at"
    t.json "analysis"
    t.text "error_message"
    t.datetime "analyzed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.text "note"
    t.string "gemini_file_content_type"
    t.index ["chat_session_id"], name: "index_video_walkthroughs_on_chat_session_id"
    t.index ["state"], name: "index_video_walkthroughs_on_state"
    t.index ["user_id"], name: "index_video_walkthroughs_on_user_id"
  end

  create_table "whiteboard_boards", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.datetime "created_at", null: false
    t.datetime "last_edited_at"
    t.json "scene_json", null: false
    t.datetime "updated_at", null: false
    t.integer "version", default: 0, null: false
    t.index ["chat_session_id"], name: "index_whiteboard_boards_on_chat_session_id", unique: true
  end

  create_table "whiteboard_snapshots", force: :cascade do |t|
    t.integer "chat_session_id", null: false
    t.string "name"
    t.json "scene_json", null: false
    t.string "snapshot_kind", null: false
    t.integer "element_count", null: false
    t.datetime "created_at", null: false
    t.index ["chat_session_id"], name: "index_whiteboard_snapshots_on_chat_session_id"
  end

  create_table "work_engine_reconciler_activity_events", force: :cascade do |t|
    t.string "event_type", null: false
    t.string "source", null: false
    t.string "severity", default: "info", null: false
    t.integer "job_id"
    t.integer "workflow_id"
    t.integer "step_id"
    t.integer "run_id"
    t.string "issue_kind"
    t.string "repair_action"
    t.string "repair_status"
    t.text "message", null: false
    t.json "details", null: false
    t.datetime "occurred_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["event_type", "occurred_at"], name: "index_reconciler_activity_on_type_and_occurred_at"
    t.index ["job_id", "occurred_at"], name: "index_reconciler_activity_on_job_and_occurred_at"
    t.index ["job_id"], name: "index_work_engine_reconciler_activity_events_on_job_id"
    t.index ["occurred_at"], name: "index_work_engine_reconciler_activity_events_on_occurred_at"
    t.index ["run_id", "occurred_at"], name: "index_reconciler_activity_on_run_and_occurred_at"
    t.index ["run_id"], name: "index_work_engine_reconciler_activity_events_on_run_id"
    t.index ["source", "occurred_at"], name: "index_reconciler_activity_on_source_and_occurred_at"
    t.index ["step_id"], name: "index_work_engine_reconciler_activity_events_on_step_id"
    t.index ["workflow_id", "occurred_at"], name: "index_reconciler_activity_on_workflow_and_occurred_at"
    t.index ["workflow_id"], name: "index_work_engine_reconciler_activity_events_on_workflow_id"
  end

  create_table "work_intents", force: :cascade do |t|
    t.string "kind", limit: 64, null: false
    t.string "state", limit: 32, null: false
    t.bigint "repository_id"
    t.string "scope_type", limit: 64, null: false
    t.bigint "scope_id"
    t.string "delivery_track", limit: 128
    t.bigint "source_repository_id"
    t.string "source_remote_kind", limit: 64
    t.string "source_ref", limit: 255
    t.bigint "target_repository_id"
    t.string "target_remote_kind", limit: 64
    t.string "target_ref", limit: 255
    t.string "priority", limit: 32
    t.bigint "actor_id"
    t.string "source_type", limit: 64
    t.bigint "source_id"
    t.string "idempotency_key", limit: 255
    t.string "wait_reason", limit: 64
    t.datetime "wait_until"
    t.json "wait_details"
    t.bigint "superseded_by_work_intent_id"
    t.datetime "requested_at", null: false
    t.datetime "satisfied_at"
    t.datetime "cancelled_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.json "payload_artifacts"
    t.index ["idempotency_key"], name: "idx_work_intents_idempotency", unique: true
    t.index ["kind", "requested_at", "id"], name: "idx_work_intents_admin_kind"
    t.index ["kind", "state", "repository_id"], name: "idx_work_intents_kind_state_repo"
    t.index ["repository_id", "requested_at", "id"], name: "idx_work_intents_admin_repository"
    t.index ["repository_id", "scope_type", "state", "scope_id"], name: "idx_work_intents_repo_scope_state_scope_id"
    t.index ["requested_at", "id"], name: "idx_work_intents_admin_requested"
    t.index ["scope_type", "scope_id", "requested_at", "id"], name: "idx_work_intents_admin_scope"
    t.index ["scope_type", "scope_id", "state"], name: "idx_work_intents_scope_state"
    t.index ["state", "requested_at", "id"], name: "idx_work_intents_admin_state"
    t.index ["superseded_by_work_intent_id"], name: "idx_work_intents_superseded_by"
  end

  create_table "work_unit_locks", force: :cascade do |t|
    t.bigint "work_unit_id", null: false
    t.string "lock_key", limit: 255, null: false
    t.datetime "acquired_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "released_at"
    t.string "active_lock_key", limit: 255
    t.index ["active_lock_key"], name: "idx_work_unit_locks_active_key_unique", unique: true
    t.index ["lock_key", "released_at"], name: "idx_work_unit_locks_key_release"
    t.index ["lock_key"], name: "idx_work_unit_locks_lock_key"
    t.index ["work_unit_id"], name: "idx_work_unit_locks_unit"
  end

  create_table "work_unit_members", force: :cascade do |t|
    t.bigint "work_unit_id", null: false
    t.bigint "job_id", null: false
    t.string "role", limit: 64, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["job_id", "role"], name: "idx_work_unit_members_job_role"
    t.index ["job_id", "work_unit_id"], name: "idx_work_unit_members_job_unit"
    t.index ["work_unit_id", "job_id", "role"], name: "idx_work_unit_members_unique", unique: true
  end

  create_table "work_units", force: :cascade do |t|
    t.bigint "work_intent_id", null: false
    t.string "kind", limit: 64, null: false
    t.string "state", limit: 32, null: false
    t.bigint "repository_id"
    t.string "scope_type", limit: 64, null: false
    t.bigint "scope_id"
    t.string "delivery_track", limit: 128
    t.bigint "parent_work_unit_id"
    t.bigint "source_repository_id"
    t.string "source_remote_kind", limit: 64
    t.string "source_ref", limit: 255
    t.bigint "target_repository_id"
    t.string "target_remote_kind", limit: 64
    t.string "target_ref", limit: 255
    t.bigint "workflow_id"
    t.string "blocked_reason", limit: 64
    t.datetime "blocked_until"
    t.bigint "blocked_by_user_id"
    t.json "blocked_details"
    t.boolean "pause_requested", default: false, null: false
    t.bigint "preempted_by_work_unit_id"
    t.string "preemption_reason", limit: 64
    t.datetime "started_at"
    t.datetime "finished_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "active_dedup_key", limit: 512
    t.datetime "blocked_at"
    t.index ["active_dedup_key"], name: "idx_work_units_active_dedup_key_unique", unique: true
    t.index ["blocked_reason", "blocked_until"], name: "idx_work_units_blocked_wakeup"
    t.index ["kind", "state", "repository_id"], name: "idx_work_units_kind_state_repo"
    t.index ["parent_work_unit_id"], name: "idx_work_units_parent"
    t.index ["preempted_by_work_unit_id"], name: "idx_work_units_preempted_by"
    t.index ["scope_type", "scope_id", "state"], name: "idx_work_units_scope_state"
    t.index ["work_intent_id", "state"], name: "idx_work_units_intent_state"
    t.index ["workflow_id"], name: "idx_work_units_workflow"
  end

  create_table "worker_environment_gaps", force: :cascade do |t|
    t.string "hostname", null: false
    t.string "worker_storage_key"
    t.integer "repository_id"
    t.string "missing_kind", null: false
    t.string "missing_name"
    t.integer "run_id"
    t.json "evidence"
    t.datetime "detected_at", null: false
    t.datetime "expires_at", null: false
    t.datetime "cleared_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["hostname", "cleared_at"], name: "idx_worker_environment_gaps_host_active"
    t.index ["repository_id", "cleared_at"], name: "idx_worker_environment_gaps_repo_active"
  end

  create_table "worker_host_health_samples", force: :cascade do |t|
    t.string "hostname", null: false
    t.string "role", null: false
    t.string "version", null: false
    t.datetime "observed_at", null: false
    t.float "cpu_used_percent"
    t.float "load_1m"
    t.float "load_5m"
    t.float "load_15m"
    t.float "memory_used_percent"
    t.bigint "memory_available_bytes"
    t.bigint "memory_total_bytes"
    t.float "data_root_used_percent"
    t.bigint "data_root_available_bytes"
    t.bigint "data_root_total_bytes"
    t.float "cpu_pressure_some"
    t.float "cpu_pressure_full"
    t.float "io_pressure_some"
    t.float "io_pressure_full"
    t.json "raw_metrics", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "worker_storage_key"
    t.json "capabilities"
    t.json "capability_diagnostics"
    t.json "desired_version"
    t.json "macos_updater_status"
    t.index ["hostname", "observed_at"], name: "idx_worker_health_hostname_observed"
    t.index ["hostname", "role", "observed_at"], name: "idx_worker_host_health_samples_host_role_observed", unique: true
    t.index ["observed_at"], name: "index_worker_host_health_samples_on_observed_at"
    t.index ["role", "observed_at", "hostname"], name: "idx_worker_health_role_observed_host"
    t.index ["worker_storage_key", "role", "observed_at"], name: "idx_worker_health_storage_role_observed"
  end

  create_table "workflow_activity_events", force: :cascade do |t|
    t.datetime "occurred_at", null: false
    t.string "event_type", null: false
    t.string "source", null: false
    t.string "severity", default: "info", null: false
    t.string "app_revision"
    t.string "hostname"
    t.integer "pid"
    t.integer "repository_id"
    t.integer "epic_id"
    t.integer "job_id"
    t.integer "workflow_id"
    t.integer "step_id"
    t.integer "run_id"
    t.string "trigger_kind"
    t.string "workflow_state"
    t.string "step_kind"
    t.string "run_state"
    t.string "reason_key"
    t.float "duration_ms"
    t.text "message", null: false
    t.json "metadata", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "queue_role"
    t.index ["epic_id"], name: "index_workflow_activity_events_on_epic_id"
    t.index ["event_type", "occurred_at"], name: "idx_workflow_activity_type_occurred"
    t.index ["job_id", "occurred_at"], name: "idx_workflow_activity_job_occurred"
    t.index ["job_id"], name: "index_workflow_activity_events_on_job_id"
    t.index ["occurred_at"], name: "index_workflow_activity_events_on_occurred_at"
    t.index ["reason_key", "occurred_at"], name: "idx_workflow_activity_reason_occurred"
    t.index ["repository_id", "occurred_at"], name: "idx_workflow_activity_repo_occurred"
    t.index ["repository_id"], name: "index_workflow_activity_events_on_repository_id"
    t.index ["run_id", "occurred_at"], name: "idx_workflow_activity_run_occurred"
    t.index ["run_id"], name: "index_workflow_activity_events_on_run_id"
    t.index ["step_id"], name: "index_workflow_activity_events_on_step_id"
    t.index ["trigger_kind", "occurred_at"], name: "idx_workflow_activity_trigger_occurred"
    t.index ["workflow_id", "occurred_at"], name: "idx_workflow_activity_workflow_occurred"
    t.index ["workflow_id"], name: "index_workflow_activity_events_on_workflow_id"
  end

  create_table "workflow_artifact_values", force: :cascade do |t|
    t.integer "workflow_id", null: false
    t.string "key", null: false
    t.text "value", limit: 16777215, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["workflow_id", "key"], name: "index_workflow_artifact_values_on_workflow_id_and_key", unique: true
    t.index ["workflow_id"], name: "index_workflow_artifact_values_on_workflow_id"
  end

  create_table "workflow_outcome_overrides", force: :cascade do |t|
    t.integer "job_id", null: false
    t.integer "workflow_id"
    t.integer "step_id"
    t.string "actor_type", null: false
    t.integer "actor_id", null: false
    t.string "gate_kind", null: false
    t.string "gate_identity", null: false
    t.string "original_outcome", null: false
    t.string "candidate_head_sha", null: false
    t.string "candidate_tree_sha"
    t.string "candidate_base_sha"
    t.string "plan_version"
    t.string "prompt_version"
    t.string "evidence_digest", null: false
    t.string "fingerprint_digest", null: false
    t.string "channel", null: false
    t.text "reason", null: false
    t.json "permission_decision", null: false
    t.datetime "consumed_at"
    t.string "invalidation_cause"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.virtual "active_fingerprint_digest", type: :string, as: "CASE WHEN invalidation_cause IS NULL THEN fingerprint_digest ELSE NULL END", stored: true
    t.index ["active_fingerprint_digest"], name: "idx_workflow_outcome_overrides_active_fingerprint", unique: true
    t.index ["actor_type", "actor_id"], name: "index_workflow_outcome_overrides_on_actor"
    t.index ["fingerprint_digest"], name: "idx_workflow_outcome_overrides_fingerprint_lookup"
    t.index ["job_id", "created_at"], name: "idx_workflow_outcome_overrides_job_created"
    t.index ["job_id"], name: "index_workflow_outcome_overrides_on_job_id"
    t.index ["step_id"], name: "index_workflow_outcome_overrides_on_step_id"
    t.index ["workflow_id"], name: "index_workflow_outcome_overrides_on_workflow_id"
  end

  create_table "workflow_source_snapshots", force: :cascade do |t|
    t.bigint "workflow_id", null: false
    t.string "source_sha", null: false
    t.string "source_ref", null: false
    t.string "tree_sha"
    t.string "fingerprint"
    t.bigint "creator_step_id", null: false
    t.datetime "published_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "prepare_fingerprint"
    t.index ["creator_step_id"], name: "index_workflow_source_snapshots_on_creator_step_id"
    t.index ["prepare_fingerprint", "id"], name: "idx_wf_source_snapshots_prepare_fingerprint"
    t.index ["workflow_id", "published_at"], name: "idx_workflow_source_snapshots_current"
  end

  create_table "workflow_step_resource_profiles", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.string "agent_provider", limit: 64, null: false
    t.string "trigger_kind", limit: 64, null: false
    t.string "step_kind", limit: 64, null: false
    t.string "grader_name", limit: 128, default: "", null: false
    t.string "job_kind", limit: 64, default: "", null: false
    t.integer "sample_count", default: 0, null: false
    t.integer "attributed_sample_count", default: 0, null: false
    t.float "p50_duration_seconds"
    t.float "p90_duration_seconds"
    t.float "p99_duration_seconds"
    t.float "p50_cpu_pressure"
    t.float "p90_cpu_pressure"
    t.float "p99_cpu_pressure"
    t.float "p50_io_pressure"
    t.float "p90_io_pressure"
    t.float "p99_io_pressure"
    t.float "p50_memory_used_percent"
    t.float "p90_memory_used_percent"
    t.float "p99_memory_used_percent"
    t.float "p50_attributed_duration_seconds"
    t.float "p90_attributed_duration_seconds"
    t.float "p99_attributed_duration_seconds"
    t.float "p50_attributed_cpu_pressure"
    t.float "p90_attributed_cpu_pressure"
    t.float "p99_attributed_cpu_pressure"
    t.float "p50_attributed_io_pressure"
    t.float "p90_attributed_io_pressure"
    t.float "p99_attributed_io_pressure"
    t.float "p50_attributed_memory_used_percent"
    t.float "p90_attributed_memory_used_percent"
    t.float "p99_attributed_memory_used_percent"
    t.float "timeout_rate", default: 0.0, null: false
    t.float "failure_rate", default: 0.0, null: false
    t.datetime "last_observed_at"
    t.integer "profile_version", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "process_attributed_sample_count", default: 0, null: false
    t.integer "host_pressure_sample_count", default: 0, null: false
    t.string "attribution_quality", limit: 32, default: "host_correlated", null: false
    t.float "p50_process_attributed_duration_seconds"
    t.float "p90_process_attributed_duration_seconds"
    t.float "p99_process_attributed_duration_seconds"
    t.float "p50_process_attributed_cpu_seconds"
    t.float "p90_process_attributed_cpu_seconds"
    t.float "p99_process_attributed_cpu_seconds"
    t.float "p50_process_attributed_cpu_percent"
    t.float "p90_process_attributed_cpu_percent"
    t.float "p99_process_attributed_cpu_percent"
    t.bigint "p50_process_attributed_memory_bytes"
    t.bigint "p90_process_attributed_memory_bytes"
    t.bigint "p99_process_attributed_memory_bytes"
    t.bigint "p50_process_attributed_io_bytes"
    t.bigint "p90_process_attributed_io_bytes"
    t.bigint "p99_process_attributed_io_bytes"
    t.float "p50_host_pressure_cpu"
    t.float "p90_host_pressure_cpu"
    t.float "p99_host_pressure_cpu"
    t.float "p50_host_pressure_io"
    t.float "p90_host_pressure_io"
    t.float "p99_host_pressure_io"
    t.float "p50_host_pressure_memory_used_percent"
    t.float "p90_host_pressure_memory_used_percent"
    t.float "p99_host_pressure_memory_used_percent"
    t.index ["last_observed_at"], name: "idx_workflow_step_resource_profiles_observed"
    t.index ["repository_id", "agent_provider", "trigger_kind", "step_kind", "grader_name", "job_kind"], name: "idx_workflow_step_resource_profiles_key", unique: true
    t.index ["repository_id"], name: "index_workflow_step_resource_profiles_on_repository_id"
  end

  create_table "workflow_visual_evidences", force: :cascade do |t|
    t.integer "workflow_id", null: false
    t.integer "run_id", null: false
    t.integer "step_id", null: false
    t.string "stable_id", null: false
    t.integer "sequence", null: false
    t.string "status", null: false
    t.datetime "captured_at", null: false
    t.json "page_identity"
    t.json "viewport"
    t.string "device"
    t.json "subject"
    t.string "content_digest", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "submission_failed_at"
    t.index ["run_id", "content_digest"], name: "index_workflow_visual_evidences_on_run_id_and_content_digest"
    t.index ["run_id", "sequence"], name: "index_workflow_visual_evidences_on_run_id_and_sequence", unique: true
    t.index ["run_id"], name: "index_workflow_visual_evidences_on_run_id"
    t.index ["stable_id"], name: "index_workflow_visual_evidences_on_stable_id", unique: true
    t.index ["status", "captured_at"], name: "index_workflow_visual_evidences_on_status_and_captured_at"
    t.index ["step_id"], name: "index_workflow_visual_evidences_on_step_id"
    t.index ["workflow_id"], name: "index_workflow_visual_evidences_on_workflow_id"
  end

  create_table "workflow_warnings", force: :cascade do |t|
    t.integer "job_id", null: false
    t.integer "workflow_id", null: false
    t.integer "step_id"
    t.integer "created_job_id"
    t.string "kind", null: false
    t.string "severity", default: "medium", null: false
    t.string "title", null: false
    t.string "state", default: "pending", null: false
    t.text "suggested_prompt"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.json "evidence"
    t.index ["created_job_id"], name: "index_workflow_warnings_on_created_job_id"
    t.index ["job_id", "created_at"], name: "index_workflow_warnings_on_job_id_and_created_at"
    t.index ["job_id", "state"], name: "index_workflow_warnings_on_job_id_and_state"
    t.index ["job_id"], name: "index_workflow_warnings_on_job_id"
    t.index ["kind"], name: "index_workflow_warnings_on_kind"
    t.index ["state"], name: "index_workflow_warnings_on_state"
    t.index ["step_id"], name: "index_workflow_warnings_on_step_id"
    t.index ["workflow_id"], name: "index_workflow_warnings_on_workflow_id"
  end

  create_table "workflow_workspace_events", force: :cascade do |t|
    t.integer "workflow_id", null: false
    t.string "event_type", null: false
    t.string "hostname"
    t.string "storage_key"
    t.string "actor", null: false
    t.string "reason"
    t.json "details"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["workflow_id", "created_at", "id"], name: "idx_workflow_workspace_events_timeline"
    t.index ["workflow_id"], name: "index_workflow_workspace_events_on_workflow_id"
  end

  create_table "workflows", force: :cascade do |t|
    t.string "agent_provider", default: "claude", null: false
    t.text "chain_template"
    t.datetime "cleaned_up_at"
    t.datetime "created_at", null: false
    t.integer "failure_count", default: 0, null: false
    t.string "failure_reason"
    t.datetime "finished_at"
    t.integer "job_id", null: false
    t.datetime "started_at"
    t.string "state", default: "queued", null: false
    t.string "trigger_kind", null: false
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.string "worker_hostname"
    t.string "worker_storage_key"
    t.boolean "workflow_admission_override_present", default: false, null: false
    t.datetime "workflow_admission_override_at"
    t.string "priority", default: "medium", null: false
    t.string "model"
    t.string "effort_level"
    t.bigint "entity_revision", default: 0, null: false
    t.string "planned_execution_project_label"
    t.string "planned_execution_target_label"
    t.json "planned_execution_capabilities"
    t.string "planned_execution_source"
    t.string "workspace_lifecycle_state"
    t.string "last_workspace_hostname"
    t.string "last_workspace_storage_key"
    t.integer "provider_account_id"
    t.string "problem_code", limit: 100
    t.json "problem_evidence"
    t.string "problem_provenance", limit: 32
    t.index ["cleaned_up_at"], name: "index_workflows_on_cleaned_up_at"
    t.index ["job_id", "created_at"], name: "index_workflows_on_job_id_and_created_at"
    t.index ["job_id", "finished_at", "id"], name: "idx_workflows_job_finished_latest"
    t.index ["job_id", "state", "finished_at", "id"], name: "idx_workflows_job_state_finished_latest"
    t.index ["job_id", "state"], name: "idx_workflows_job_state"
    t.index ["job_id", "trigger_kind", "created_at", "id"], name: "idx_workflows_job_trigger_created_id"
    t.index ["job_id"], name: "index_workflows_on_job_id"
    t.index ["last_workspace_storage_key"], name: "index_workflows_on_last_workspace_storage_key"
    t.index ["provider_account_id"], name: "index_workflows_on_provider_account_id"
    t.index ["state", "created_at", "id"], name: "idx_workflows_state_created_at"
    t.index ["state", "finished_at", "job_id"], name: "idx_workflows_state_finished_job"
    t.index ["state", "started_at", "id"], name: "idx_workflows_state_started_at"
    t.index ["trigger_kind", "finished_at", "job_id"], name: "idx_workflows_throughput_trigger_finished"
    t.index ["trigger_kind", "state", "started_at", "job_id"], name: "idx_workflows_throughput_trigger_state_started"
    t.index ["user_id"], name: "index_workflows_on_user_id"
    t.index ["worker_hostname", "state", "id"], name: "idx_workflows_worker_hostname_state_id"
    t.index ["worker_storage_key"], name: "index_workflows_on_worker_storage_key"
    t.index ["workflow_admission_override_present", "workflow_admission_override_at", "updated_at", "id"], name: "idx_workflows_admission_override_recent"
  end

  create_table "workspace_reuse_outcomes", force: :cascade do |t|
    t.integer "repository_id", null: false
    t.integer "workflow_id", null: false
    t.integer "step_id", null: false
    t.integer "run_id", null: false
    t.string "kind", limit: 32, null: false
    t.string "outcome", limit: 64, null: false
    t.string "prepare_fingerprint", limit: 64
    t.string "storage_key"
    t.string "backend", limit: 64, null: false
    t.string "materialization_method", limit: 32
    t.text "fallback_reason"
    t.integer "grader_count"
    t.decimal "duration_seconds", precision: 12, scale: 3
    t.bigint "bytes"
    t.datetime "occurred_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["kind", "outcome", "occurred_at"], name: "idx_workspace_reuse_kind_outcome_time"
    t.index ["occurred_at", "id"], name: "idx_workspace_reuse_retention"
    t.index ["prepare_fingerprint", "backend", "occurred_at"], name: "idx_workspace_reuse_fingerprint_backend_time"
    t.index ["repository_id", "occurred_at"], name: "idx_workspace_reuse_repo_time"
    t.index ["repository_id"], name: "index_workspace_reuse_outcomes_on_repository_id"
    t.index ["run_id"], name: "index_workspace_reuse_outcomes_on_run_id"
    t.index ["step_id"], name: "index_workspace_reuse_outcomes_on_step_id"
    t.index ["workflow_id"], name: "index_workspace_reuse_outcomes_on_workflow_id"
  end
end
