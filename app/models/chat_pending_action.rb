class ChatPendingAction < ApplicationRecord
  include PendingActions::Invocation

  TOOL_CALL_ANCHOR_REPAIR_SCAN_LIMIT = 250
  TOOL_CALL_ANCHOR_REPAIR_MAX_AGE = 1.day

  attr_accessor :suppress_outcome_notification, :outcome_transition_pending

  ACTIONS = %w[
    cancel_job
    close_job
    close_job_successfully
    retry_job
    base_refresh_retry_job
    rebase_job
    force_rebase
    detach_job
    restack_epic
    archive_epic
    reopen_job
    approve_job
    unapprove_job
    force_fail_job
    unland_job
    unland_epic
    fire_scheduled_task_now
    monitor_create
    monitor_update
    monitor_pause
    monitor_resume
    monitor_run_now
    monitor_acknowledge
    monitor_investigate
    create_repo_document
    create_coworker
    escalate_coworker_grants
    delete_repo_document
    delete_design_doc
    poll_job_feedback
    run_visual_review
    run_visual_diff
    check_job_mergeability
    answer_agent_question
    delegate_issue
    pause_landing_queue
    resume_landing_queue
    submit_chat_feedback
    complete_implement_step
    emergency_land
    submit_coding_changes
    reopen_epic_and_attach_job
    admin_kill_process
    admin_mysql_kill_query
    admin_reap_stale_runs
    admin_pause_polling
    admin_unpause_polling
    admin_pause_runs
    admin_unpause_runs
    admin_clear_github_cache
    admin_maintenance_task
    admin_pause_user_scheduling
    admin_unpause_user_scheduling
    admin_retry_step
    admin_cleanup_workspace
    admin_refresh_installations
    reconcile_job_state
    force_state_transition
    cancel_stale_work
    hold_job
    hold_job_relaunches
    eject_train_member
    rebuild_merge_train
    reset_job
    reenqueue_work
    repair_queue_affinity
    force_landing_recheck
    manual_agentic_run
    adopt_current_pr_head
    replace_pr_branch_with_workflow_output
    retry_from_current_pr_branch
    rerun_ci_repair
    retire_terminal_work_unit
    mark_ci_repair_noop
    override_landing_blocker_once
    wake_landing_queue
    repair_provider_circuit_evidence
    clear_provider_circuit
    wake_provider_admission
    mutate_provider_routing_rules
    grant_permission
    deny_permission
    revoke_permission
    create_permission_lease
    revoke_permission_lease
    apply_permission_preset
    cancel_authorization_request
    override_job_planned_execution
    local_tool_call
    coworker_tool_call
    spawn_coworker_chat
    spawn_syrus_chat
    authorized_tool_call
    workflow_outcome_override
    coworker_permission_request
    coworker_permission_revocation
    spawn_chat
    accept_insights
    dismiss_insights
    retire_insights
  ].freeze
  ACTION_TYPES = %w[ schedule_recurring ].freeze
  # A coworker's approval card that runs the tool on approval: the generic
  # one, and the ones a coworker tool registers under its own name so its
  # approval_effect is honoured (Mcp::Tools::AuthorizationSupport).
  COWORKER_TOOL_CALL_ACTIONS = %w[ coworker_tool_call spawn_coworker_chat spawn_syrus_chat ].freeze
  # Actions whose payload["job_id"] should resolve to a target Job resource
  # link on pending-action cards. Single source of truth for both
  # App::ChatMessagePayload (message-anchored pending actions) and
  # ChatSerialization (the live/unanchored pending-actions list) so the two
  # surfaces can't drift out of sync again (see App::Presentation's
  # pending_action_label/detail comment for the earlier incident this
  # pattern is modeled on).
  JOB_RESOURCE_ACTIONS = %w[
    cancel_job
    close_job
    close_job_successfully
    retry_job
    base_refresh_retry_job
    force_fail_job
    unland_job
    override_job_planned_execution
    rebase_job
    force_rebase
    detach_job
    reopen_job
    poll_job_feedback
    run_visual_review
    run_visual_diff
    check_job_mergeability
    answer_agent_question
    submit_chat_feedback
    force_landing_recheck
    override_landing_blocker_once
    complete_implement_step
    emergency_land
    manual_agentic_run
    adopt_current_pr_head
    replace_pr_branch_with_workflow_output
    retry_from_current_pr_branch
    reconcile_job_state
    force_state_transition
    cancel_stale_work
    hold_job
    hold_job_relaunches
    eject_train_member
    rebuild_merge_train
    reset_job
    reenqueue_work
    repair_queue_affinity
    rerun_ci_repair
    mark_ci_repair_noop
    workflow_outcome_override
  ].freeze
  EPIC_RESOURCE_ACTIONS = %w[
    restack_epic
    archive_epic
    unland_epic
  ].freeze
  EMPTY_PAYLOAD_ACTIONS = %w[
    admin_reap_stale_runs
    admin_pause_polling
    admin_unpause_polling
    admin_pause_runs
    admin_unpause_runs
    admin_clear_github_cache
    admin_refresh_installations
    pause_landing_queue
    resume_landing_queue
  ].freeze
  STATES = %w[ queued pending confirming confirmed rejected cancelled failed dismissed non_actionable ].freeze
  CHECKPOINT_STATES = %w[waiting resuming resumed resume_failed cancelled non_resumable].freeze
  NONTERMINAL_CHECKPOINT_STATES = %w[waiting resuming resume_failed].freeze
  TERMINAL_REQUEST_STATES = %w[confirmed rejected cancelled failed dismissed non_actionable].freeze
  REQUEST_KINDS = %w[ legacy_action authorization_request ].freeze
  REQUESTED_BY = %w[ agent operator ].freeze

  # A confirmation writes progress as it works, so an action sitting in
  # `confirming` without a touch for this long is one whose worker stopped
  # without recording an outcome -- killed mid-perform by a deploy, or failed
  # so early that the failure could not be written. Nothing else moves it, and
  # the card renders from the anchored message, so without a sweep it spins
  # forever and cannot be dismissed.
  CONFIRMATION_STALL_GRACE = 15.minutes

  class ConfirmationStalled < StandardError; end

  attribute :payload, :json, default: -> { {} }
  attribute :before_snapshot, :json, default: -> { {} }
  attribute :after_snapshot, :json, default: -> { {} }
  attribute :delivery_metadata, :json, default: -> { {} }
  attribute :checkpoint_payload, :json, default: -> { {} }

  belongs_to :chat_session, optional: true
  belongs_to :repository, optional: true
  belongs_to :user
  belongs_to :origin, polymorphic: true, optional: true
  belongs_to :subject, polymorphic: true, optional: true
  belongs_to :result, polymorphic: true, optional: true
  belongs_to :tool_call_message, class_name: "ChatMessage", foreign_key: :chat_message_id, optional: true
  belongs_to :pending_action_group, optional: true, inverse_of: :chat_pending_actions
  belongs_to :outcome_message, class_name: "ChatMessage", optional: true
  has_one :message, class_name: "ChatMessage", foreign_key: :pending_action_id, dependent: :nullify, inverse_of: :pending_action
  has_many :authorization_items, class_name: "PendingActionItem", dependent: :destroy, inverse_of: :chat_pending_action
  has_many :occurrences, class_name: "PendingActionOccurrence", dependent: :destroy, inverse_of: :chat_pending_action
  has_many :transitions, class_name: "PendingActionTransition", dependent: :delete_all, inverse_of: :chat_pending_action

  enum :state, STATES.index_with(&:itself), validate: true

  before_validation :derive_owner_from_chat_session, if: :derive_from_chat_session?
  before_validation :derive_origin_from_chat_session, if: :derive_from_chat_session?
  before_validation :share_chat_session_as_origin
  before_validation :activate_authorization_deduplication
  before_update :release_terminal_deduplication, if: :will_save_change_to_state?
  before_update :cancel_obsolete_checkpoint, if: :will_save_change_to_state?
  before_update :capture_transition_changes
  after_create :record_creation_transition!
  after_update :capture_outcome_transition, if: :saved_change_to_state?
  after_update :remember_outcome_transition, if: :saved_change_to_state?
  after_update :record_captured_transitions!
  after_rollback :clear_outcome_transition
  after_create_commit :broadcast_pending_action_created
  after_update_commit :broadcast_pending_action_state_updated, if: :broadcastable_state_change?
  after_update_commit :notify_chat_of_outcome

  validates :action, inclusion: { in: ACTIONS }, allow_nil: true
  validates :action_type, inclusion: { in: ACTION_TYPES }, allow_nil: true
  validates :request_kind, inclusion: { in: REQUEST_KINDS }
  validates :requested_by, presence: true, inclusion: { in: REQUESTED_BY }, if: :note_action?
  validates :payload, presence: true, if: -> { legacy_action? && !empty_payload_action? }
  validates :origin, :subject, presence: true, if: :authorization_request?
  validate :known_action, if: :legacy_action?
  validate :payload_matches_action, if: :legacy_action?
  validate :queued_actions_are_job_scoped, if: :legacy_action?
  validate :repository_matches_chat_session, if: :session_ownership_changed?
  validate :user_matches_chat_session, if: :session_ownership_changed?
  validate :valid_authorization_checkpoint

  scope :actionable, -> { where(deduplication_active: true, non_actionable_at: nil) }
  scope :waiting_for_permission, -> { where(request_kind: "authorization_request", checkpoint_state: NONTERMINAL_CHECKPOINT_STATES) }
  scope :stalled_confirming, -> { where(state: "confirming").where(updated_at: ..CONFIRMATION_STALL_GRACE.ago) }

  def self.find_equivalent(deduplication_key)
    return if deduplication_key.blank?

    actionable.find_by(deduplication_key: deduplication_key)
  end

  def self.create_or_find_authorization_request!(attributes)
    create!(attributes.merge(request_kind: "authorization_request"))
  rescue ActiveRecord::RecordNotUnique
    find_equivalent(attributes[:deduplication_key] || attributes["deduplication_key"]) || raise
  end

  def legacy_action?
    request_kind == "legacy_action"
  end

  def authorization_request?
    request_kind == "authorization_request"
  end

  def actionable?
    non_actionable_at.nil? && !dismissed? && !non_actionable?
  end

  def ready_for_authorized_invocation?(reload: true)
    return false unless authorization_request?

    items = reload ? authorization_items.reload : authorization_items.load
    items.any? && items.all?(&:approved?)
  end

  def mark_non_actionable!(reason)
    with_lock do
      return false unless actionable?

      authorization_items.pending.find_each { |item| item.mark_non_actionable!(reason) }
      update!(state: "non_actionable", non_actionable_at: Time.current, non_actionable_reason: reason)
    end
    true
  end

  def record_delivery!(metadata: {}, at: Time.current)
    update!(
      delivery_state: "delivered",
      delivered_at: at,
      delivery_attempts: delivery_attempts + 1,
      last_delivery_error: nil,
      delivery_metadata: delivery_metadata.to_h.merge(metadata.to_h.stringify_keys)
    )
  end

  def record_delivery_failure!(error, metadata: {})
    update!(
      delivery_state: "failed",
      delivery_attempts: delivery_attempts + 1,
      last_delivery_error: "#{error.class}: #{error.message}",
      delivery_metadata: delivery_metadata.to_h.merge(metadata.to_h.stringify_keys)
    )
  end

  def checkpoint_authorization!(payload: {}, at: Time.current)
    with_lock do
      return false unless authorization_request? && actionable? && checkpoint_state.blank?

      update!(
        checkpoint_state: "waiting",
        checkpoint_payload: payload.to_h.deep_stringify_keys,
        checkpointed_at: at,
        last_resume_error: nil
      )
    end
    true
  end

  def begin_authorization_resume!(at: Time.current)
    transition_checkpoint!(from: %w[waiting resume_failed], to: "resuming",
      resume_started_at: at, resume_attempts: resume_attempts.to_i + 1, last_resume_error: nil)
  end

  def complete_authorization_resume!(at: Time.current)
    transition_checkpoint!(from: %w[resuming], to: "resumed", resumed_at: at, last_resume_error: nil)
  end

  def fail_authorization_resume!(error)
    transition_checkpoint!(from: %w[resuming], to: "resume_failed", last_resume_error: "#{error.class}: #{error.message}")
  end

  def mark_checkpoint_non_resumable!(reason)
    transition_checkpoint!(from: %w[waiting resume_failed], to: "non_resumable", last_resume_error: reason.to_s)
  end

  # `lock!` reloads the row and clears association caches, which made every
  # with_lock re-query the chat session and user we had already loaded. Those
  # records are not the locked row, so carry them across the reload.
  def lock!(*)
    preserved = %i[chat_session user origin subject].filter_map do |name|
      assoc = association(name)
      [ name, assoc.target ] if assoc.loaded?
    end
    super.tap do
      preserved.each do |name, target|
        assoc = association(name)
        reflection = assoc.reflection
        same_record = if !reflection.belongs_to?
          target.nil? || target.public_send(reflection.foreign_key) == id
        elsif target.nil?
          public_send(reflection.foreign_key).nil?
        else
          target.id == public_send(reflection.foreign_key) &&
            (!reflection.polymorphic? || target.class.polymorphic_name == public_send(reflection.foreign_type))
        end
        if same_record
          assoc.target = target
        end
      end
    end
  end

  def confirm!(user: nil)
    return false unless start_confirmation!(
      user: user,
      status: "running",
      step: "Starting pending action..."
    )

    execute_confirmation!(raise_on_error: true)
  end

  def enqueue_confirmation!(user: nil)
    return false unless start_confirmation!(
      user: user,
      status: "queued",
      step: "Waiting for background worker..."
    )

    ChatPendingActionConfirmationJob.perform_later(id)
    true
  end

  def start_confirmation!(user: nil, status:, step:)
    raise ActiveRecord::RecordNotFound, "pending action belongs to another user" if user && self.user != user

    with_lock do
      return false unless pending?

      if authorization_request? && !ready_for_authorized_invocation?
        errors.add(:base, "authorization request prerequisites must be approved before execution")
        raise ActiveRecord::RecordInvalid, self
      end

      raise ActiveRecord::RecordInvalid, self unless valid?
      update!(
        state: "confirming",
        execution_status: status,
        execution_step: step,
        execution_error: nil,
        execution_error_code: nil,
        execution_started_at: nil,
        execution_finished_at: nil
      )
      true
    end
  end

  def execute_confirmation!(raise_on_error: false, finalize: true)
    command = PendingActions.for(action_key).new(self)
    # Non-repair actions go straight to their execution label so the progress
    # row is written (and broadcast) once instead of twice.
    start_step = command.repair_action? ? "Starting pending action..." : command.execution_label
    return false unless claim_confirmation_execution!(start_step)

    raise ActiveRecord::RecordInvalid, self unless valid?

    command.authorize_execution!
    command.revalidate_availability!
    repair_targets = command.repair_snapshot_targets
    if command.repair_action?
      ApplicationRecord.transaction do
        update_confirmation_progress!("running", "Capturing before snapshot...")
        update!(before_snapshot: PendingActions::RepairAuditSnapshot.capture(repair_targets))
        record_repair_admin_action!(nil, outcome: "prepared", intent: true)
      end
    end

    if execution_step != command.execution_label
      ApplicationRecord.transaction do
        update_confirmation_progress!("running", command.execution_label)
      end
    end
    record = command.execute
    return true if record.equal?(PendingActions::Base::DEFERRED_CONFIRMATION)

    if command.repair_action?
      begin
        ApplicationRecord.transaction do
          update_confirmation_progress!("running", "Capturing after snapshot...")
          update!(after_snapshot: PendingActions::RepairAuditSnapshot.capture(repair_targets))
        end
      rescue StandardError => e
        return complete_repair_with_audit_failure!(record, e, finalize: finalize)
      end
    end

    ApplicationRecord.transaction do
      if command.repair_action?
        repair_outcome = command.confirmation_outcome.presence || (before_snapshot == after_snapshot ? "noop" : "applied")
        begin
          record_repair_admin_action!(record, outcome: repair_outcome)
        rescue StandardError => e
          return complete_repair_with_audit_failure!(record, e, finalize: finalize)
        end
      else
        repair_outcome = "applied"
      end
      if finalize
        complete_confirmation!(record, outcome: repair_outcome,
          step: repair_outcome == "applied" ? "Applied." : repair_outcome.to_s.humanize + ".")
      else
        updates = {
          execution_status: "waiting", execution_step: "Waiting for refresh workflow to finish...",
          execution_error: nil,
          execution_error_code: nil
        }
        updates[:result] = record if record
        update!(updates)
      end
    end
    true
  rescue StandardError => e
    fail_confirmation!(e)
    raise if raise_on_error

    false
  end

  def complete_confirmation!(record = nil, outcome: "applied", step: "Applied.")
    with_lock do
      unless confirming?
        return record_late_confirmation!(record, outcome:, step:) if stalled_confirmation_failure?

        return false
      end

      updates = {
        state: "confirmed",
        confirmed_at: Time.current,
        execution_status: outcome,
        execution_step: step,
        execution_error: nil,
        execution_error_code: nil,
        execution_finished_at: Time.current
      }
      updates[:result] = record if record
      update!(updates)
    end
  end

  def complete_sequenced_confirmation!
    complete_confirmation!(outcome: "applied", step: "Refresh workflow succeeded.")
  end

  def update_confirmation_progress!(status, step)
    update!(
      execution_status: status,
      execution_step: step,
      execution_started_at: execution_started_at || Time.current
    )
  end

  def claim_confirmation_execution!(step)
    started_at = Time.current
    claimed = self.class.where(id:, state: "confirming", execution_started_at: nil).update_all(
      execution_status: "running",
      execution_step: step,
      execution_started_at: started_at,
      updated_at: started_at
    )
    return false unless claimed == 1

    assign_attributes(execution_status: "running", execution_step: step, execution_started_at: started_at, updated_at: started_at)
    clear_changes_information
    broadcast_pending_action_updated
    true
  end

  # The one path that must never raise. A command that writes progress from
  # inside another record's transaction -- `progress!` within a `job.with_lock`
  # block, say -- leaves this record dirty when that transaction rolls back,
  # because the rollback restores the attributes it had going in. `with_lock`
  # refuses to lock a record with unpersisted changes, so the handler would
  # raise over the failure it was called to record, the action would stay in
  # `confirming` forever behind a spinner, and the real error would be replaced
  # by one about locking. Discard the attributes and record what happened.
  def fail_confirmation!(error)
    rejected = error.is_a?(RepairEligibility::Ineligible)
    reload if changed?
    with_lock do
      return false unless confirming?

      if error.is_a?(PendingActions::AuthorizationLapsed)
        return update!(
          state: "cancelled",
          cancelled_at: Time.current,
          execution_status: "rejected",
          execution_step: "Withdrawn: the request lapsed before it was approved.",
          execution_error: "#{error.class}: #{error.message}",
          execution_error_code: error.class.name,
          execution_finished_at: Time.current
        )
      end

      if error.is_a?(PendingActions::PreconditionMoot)
        return update!(
          state: "cancelled",
          cancelled_at: Time.current,
          execution_status: "moot",
          execution_step: "Cancelled: #{error.message}",
          execution_error: "#{error.class}: #{error.message}",
          execution_error_code: error.reason_code,
          execution_finished_at: Time.current
        )
      end

      update!(
        state: "failed",
        execution_status: rejected ? "rejected" : "failed",
        execution_step: rejected ? "Rejected after eligibility revalidation." : "Failed.",
        execution_error: "#{error.class}: #{error.message}",
        execution_error_code: error.class.name,
        execution_finished_at: Time.current
      )
    end
  rescue ActiveRecord::RecordNotFound
    false
  end

  # A decided denial is a result for the interrupted caller. Ordinary
  # rejections and cancellations still discard obsolete checkpoints.
  def reject_with_authorization_denial!
    @delivering_denial = true
    update!(state: "rejected", rejected_at: Time.current)
  ensure
    @delivering_denial = false
  end

  def reject!(user: nil)
    raise ActiveRecord::RecordNotFound, "pending action belongs to another user" if user && self.user != user

    with_lock do
      return false unless pending?

      update!(state: "rejected", rejected_at: Time.current)
    end
  end

  def cancel!(user: nil)
    raise ActiveRecord::RecordNotFound, "pending action belongs to another user" if user && self.user != user

    with_lock do
      return false unless pending? || queued?

      update!(state: "cancelled", cancelled_at: Time.current)
    end
  end

  def dismiss!(user: nil)
    raise ActiveRecord::RecordNotFound, "pending action belongs to another user" if user && self.user != user

    if authorization_request?
      with_lock do
        return true if state == "dismissed"
        return false unless state.in?(%w[pending non_actionable failed])

        update!(state: "dismissed", dismissed_at: dismissed_at || Time.current)
      end
      return true
    end

    return false unless terminal?

    ensure_outcome_notification!
    update!(dismissed_at: Time.current) unless dismissed_at?
    true
  end

  def terminal?
    confirmed? || rejected? || cancelled? || failed?
  end

  def stalled_confirmation?
    confirming? && updated_at.present? && updated_at <= CONFIRMATION_STALL_GRACE.ago
  end

  # Moves a stalled confirmation to `failed` so it stops presenting itself as
  # live work. Safe to call on anything: it answers false unless the action is
  # genuinely stuck.
  def fail_stalled_confirmation!
    with_lock do
      return false unless stalled_confirmation?

      update!(
        state: "failed",
        execution_status: "failed",
        execution_step: "Failed.",
        execution_error: "#{ConfirmationStalled}: confirmation stopped without recording an outcome; " \
          "last progress was #{execution_step.presence || 'none'}",
        execution_error_code: ConfirmationStalled.name,
        execution_finished_at: Time.current
      )
    end
  end

  def ensure_outcome_notification!
    return outcome_message if pending_action_group_id.present? || !terminal?

    message = nil
    with_lock do
      message = outcome_message || legacy_outcome_message

      unless message
        text = ChatPendingActionOutcomeNotification.new(self).acknowledgment(outcome: state)
        message = chat_session.messages.create!(
          role: "system",
          invalidate_realtime_tail: true,
          content: {
            "text" => text,
            "source" => ChatPendingActionOutcomeNotification::SOURCE,
            "outcome" => state,
            "pending_action_id" => id,
            "action_kind" => action_key,
            "execution_status" => execution_status
          },
          skip_turn_trigger: true
        )
        chat_session.pin_chat_provider!
      end
      update_columns(outcome_message_id: message.id, updated_at: Time.current) if outcome_message_id != message.id

      if !legacy_outcome_record? && outcome_wake_enqueued_at.blank?
        wake_chat = origin if origin.is_a?(ChatSession) && origin_id != chat_session_id
        wake_message = if wake_chat
          wake_chat.messages.create!(role: "system", content: message.content, skip_turn_trigger: false)
        else
          message
        end
        ChatTurnJob.perform_later(wake_message.chat_session_id, wake_message.id)
        update_columns(outcome_wake_enqueued_at: Time.current, updated_at: Time.current)
      end
    end
    message || outcome_message
  end

  # A failed card reports something that already happened -- the chat also
  # carries the failure notice -- so it leaves on its own after this long,
  # whether or not anyone dismissed it.
  FAILED_CARD_VISIBLE_FOR = 1.hour

  def visible_in_chat_payload?
    return false if dismissed_at? || dismissed?
    return pending_action_group.visible_in_chat_payload? if pending_action_group
    return (execution_finished_at || updated_at).after?(FAILED_CARD_VISIBLE_FOR.ago) if failed?
    return true unless terminal?

    outcome_message_id.blank?
  end

  def group_outcome
    return "skipped" if execution_status.in?(%w[noop rejected skipped no_longer_eligible]) || rejected? || cancelled?
    return "failed" if execution_status == "partial" || failed?
    return "applied" if confirmed?

    nil
  end

  def promote!
    with_lock do
      return false unless queued?

      update!(state: "pending")
      broadcast_pending_action_updated
      true
    end
  end

  def self.promote_queued_for_job!(job)
    queued.where(repository_id: job.repository_id).find_each do |action|
      action.promote! if action.job_scoped_to?(job)
    end
  end

  def self.cancel_queued_for_job!(job)
    queued.where(repository_id: job.repository_id).find_each do |action|
      action.cancel! if action.job_scoped_to?(job)
    end
  end

  def job_scoped_to?(job)
    payload.to_h["job_id"].to_s == job.id.to_s
  end

  def anchor_message
    tool_call_message || message
  end

  def self.anchor_to_tool_call!(chat_session:, pending_action_id:, tool_use_id:)
    return if pending_action_id.blank? || tool_use_id.blank?

    pending_action = chat_session.pending_actions.find_by(id: pending_action_id)
    tool_message = chat_session.messages.find_by(role: "tool_use", tool_use_id: tool_use_id.to_s)
    return unless pending_action && tool_message

    ChatMessage.transaction do
      pending_action.update_columns(chat_message_id: tool_message.id, tool_use_id: tool_use_id.to_s, updated_at: Time.current)
      chat_session.messages
        .where(pending_action_id: pending_action.id)
        .where.not(id: tool_message.id)
        .update_all(pending_action_id: nil)
      tool_message.update_columns(pending_action_id: pending_action.id)
    end

    pending_action
  end

  def self.anchor_recent_to_tool_call!(chat_session:, pending_action_id:, tool_use_id:)
    return if pending_action_id.blank? || tool_use_id.blank?

    pending_action = chat_session.pending_actions
      .where(created_at: TOOL_CALL_ANCHOR_REPAIR_MAX_AGE.ago..)
      .find_by(id: pending_action_id)
    return unless pending_action

    anchor_to_tool_call!(
      chat_session: chat_session,
      pending_action_id: pending_action.id,
      tool_use_id: tool_use_id
    )
  end

  def self.pending_action_id_from_tool_result(tool_result_content)
    parsed = pending_action_tool_result_hash(tool_result_content)
    return unless parsed.is_a?(Hash)

    parsed&.fetch("pending_action_id", nil) ||
      parsed&.fetch(:pending_action_id, nil) ||
      parsed&.fetch("pending_confirmation_id", nil) ||
      parsed&.fetch(:pending_confirmation_id, nil)
  end

  def self.repair_tool_call_anchors_for!(chat_session)
    # A pending action can become terminal before this repair runs. Keep
    # every visible card eligible so its final outcome remains anchored to
    # the tool call that created it.
    unanchored_actions = chat_session.pending_actions
      .where(dismissed_at: nil, chat_message_id: nil)
      .select(:id, :chat_session_id, :tool_use_id, :created_at)
      .to_a
    return if unanchored_actions.blank?

    unanchored_actions.select { |action| action.tool_use_id.present? }.each do |action|
      anchor_to_tool_call!(
        chat_session: chat_session,
        pending_action_id: action.id,
        tool_use_id: action.tool_use_id
      )
    end

    legacy_unanchored_ids = unanchored_actions
      .select { |action| action.tool_use_id.blank? && action.created_at >= TOOL_CALL_ANCHOR_REPAIR_MAX_AGE.ago }
      .map(&:id)
    return if legacy_unanchored_ids.blank?

    chat_session.messages
      .where(role: "tool_result")
      .where.not(tool_use_id: [ nil, "" ])
      .reorder(id: :desc)
      .limit(TOOL_CALL_ANCHOR_REPAIR_SCAN_LIMIT)
      .to_a
      .reverse_each do |message|
        pending_action_id = pending_action_id_from_tool_result(tool_result_payload(message))
        next unless legacy_unanchored_ids.include?(pending_action_id.to_i)

        anchor_to_tool_call!(
          chat_session: chat_session,
          pending_action_id: pending_action_id,
          tool_use_id: message.tool_use_id
        )
      end
  end

  private

  def self.tool_result_payload(message)
    if message.content.is_a?(Hash) && message.content["type"] == "tool_result"
      message.content["content"] || message.content["result"]
    else
      message.content
    end
  end

  def self.pending_action_tool_result_hash(tool_result_content)
    case tool_result_content
    when Hash
      tool_result_content
    when String
      JSON.parse(tool_result_content)
    when Array
      text = tool_result_content
        .find { |block| block.is_a?(Hash) && (block["type"] || block[:type]) == "text" }
        &.then { |block| block["text"] || block[:text] }
      text.present? ? JSON.parse(text) : nil
    end
  rescue JSON::ParserError, TypeError
    nil
  end

  # Owner/origin only need deriving when the record is new or re-pointed at a
  # different chat session; re-deriving on every progress update re-loaded the
  # session, its owner, and its repository for nothing.
  # Progress/outcome updates never touch ownership, so skip re-checking it
  # (each check loads the session, its repository, and its owner).
  def session_ownership_changed?
    new_record? || will_save_change_to_chat_session_id? ||
      will_save_change_to_repository_id? || will_save_change_to_user_id?
  end

  def derive_from_chat_session?
    new_record? || will_save_change_to_chat_session_id?
  end

  def derive_owner_from_chat_session
    return unless chat_session

    self.repository ||= chat_session.repository
    self.user ||= chat_session.user
  end

  def derive_origin_from_chat_session
    self.origin ||= chat_session
  end

  # The origin of a chat-born request is usually the very chat session we
  # already hold; reuse that instance instead of loading a second copy.
  def share_chat_session_as_origin
    return unless chat_session && origin_type == "ChatSession" && origin_id == chat_session_id
    return if association(:origin).loaded?

    association(:origin).target = chat_session
  end

  def activate_authorization_deduplication
    self.deduplication_active = true if authorization_request? && deduplication_key.present? && deduplication_active.nil? && actionable?
  end

  def release_terminal_deduplication
    self.deduplication_active = nil if state.in?(%w[confirmed rejected cancelled failed dismissed non_actionable])
  end

  def cancel_obsolete_checkpoint
    return if @delivering_denial && state == "rejected" && checkpoint_state == "waiting"

    # RunJob still has to claim a delivered continuation after confirmation.
    return if state == "confirmed" && origin_type == "Run" && checkpoint_state == "resuming"

    return unless checkpoint_state.in?(NONTERMINAL_CHECKPOINT_STATES)
    return unless state.in?(TERMINAL_REQUEST_STATES)

    self.checkpoint_state = "cancelled"
  end

  def transition_checkpoint!(from:, to:, **attributes)
    changed = false
    with_lock do
      return false unless checkpoint_state.in?(from)

      update!(attributes.merge(checkpoint_state: to))
      changed = true
    end
    changed
  end

  def valid_authorization_checkpoint
    if checkpoint_state.present? && !authorization_request?
      errors.add(:checkpoint_state, :authorization_requests_only)
    end
    if checkpoint_state.present? && !CHECKPOINT_STATES.include?(checkpoint_state)
      errors.add(:checkpoint_state, :unsupported_checkpoint_state)
    end
    if checkpoint_state.present? && !origin.is_a?(AuthorizationCheckpointOrigin)
      errors.add(:origin, :unsupported_authorization_checkpoint)
    end
    errors.add(:checkpoint_payload, :must_be_json_object) unless checkpoint_payload.is_a?(Hash)
    errors.add(:checkpointed_at, :required_for_authorization_checkpoint) if checkpoint_state.present? && checkpointed_at.blank?
  end

  def capture_transition_changes
    @pending_action_state_change = state_change_to_be_saved
    @checkpoint_state_change = checkpoint_state_change_to_be_saved
  end

  def record_captured_transitions!
    record_checkpoint_transition!(*@checkpoint_state_change) if @checkpoint_state_change
    record_state_transition!(*@pending_action_state_change) if @pending_action_state_change
  ensure
    @checkpoint_state_change = @pending_action_state_change = nil
  end

  def record_checkpoint_transition!(from, to)
    transitions.create!(
      event_type: "checkpoint_state_changed",
      from_state: from,
      to_state: to,
      metadata: { "resume_attempts" => resume_attempts.to_i }
    )
  end

  def note_action?
    action.present?
  end

  def action_key
    action.presence || action_type
  end

  def empty_payload_action?
    EMPTY_PAYLOAD_ACTIONS.include?(action_key)
  end

  def known_action
    errors.add(:base, :unknown_pending_action) if action.blank? && action_type.blank?
  end

  def payload_matches_action
    command = PendingActions.for(action_key).new(self)
    command.validate_payload(errors)
    command.validate_availability(errors) if new_record? && errors.empty?
  rescue PendingActions::UnknownAction
    # unknown actions are caught by known_action validation
  end

  def record_repair_admin_action!(record, outcome:, intent: false)
    AdminAction.log!(
      user: user,
      action: "#{intent ? 'repair_intent' : 'repair'}_#{action_key}",
      params: PendingActions::RepairAuditPayload.build(pending_action: self, record: record, outcome: outcome)
    )
  end

  def complete_repair_with_audit_failure!(record, error, finalize:)
    Rails.logger.error("[ChatPendingAction] repair applied but final audit persistence failed pending_action_id=#{id}: #{error.class}: #{error.message}")
    return true unless finalize

    complete_confirmation!(record, outcome: "partial", step: "Repair applied; final audit evidence could not be persisted.")
    true
  end

  def stalled_confirmation_failure?
    failed? && execution_error_code == ConfirmationStalled.name
  end

  def record_late_confirmation!(record, outcome:, step:)
    finished_at = Time.current
    updates = {
      execution_status: "completed_after_timeout",
      execution_step: "Completed after the confirmation timed out: #{step}",
      execution_finished_at: finished_at
    }
    updates[:result] = record if record
    update!(updates)
    transitions.create!(
      sequence: transitions.maximum(:sequence).to_i + 1,
      event_type: "confirmation_completed_late",
      from_state: state,
      to_state: state,
      metadata: { "outcome" => outcome, "step" => step, "completed_at" => finished_at.iso8601(6) }
    )
    true
  end

  def queued_actions_are_job_scoped
    errors.add(:payload, :job_id_required) if queued? && !payload.to_h["job_id"].present?
  end

  def repository_matches_chat_session
    return unless chat_session && repository
    return if chat_session.repository.nil?

    errors.add(:repository, :chat_session_mismatch) if repository_id != chat_session.repository_id
  end

  def user_matches_chat_session
    return unless chat_session && user
    errors.add(:user, :chat_session_mismatch) if user_id != chat_session.user_id
  end

  def notify_chat_of_outcome
    return unless outcome_transition_pending

    self.outcome_transition_pending = false
    return unless chat_session
    return if suppress_outcome_notification
    return unless terminal?

    ensure_outcome_notification!
  end

  # Creating the append-only transition row takes a lock on this record. That
  # reloads it before the commit callbacks run and clears Active Record's
  # saved-change tracking, so a commit guard based on saved_change_to_state?
  # silently misses the outcome. Capture the terminal transition before the
  # audit callback and consume it exactly once after commit instead.
  def capture_outcome_transition
    new_state = saved_change_to_state&.last
    return unless new_state.in?(%w[confirmed rejected cancelled failed])

    @outcome_state_to_notify = new_state
    @outcome_state_to_broadcast = new_state
  end

  def clear_outcome_transition
    self.outcome_transition_pending = false
    @outcome_state_to_notify = nil
    @outcome_state_to_broadcast = nil
  end

  def legacy_outcome_message
    return unless legacy_outcome_record?

    chat_session.messages.where(role: "system").order(id: :desc).limit(200).detect do |candidate|
      content = candidate.content.to_h
      content["source"] == ChatPendingActionOutcomeNotification::SOURCE &&
        content["outcome"] == state &&
        content["text"].to_s.include?(action_key.to_s)
    end
  end

  def legacy_outcome_record?
    self[:legacy_outcome] == true
  end

  def broadcastable_state_change?
    return true if @outcome_state_to_broadcast
    return true if state_changed_in_transaction? && state.in?(%w[confirming confirmed rejected cancelled failed])

    saved_change_to_execution_status? || saved_change_to_execution_step? || saved_change_to_execution_error?
  end

  def broadcast_pending_action_created
    broadcast_pending_action_updated
  end

  def broadcast_pending_action_state_updated
    broadcast_pending_action_updated
  ensure
    @outcome_state_to_broadcast = nil
  end

  def broadcast_pending_action_updated
    return unless chat_session

    # user_matches_chat_session guarantees this is the session's owner, so we
    # avoid resolving the owner through chat participants again.
    AppEvents.broadcast(
      user: user || chat_session.user,
      type: "updated",
      resource: "chat",
      id: chat_session_id,
      changed: [ "pending_action_updated" ],
      payload: {
        action: "pending_action_updated",
        pending_action_id: id,
        chat_message_id: anchor_message&.id,
        state: state,
        execution_status: execution_status,
        execution_step: execution_step,
        execution_error: execution_error
      }
    )
  end

  def record_creation_transition!
    transitions.create!(event_type: "created", to_state: state, metadata: {})
  end

  def remember_outcome_transition
    self.outcome_transition_pending = true if terminal?
  end
  def record_state_transition!(from, to)
    @state_changed_in_transaction = true
    transitions.create!(event_type: "state_changed", from_state: from, to_state: to, metadata: {})
  end

  def state_changed_in_transaction?
    saved_change_to_state? || @state_changed_in_transaction
  end

  public

  def committed!(...)
    super
  ensure
    @state_changed_in_transaction = false
  end

  def rolledback!(...)
    super
  ensure
    @state_changed_in_transaction = false
  end
end
