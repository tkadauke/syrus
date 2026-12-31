class Workflow < ApplicationRecord
  has_many :job_chat_feedbacks, dependent: :nullify
  # Before the dependent: :destroy cascades below run (prepend): lock its Job's
  # whole subtree top down, siblings included, so the cascade's child-first
  # deletes stay in the hierarchical row-lock order (NY40). An association's
  # destroy_all deletes every sibling in one transaction.
  before_destroy(prepend: true) { Lineage.lock_subtree!(job || self) }

  include AuthorizationCheckpointOrigin
  attr_accessor :syncing_from_terminal_work_unit

  def waiting_for_permission?
    super || ChatPendingAction.waiting_for_permission.where(origin: runs).exists?
  end
  include AASM
  include CoalescesJobRollups
  include RecordsStateTransitions
  include Revisionable
  include TracksCommittedColumns
  include BroadcastsJobProgress
  include ValidatesAgentProvider
  include NormalizesPlannedExecutionRequirements
  include Workflow::FailureCarrier

  EPIC_WIDE_TRIGGER_KINDS = Workflow::TriggerKind.epic_wide_values
  PRIORITIES = Job::PRIORITIES
  DEFAULT_PRIORITY = "medium"

  # Marker written to `artifacts["cancelled_reason"]` by
  # Job#cancel_active_workflows_for_rebase! before cancelling a still-active
  # Workflow that a manual "Rebase Now" click is about to supersede. Read by
  # #superseded_cancellation? so propagate_cancel_to_job! leaves the Job's
  # state alone — the rebase Workflow started right after will drive it.
  SUPERSEDED_BY_REBASE_REASON = "superseded_by_rebase"
  # A stack rebase that stopped before touching a branch because its stack
  # cannot be planned yet (an Epic member not materialized). Unlike the
  # superseded reasons, no replacement Workflow follows, so this cancellation
  # still decides the Job's state.
  STACK_REBASE_DEFERRED_REASON = "stack_rebase_deferred"
  SUPERSEDED_BY_NEWER_WORKFLOW_REASON = "superseded_by_newer_workflow"
  SUPERSEDED_BY_STATE_REPAIR_REASON = "superseded_by_state_repair"
  SUPERSEDED_BY_RESET_REASON = "operator_job_reset"
  # Written when an operator dismisses a blocked/stuck auxiliary workflow from
  # the Job page. Treated like a superseded cancellation so the Job's own state
  # is left alone: the auxiliary workflow was never what drove it.
  DISMISSED_BY_OPERATOR_REASON = "dismissed_by_operator"
  # Written when #record_run_failure! fails the Workflow for reaching
  # AppSetting.max_job_failures failed Runs.
  RUN_FAILURE_LIMIT_REASON = "run_failure_limit_reached"

  belongs_to :job
  belongs_to :user
  belongs_to :provider_account, optional: true
  has_many :workflow_warnings, dependent: :destroy
  has_many :workflow_artifact_values, dependent: :destroy, inverse_of: :workflow
  has_many :provider_routing_holds, dependent: :destroy
  has_many :target_health_records, dependent: :nullify
  has_one :work_unit, dependent: nil, inverse_of: :workflow
  has_many :source_snapshots, class_name: "WorkflowSourceSnapshot", dependent: :destroy
  has_many :steps, -> { order(:position, :id) }, dependent: :destroy
  has_many :workflow_outcome_overrides, dependent: :restrict_with_error
  has_many :spawned_processes, dependent: :nullify
  has_many :run_resource_summaries, dependent: :destroy
  has_many :mcp_tool_usages, dependent: :nullify
  has_many :auto_retry_attempts, dependent: :destroy
  has_many :diff_review_comments, dependent: :nullify
  has_many :diff_review_versions, dependent: :nullify
  has_many_attached :visual_artifacts
  has_many :visual_evidences, class_name: "WorkflowVisualEvidence", dependent: :destroy
  has_many :workflow_workspace_events, dependent: :destroy

  # Resolved per validation, not captured at class load: plugin-contributed
  # trigger kinds appear (and disappear) with the plugin, and a frozen array
  # would only ever hold the built-ins.
  # Checked against the live registry only when the kind is set or changed:
  # an existing row keeps the kind it was created with, so work of a disabled
  # plugin's kind can still be cancelled and finished
  # (formal/SyrusModel/PluginDisableRecovery.lean).
  validates :trigger_kind, presence: true
  validates :trigger_kind, inclusion: { in: ->(_) { Workflow::TriggerKind.values } }, if: -> { new_record? || will_save_change_to_trigger_kind? }
  validates_agent_provider
  validates :priority, presence: true, inclusion: { in: PRIORITIES }
  validates :planned_execution_source, inclusion: { in: PlannedExecutionRequirement::SOURCES }, allow_nil: true
  validate :user_matches_job
  validate :job_must_be_open_on_create, on: :create
  before_validation :default_user_from_job, on: :create
  before_validation :default_provider_account
  validate :provider_account_matches_execution
  before_save :sync_workflow_admission_override_metadata

  # Free-form bag of artifacts produced during this workflow. The
  # MCP sidecar's `submit_summary` writes pr_title/pr_body/summary
  # here; future tools (submit_test_plan, etc.) write their own
  # keys. Downstream steps read by key. Schema-less on purpose:
  # adding a new artifact type doesn't require a migration, and
  # the contract between producing-step and consuming-step lives
  # in the Steps::* handler code where it belongs.

  after_save :persist_assigned_external_artifacts

  # JSON-serialized workflow chain declaration used to reconstruct
  # loop nodes after instantiation. Shape:
  #   [{ "type" => "step", "kind" => "prepare" },
  #    { "type" => "loop", "max_iterations" => 5, "steps" => ["implement", "grade"] }]
  serialize :chain_template, coder: JSON

  scope :epic_wide, -> { where(trigger_kind: EPIC_WIDE_TRIGGER_KINDS) }
  scope :terminal, -> { where(state: %w[ succeeded failed cancelled blocked ]) }
  scope :ordered, -> { order(:created_at) }

  def slug
    "WF-#{id}"
  end

  aasm column: :state, whiny_transitions: false do
    # Every event propagates down to Steps and Runs and up to the WorkUnit,
    # intent, Job and Epic, so the ancestry is locked first, top down (NY40).
    # A terminal event can also cancel the Job's other active Workflows
    # (superseded retries, a pending closure); Lineage takes their ancestries
    # too. Locking queries keep the caller's unsaved changes.
    before_all_events { lock_event_lineage! if persisted? }
    after_all_transitions :record_state_transition!
    state :queued, initial: true
    state :running, :succeeded, :failed, :cancelled, :blocked

    event :start do
      # The event-level lock (before_all_events) has taken the ancestry and
      # the WorkUnit's member Jobs; reload the Job as lock! did.
      before { job.reload(lock: true) }
      transitions from: :queued, to: :running,
        after: -> { Workflows::LifecyclePropagation.started!(self) }
    end

    event :succeed do
      transitions from: :running, to: :succeeded,
        after: -> { Workflows::LifecyclePropagation.succeeded!(self) }
    end

    event :fail, before: :ensure_failure_problem do
      transitions from: [ :queued, :running ], to: :failed,
        after: -> { Workflows::LifecyclePropagation.failed!(self); open_repository_config_issue }
    end

    event :cancel do
      transitions from: [ :queued, :running ], to: :cancelled,
        after: -> { Workflows::LifecyclePropagation.cancelled!(self) }
    end

    # A blocked workflow is terminal for AASM purposes, but its WorkUnit stays
    # active (and the Job keeps its needs-attention flag) until something
    # retires them. Dismissing runs the same cancellation propagation as
    # `cancel`, which retires the WorkUnit and releases its locks.
    event :dismiss do
      transitions from: :blocked, to: :cancelled,
        after: -> { Workflows::LifecyclePropagation.cancelled!(self) }
    end

    event :block do
      transitions from: [ :queued, :running ], to: :blocked,
        after: -> { Workflows::LifecyclePropagation.blocked!(self) }
    end

    event :resume_from_answer do
      transitions from: :blocked, to: :running,
        after: -> { Workflows::LifecyclePropagation.started!(self) }
    end

    event :resume_for_execution_takeover do
      before { self.finished_at = nil }
      transitions from: :blocked, to: :queued
    end

    event :reopen do
      transitions from: :failed, to: :running, guards: [ :latest_for_job?, :reusable_authority? ],
        after: -> { Workflows::LifecyclePropagation.reopened!(self) }
    end
  end

  after_update :complete_break_glass, if: :saved_change_to_state_to_terminal?
  after_update_commit :schedule_auto_retry!, if: :saved_change_to_state_to_failed?
  after_update_commit :enforce_job_workflow_runaway_limits_on_fail!, if: :saved_change_to_state_to_failed?
  after_update_commit :wake_workflow_admission_after_completion!, if: :saved_change_to_state_to_terminal?
  after_create_commit :enforce_job_workflow_runaway_limits_on_create!
  after_create_commit :record_workflow_activity_created!
  after_create_commit :link_as_replacement_in_cancellation_attribution
  after_update_commit :record_workflow_activity_state_change!, if: :saved_change_to_state?
  after_commit :invalidate_dashboard_counts

  def saved_change_to_state_to_failed?
    saved_change_to_state? && state == "failed"
  end

  def saved_change_to_state_to_terminal?
    saved_change_to_state? && terminal?
  end

  OPERATOR_DISMISSABLE_STATES = %w[blocked queued running].freeze

  # Implemented-state-compatible workflows that are stuck or in flight can
  # be cancelled/dismissed by an operator from the Job page. Implement and the
  # other primary workflows keep their dedicated controls.
  def operator_dismissable?
    Workflow::TriggerKind.implemented_state_compatible?(trigger_kind) && state.in?(OPERATOR_DISMISSABLE_STATES)
  end

  # One-line reason shown next to the dismiss action so the operator knows what
  # they are dismissing.
  def blocked_reason_text
    return nil unless operator_dismissable?

    cannot_proceed = artifact("cannot_proceed")
    cannot_proceed_reason = cannot_proceed["reason"] if cannot_proceed.is_a?(Hash)
    [ artifact("start_blocked_reason"), cannot_proceed_reason ].find(&:present?)&.to_s&.squish&.truncate(200)
  end

  def epic_wide?
    WorkDefinitions.epic_wide_kinds.include?(trigger_kind)
  end

  def solid_queue_priority
    Workflow::TriggerKind.template_for(trigger_kind).solid_queue_priority(self)
  end

  def coding_takeover_hold?
    queued? && Workflow::TriggerKind.coding_takeover_hold?(trigger_kind)
  end

  def planned_execution_requirement
    PlannedExecutionRequirement.from_stored_record(self)
  end

  def planned_execution_json
    planned_execution_requirement.as_json
  end

  def planned_execution_requirement_for_normalization
    return PlannedExecutionRequirement.default unless job

    if planned_execution_fields_present?
      PlannedExecutionRequirement.from_record(self)
    else
      PlannedExecutionRequirement.from_record(job)
    end
  end

  def planned_execution_fields_present?
    planned_execution_source.present? ||
      planned_execution_capabilities.present? ||
      planned_execution_project_label.present? ||
      planned_execution_target_label.present?
  end

  def enforce_job_workflow_runaway_limits_on_create!
    job.enforce_workflow_runaway_limits!(created_workflow: self)
  end

  def enforce_job_workflow_runaway_limits_on_fail!
    job.enforce_workflow_runaway_limits!(failed_workflow: self)
  end

  def wake_workflow_admission_after_completion!
    WorkflowAdmissionCapacityWakeupJob.perform_later if WorkflowAdmissionCapacityWakeup.deferred_sleepers_exist?
  rescue StandardError => e
    Rails.logger.warn("[WorkflowAdmissionCapacityWakeup] failed to enqueue after Workflow ##{id}: #{e.class}: #{e.message}")
    nil
  end

  def record_workflow_activity_created!
    WorkflowActivity.workflow_created!(self)
  end

  def record_workflow_activity_state_change!
    WorkflowActivity.workflow_state_changed!(self)
  end

  def sync_workflow_admission_override_metadata
    override = artifacts.to_h["workflow_admission_override"]
    self.workflow_admission_override_present = override.present?
    self.workflow_admission_override_at = override.present? ? parse_workflow_admission_override_at : nil
  end

  def parse_workflow_admission_override_at
    value = artifacts.to_h["workflow_admission_decided_at"].to_s
    return if value.blank?

    Time.zone.parse(value)
  rescue ArgumentError, TypeError
    nil
  end

  def job_must_be_open_on_create
    return unless job&.closed?
    return if trigger_kind == "deploy" && job.landed_sha.present?

    errors.add(:job, "is closed")
  end

  # Best-effort workspace teardown. Errors are swallowed (logged at
  # warn level by WorkflowWorkspace.cleanup_for) so a stuck file or
  # missing path can't block a state transition. Writes JobLog entries
  # to the latest run so absence of the log lines signals a missed
  # cleanup.
  # Removes the workspace once every open transaction has committed. A terminal
  # transition runs inside one, and deleting a large workspace (a merge
  # train's took 3.5 minutes) there kept the finish invisible and held the
  # transaction's row locks for the whole deletion. Outside a transaction this
  # runs immediately. If the process dies before it runs, the workspace prune
  # job removes the directory as it does any incomplete cleanup.
  def cleanup_workspace_after_commit!
    # A break-glass tool commits before the repair is validated. Its inverse
    # can reopen this Workflow but cannot recreate a deleted checkout. Leave
    # terminal workspaces to the prune job, which rechecks eligibility.
    return if StateTransition.current_reason_metadata[:break_glass_run]

    ActiveRecord.after_all_transactions_commit do
      cleanup_workspace!
    rescue StandardError => e
      # The terminal state is committed; a failed deletion must not surface in
      # whichever caller finished the Workflow. The prune job retries it.
      Rails.logger.error("[workspace] cleanup after commit failed for Workflow ##{id}: #{e.class}: #{e.message}")
      log_workspace_event("[workspace] cleanup failed (#{e.class}); prune job will retry")
    end
  end

  def cleanup_workspace!
    if cleanup_blocked_by_active_descendants?
      log_workspace_event("[workspace] cleanup deferred — workflow still has active steps, runs, or spawned processes")
      return false
    end

    log_workspace_event("[workspace] cleanup starting")
    cleanup_result = WorkflowWorkspace.cleanup_for(self)
    if cleanup_result == false
      log_workspace_event("[workspace] cleanup deferred — workflow became active during cleanup")
      return false
    end

    if self.class.where(id: id).pick(:cleaned_up_at).present?
      release_landing_validation_prefetch_source!
      purge_prepared_source_snapshot_archives!
      log_workspace_event("[workspace] cleanup complete")
    else
      log_workspace_event("[workspace] cleanup incomplete — directory may still be on disk; prune job will retry")
    end
    true
  end

  # A Step parked on an operator question is neither active nor terminal,
  # but the Workflow is not done while it waits.
  def active_descendants?
    runs.active.exists? || projected_active_steps.any? || steps.where(state: "awaiting_answer").exists?
  end

  def terminal_cleanup_active_descendants?
    runs.active.exists? || stale_terminal_steps.exists?
  end

  # Steps that may not stay active under this terminal Workflow. A failed
  # Workflow keeps its queued tail on purpose -- Retry-from-failed-step
  # continues through it -- so only its running Steps are stale, plus an
  # active publication Step that already failed: cleanup turns that one back
  # into the failed Step the retry resumes from (see
  # #preserve_publication_failure_during_terminal_cleanup?). A succeeded or
  # cancelled Workflow has nothing that may stay active.
  def stale_terminal_steps
    return persisted_active_steps unless failed?

    failed_publication = steps.active
      .where(kind: work_definition.review_publication_step_kinds)
      .where(id: Run.where(state: "failed").select(:step_id))
    steps.where(state: "running").or(failed_publication)
  end

  # Terminal cleanup that respects that tail: on a failed Workflow, live Runs
  # are cancelled without cascading to their Steps (as #failed! does), and
  # only running Steps are cancelled.
  def cancel_stale_terminal_descendants!(reason:)
    return cancel_active_descendants!(reason: reason) unless failed?

    Lineage.lock!(self)
    # Steps before Runs (NY40): killing processes and the cleanup below write
    # Runs, then the stale Steps.
    Step.lock.where(workflow_id: id).order(:id).to_a
    request_live_process_kill!
    Run.where(step_id: steps.select(:id)).active.find_each(&:cancel_without_step_cascade!)
    cancel_active_descendants!(reason: reason, step_scope: stale_terminal_steps)
  end

  def live_descendants?
    runs.active.exists? || active_agent_questions? || projected_running_steps.any? || active_spawned_processes?
  end

  def active_agent_questions?
    AgentQuestion.active.where(run_id: runs.select(:id)).exists?
  end

  def cleanup_blocked_by_active_descendants?
    live_descendants?
  end

  def active_spawned_processes?
    SpawnedProcess.running.where(workflow_id: id).exists? ||
      SpawnedProcess.running.where(run_id: runs.select(:id)).exists?
  end

  def step_state_projections
    projected_steps.map(&:projection)
  end

  def projected_active_steps
    projected_steps.filter_map { |entry| entry.step if entry.projection.active? }
  end

  def projected_running_steps
    projected_steps.filter_map { |entry| entry.step if entry.projection.visible_state == "running" }
  end

  def projected_active_step_ids
    projected_active_steps.map(&:id)
  end

  def projected_running_step_ids
    projected_running_steps.map(&:id)
  end

  def persisted_active_step_ids
    persisted_active_steps.pluck(:id)
  end

  def persisted_active_steps
    steps.active
  end

  ProjectedStep = Data.define(:step, :projection)

  def projected_steps
    loaded_steps = steps.includes(:runs).order(:position, :id).to_a
    loaded_steps.map do |step|
      ProjectedStep.new(step: step, projection: Steps::StateProjection.for(step, runs: step.runs.to_a))
    end
  end

  # Cancel every still-active Step + Run under this Workflow. Called
  # from the `cancel` event's after-callback above. Cancels Runs first
  # so that the Step's terminal transition observes Runs already
  # cancelled — keeps the per-Run audit trail honest. Idempotent:
  # already-terminal records are skipped (may_cancel? returns false).
  # Cancel any :queued / :running Runs left on
  # this workflow when it transitions to :failed. Unlike
  # cancel_active_descendants! (used by Workflow#cancel), this
  # deliberately does NOT cancel Steps — Workflow#fail preserves the
  # chain shape so "Retry from failed step" can reopen the failed
  # Step and let the dispatcher advance through the still-queued
  # downstream tail. Uses update_columns to bypass Run's
  # cascade_cancel_to_workflow! callback, which would otherwise
  # cancel the Run's Step and break that contract.
  # When a workflow starts, drive the Job into :running (or :landing
  # for auto_merge, but that's handled by LandingQueueProcessor's
  # explicit start_landing! call before instantiating the workflow).
  # Skips for auto_merge so Workflow#start on auto_merge doesn't
  # spuriously try to transition an :approved Job to :running.
  def propagate_start_to_job!
    # A Workflow driven through start! only to reach a terminal state from
    # :queued is not actually starting -- WorkUnits::TerminalWorkflowSync does
    # that to match an already-terminal WorkUnit. Propagating it moved the Job
    # out of :implemented, and the succeed! that immediately follows then saw a
    # Job it was willing to mark_failed! when no PR was published, so repairing
    # a stale Workflow could fail a Job that was perfectly fine.
    #
    # Keyed on that synchronization, like WorkUnits::WorkflowLifecycle, and not
    # on the WorkUnit being terminal: a genuine reopen of a failed Workflow has
    # a terminal unit too, and it really is starting work.
    return if syncing_from_terminal_work_unit

    Workflows::JobLifecyclePropagation.start!(self)
  end

  def sync_work_unit_running!
    WorkUnits::WorkflowLifecycle.started!(self)
  end

  def sync_work_unit_terminal!(state)
    WorkUnits::WorkflowLifecycle.terminal!(self, state: state)
  end

  # When a workflow fails, drive the Job into :failed so the operator
  # can decide between Retry (failed → queued) and Close. Skips for
  # auto_merge — that has its own fail_landing flow that returns
  # :landing → :implemented (RunJob#record_landing_failure!).
  # Skips for coding_handoff/local_mode_handoff because their hooks own
  # state transitions and optional chat notifications.
  #
  # When the failing step raised NoChangesProduced (agent ran correctly
  # but found nothing to do), the Job closes successfully with
  # closure_reason=not_needed. That makes the outcome terminal and lets
  # dependent Jobs proceed without operator acknowledgement.
  def propagate_fail_to_job!
    Workflows::JobLifecyclePropagation.fail!(self)
  end

  def propagate_cancel_to_job!
    Workflows::JobLifecyclePropagation.cancel!(self)
  end

  # A newer Workflow on the Job is the replacement for a recently superseded
  # one whose replacement was not known when the cancellation was recorded.
  def link_as_replacement_in_cancellation_attribution
    job.workflows.where(state: "cancelled").where("id < ?", id).reorder(id: :desc).limit(5).each do |candidate|
      Workflows::CancellationAttribution.link_replacement!(candidate, self)
    end
  rescue StandardError => e
    Rails.logger.warn("[Workflow##{id}] replacement attribution link failed: #{e.class}: #{e.message}")
  end

  def superseded_cancellation?
    artifact("cancelled_reason").in?([
      SUPERSEDED_BY_REBASE_REASON,
      SUPERSEDED_BY_NEWER_WORKFLOW_REASON,
      SUPERSEDED_BY_STATE_REPAIR_REASON,
      SUPERSEDED_BY_RESET_REASON,
      DISMISSED_BY_OPERATOR_REASON
    ])
  end

  # When a workflow succeeds, the Job's state usually has already
  # been advanced by step-level callbacks (Steps::PrOpen calls
  # mark_implemented! when the initial workflow opens its PR;
  # AutoApprovalRule transitions :running → :implemented → :approved
  # after a successful grade). This is the catch-all for follow-up
  # workflows (pr_comment, ci_failure, retry that pushed to an
  # existing PR) whose chains don't include pr_open: the Job is
  # still :running and needs to return to :implemented now that the
  # follow-up work is done.
  #
  # The :failed escape hatch covers two recovery scenarios:
  #   1. workflow.reopen → workflow.succeed without going through a
  #      fresh propagate_start_to_job (Job sat at :failed the entire
  #      time the reopened workflow ran).
  #   2. A polling-instantiated follow-up workflow ran on a :failed
  #      Job — propagate_start_to_job! no-op'd at workflow.start
  #      because may_start_running? rejects :failed. Without the
  #      escape, the Job would silently stay :failed forever.
  def propagate_succeed_to_job!
    Workflows::JobLifecyclePropagation.succeed!(self)
  end

  def pr_publication_missing_after_success?
    Workflows::JobLifecyclePropagation.new(self).pr_publication_missing_after_success?
  end

  def terminal_descendant_outcome
    return :failed if uncleared_retry_until_barrier?

    disallowed_failure = steps.failed.detect do |step|
      next false if step.superseded_retry_until_failure?
      next false if step.details.to_h["try_branch_expanded"] == true

      Step::Kind.fetch(step.kind).fail_policy == :default
    end
    return :failed if disallowed_failure

    terminal_step = steps
      .reorder(position: :desc, id: :desc)
      .detect do |step|
        next false if step.superseded_retry_until_failure?
        next true unless step.skipped?

        Step::Kind.fetch(step.kind).fail_policy == :advance
      end

    return :succeeded if terminal_step&.succeeded?
    return :succeeded if terminal_step&.skipped? && Step::Kind.fetch(terminal_step.kind).fail_policy == :advance
    return :failed if terminal_step&.failed?
    return :failed if terminal_step&.cancelled?

    nil
  end

  def uncleared_retry_until_barrier?
    # Sorted in Ruby: with loop_id in the WHERE no index serves the position
    # order, and MySQL filesorts whole steps rows (Workflows::StepPreloader).
    Workflows::StepPreloader
      .sorted(steps.where.not(loop_id: [ nil, "" ]), descending: true)
      .each_with_object({}) do |step, latest_by_loop|
        next unless retry_until_barrier_step?(step)
        next if step.retry_until_barrier_superseded?

        latest_by_loop[step.loop_id] ||= step
      end
      .values
      .any? { |step| !step.succeeded? }
  end

  # Workflow#reopen drives :failed → :running for "Retry from failed
  # step." Keep the parent Job in sync with that live workflow. If the
  # original failure pushed the Job to :failed, retry_after_failure!
  # first returns it to :queued; start_running! then makes the
  # dashboard reflect that work is active again.
  def propagate_reopen_to_job!
    Workflows::JobLifecyclePropagation.reopen!(self)
  end

  def cancel_orphan_active_runs!
    Lineage.lock!(self)
    # Steps before Runs (NY40): killing processes writes Runs, and the
    # descendant cleanup that follows writes this Workflow's Steps.
    Step.lock.where(workflow_id: id).order(:id).to_a
    request_live_process_kill!
    Run.where(step_id: steps.select(:id)).active.find_each do |run|
      next unless run.cancel_columns_if_active!

      RunResourceSummary.refresh_for(run.reload(lock: true))
      restore_failure_behind_unstarted_retry!(run)
    end
  end

  # A Step reopened for a retry whose fresh Run is cancelled here, before it
  # ever started, has not been retried: its failure still stands. Left queued,
  # the failed Workflow showed a Step that was neither failed nor running
  # behind a cancelled Run, and recovery found no failed Step to resume from
  # and offered only a restart from base. Put it back to failed so the earlier
  # failed Run stays the Step's evidence and Retry resumes from it. The Step's
  # failure cascade is a no-op: the Workflow is already failed.
  def restore_failure_behind_unstarted_retry!(run)
    return if run.started_at.present?

    step = steps.find_by(id: run.step_id)
    return unless step&.queued?
    return unless step.runs.where("id < ?", run.id).reorder(id: :desc).first&.failed?

    step.declare_failure_problem_from_runs(evidence: { reason: "failure_behind_unstarted_retry" })
    step.fail!
    step.save!
  end
  private :restore_failure_behind_unstarted_retry!

  def cancel_active_descendants!(reason: "terminal_workflow_active_descendants", step_scope: persisted_active_steps)
    # Reapers and repairs call this outside a Workflow event, so the
    # ancestry is taken here too; held rows re-lock for free (NY40).
    Lineage.lock!(self)
    # Killing live processes and cancelling Runs write Runs, and cancelling a
    # Run writes its Step, so the Steps are locked before any Run, parents
    # before children (NY40).
    # A Step parked on an operator question is neither active nor terminal;
    # terminal cleanup retires it and its question so a later answer (or the
    # answer timeout) cannot resume work on a finished Workflow.
    active_steps = (step_scope.to_a + steps.where(state: "awaiting_answer").to_a).uniq
    Step.lock.where(id: active_steps.map(&:id)).order(:id).to_a if active_steps.any?
    request_live_process_kill!
    AgentQuestion.active.where(run_id: runs.select(:id)).find_each do |question|
      question.withdraw!(source: "workflow_terminal")
    end
    Step.suppress_cancel_cascade do
      cancellation_details = active_descendant_cancellation_details(reason)
      attribution_ref = Workflows::CancellationAttribution.new(self).step_reference
      publication_failure_step_ids = active_steps.filter_map do |step|
        step.id if preserve_publication_failure_during_terminal_cleanup?(step, reason: reason)
      end

      runs.where(state: Run::ACTIVE_STATES + [ "awaiting_answer" ]).find_each do |run|
        if publication_failure_step_ids.include?(run.step_id)
          # Run cancellation normally cascades to its owning Step. Publication
          # retries are the narrow exception: this unused Run is cancelled,
          # while the already-established Step failure remains retryable.
          RunResourceSummary.refresh_for(run.reload(lock: true)) if run.cancel_columns_if_active!
        elsif run.may_cancel?
          run.finished_at = Time.current
          run.cancel!
        end
      end

      active_steps.each do |step|
        # The Step's ancestry, then the Step reloaded as with_lock would
        # (NY40): outside a transaction the cleanup's own lock above is
        # already released.
        Step.transaction do
          Lineage.lock!(step)
          step.reload(lock: true)
          if publication_failure_step_ids.include?(step.id)
            step.finished_at = Time.current
            step.declare_failure_problem_from_runs(evidence: { reason: "publication_failure_preserved_during_cleanup" })
            step.fail!
            next
          end

          next unless step.may_cancel?

          step.cancellation_reason = reason
          step.details = step.details.to_h.merge(cancellation_details)
          # First attribution wins: repeated cleanup must not overwrite the root cause.
          if attribution_ref && step.details[Workflows::CancellationAttribution::STEP_DETAIL_KEY].blank?
            step.details = step.details.merge(Workflows::CancellationAttribution::STEP_DETAIL_KEY => attribution_ref)
          end
          step.finished_at = Time.current
          step.cancel!
        end
      end
    end
  end

  def preserve_publication_failure_during_terminal_cleanup?(step, reason:)
    failed? &&
      reason == "cancel_terminal_workflow_active_descendants" &&
      work_definition.review_publication_step_kinds.include?(step.kind) &&
      step.runs.failed.exists? &&
      step.may_fail?
  end
  private :preserve_publication_failure_during_terminal_cleanup?

  def terminal?
    succeeded? || failed? || cancelled? || blocked?
  end

  def request_live_process_kill!
    run_ids = runs.select(:id)
    SpawnedProcess
      .running
      .where("workflow_id = :workflow_id OR run_id IN (:run_ids)", workflow_id: id, run_ids: run_ids)
      .find_each { |process| process.request_kill! }
  rescue StandardError => e
    Rails.logger.warn("[Workflow##{id}] failed to request spawned process kills: #{e.class}: #{e.message}")
  end

  def active_descendant_cancellation_details(reason)
    source_step = steps.where(state: "failed").reorder(position: :desc, id: :desc).first
    {
      "cancelled_by" => "terminal_workflow_cleanup",
      "cancelled_reason" => reason,
      "cancelled_workflow_id" => id,
      "cancelled_workflow_state" => state,
      "cancelled_source_step_id" => source_step&.id,
      "cancelled_source_step_kind" => source_step&.kind
    }.compact
  end

  def runs
    Run.where(step_id: steps.select(:id)).order(:created_at)
  end

  # Narrow latest-Run lookup. `runs` selects whole rows, and a Run carries two
  # MEDIUMTEXT diff columns; ordering those rows across this Workflow's step
  # ids cannot be served by (step_id, created_at, id), so MySQL filesorts rows
  # wide enough to exhaust the sort buffer and raise `Out of sort memory`.
  # Picking the id with a narrow sort and then loading the single row is the
  # same answer without the wide sort. Prefer this over `runs.order(...).last`.
  def latest_run
    id = Run.where(step_id: steps.select(:id)).reorder(created_at: :desc, id: :desc).pick(:id)
    id && Run.find_by(id: id)
  end

  def total_cost_usd
    runs.sum(:cost_usd)
  end

  def retry_as_new_workflow_available?
    succeeded? || failed?
  end

  # Failed workflows whose disk workspace is still around — the
  # "Retry from failed step" UI gates on this. Once
  # WorkflowWorkspace.cleanup_for has run (either via the
  # succeed/cancel callback above OR via WorkflowWorkspacePruneJob's
  # daily sweep), retry is no longer possible because committed-but-
  # unpushed work from prior succeeded steps is gone.
  #
  # Also requires this to be the Job's latest workflow: once a newer
  # workflow has started, this one's workspace was eagerly swept and
  # "Retry from this step" would base work on stale state anyway.
  # Collection serializers may supply their batched maximum-id result; the
  # executor omits it and rechecks the database while holding the Job lock.
  def retry_available?(latest_for_job: nil)
    latest = latest_for_job.nil? ? latest_for_job? : latest_for_job
    failed? && cleaned_up_at.nil? && latest
  end

  def latest_for_job?
    job.workflows.maximum(:id) == id
  end

  def superseded_by_newer_successful_publication?
    return false unless job.pr_number.present? || job.fork_review_pr_number.present?
    return false unless publication_branch_name.present?

    job.workflows
       .where(state: "succeeded")
       .where("id > ?", id)
       .any? do |candidate|
         publication_branch_name_for(candidate) == publication_branch_name
       end
  end

  def cancel_superseded_retry_workflows!
    return false unless job.pr_number.present? || job.fork_review_pr_number.present?
    return false unless publication_branch_name.present?

    retry_workflow_ids = WorkUnits::Ownership.active_workflow_ids([ job.id ], kinds: "retry").to_a
    return false if retry_workflow_ids.empty?

    job.workflows
       .where(id: retry_workflow_ids)
       .where("id < ?", id)
       .find_each do |candidate|
         next unless publication_branch_name_for(candidate) == publication_branch_name

         candidate.artifacts = (candidate.artifacts || {}).merge(
           "retry_cancelled_reason" => "superseded",
           "retry_cancelled_at" => Time.current.iso8601,
           "superseded_by_workflow_id" => id
         )
         WorkUnits::WorkflowCancellation.cancel!(
           candidate,
           reason: SUPERSEDED_BY_NEWER_WORKFLOW_REASON,
           cause: { kind: "supersession", initiator_class: "Workflow", initiator_id: id,
                    control_path: "workflow#cancel_superseded_retry_workflows!",
                    source: { "replacement_workflow_id" => id, "workflow_id" => candidate.id } },
           by_work_unit: work_unit,
           artifacts: candidate.artifacts
         )
      end
    true
  end

  # Read-or-default convenience for artifact access. Nil-safe
  # against a freshly-created Workflow whose `artifacts` column
  # hasn't been touched yet.
  def artifact(key)
    key = key.to_s
    return @assigned_external_artifacts[key] if defined?(@assigned_external_artifacts) && @assigned_external_artifacts&.key?(key)

    external = if workflow_artifact_values.loaded?
      workflow_artifact_values.detect { |entry| entry.key == key }
    else
      workflow_artifact_values.find_by(key: key)
    end
    # Match the old JSON-column behavior: callers receive a value snapshot,
    # not the serialized association's mutable object. Mutating that object
    # in place can otherwise make a later locked writer appear unchanged.
    external&.value&.deep_dup
  end

  # Keys this instance staged via `artifacts=` that differ from what it loaded.
  # Callers that must reload before writing carry these over instead of the
  # whole bag, so they never write back a stale value another writer replaced.
  def staged_artifact_changes
    staged = defined?(@assigned_external_artifacts) ? @assigned_external_artifacts.to_h : {}
    return staged unless persisted?

    # Compare against the value as read from the database, not the loaded
    # object: `artifacts` hands out the association's own values, so a caller
    # mutating one in place would otherwise look unchanged.
    loaded = workflow_artifact_values.to_h { |entry| [ entry.key, entry.attribute_in_database(:value) ] }
    staged.reject { |key, value| loaded.key?(key) && loaded[key] == value }
  end

  # Preserve the historical bag-shaped API while keeping growth-bound values
  # out of the frequently updated workflows row.
  def artifacts
    staged = defined?(@assigned_external_artifacts) ? @assigned_external_artifacts.to_h : {}
    return staged unless persisted?

    external = workflow_artifact_values.to_h { |entry| [ entry.key, entry.value ] }
    external.merge(staged)
  end

  def artifacts=(values)
    normalized = values.to_h.deep_stringify_keys
    # Capture only keys this assignment actually observed. A key written by
    # set_artifact! after this snapshot must not be mistaken for an intentional
    # deletion when the save callback runs.
    observed_keys = persisted? ? artifacts.keys : []
    @assigned_external_artifact_deletions = observed_keys - normalized.keys
    @assigned_external_artifacts = normalized
  end

  # ActiveRecord#reload refreshes attributes and associations but knows
  # nothing about the staged artifact assignment kept in these instance
  # variables. Clear it as part of the same refresh contract so stale staged
  # values cannot mask side-table writes made by another Workflow instance.
  def reload(...)
    super.tap do
      @assigned_external_artifacts = nil
      @assigned_external_artifact_deletions = nil
    end
  end

  PENDING_JOB_CLOSURES_ARTIFACT = "pending_job_closures".freeze

  # A Workflow never closes a Job while it is still running: it records the
  # closure here and JobClosure applies it when the Workflow finishes,
  # whatever its outcome. Closing the Workflow's own Job also ends the
  # Workflow after the requesting step (see StepDispatcher), so the close is
  # always its final act. formal/SyrusModel/JobClosure.lean proves no active
  # Workflow then ever works on a closed Job.
  def request_job_closure!(job, reason)
    self.class.transaction do
      locked = self.class.lock.find(id)
      closures = locked.pending_job_closures_by_id.transform_keys(&:to_s).merge(job.id.to_s => reason.to_s)
      locked.set_artifact!(PENDING_JOB_CLOSURES_ARTIFACT, closures)
    end
    workflow_artifact_values.reset
  end

  def pending_job_closures_by_id
    artifact(PENDING_JOB_CLOSURES_ARTIFACT).to_h.to_h { |job_id, reason| [ job_id.to_i, reason.to_s ] }
  end

  def own_job_closure_pending?
    pending_job_closures_by_id.key?(job_id)
  end

  # Append-only artifact write. Inline domain-event subscribers can write
  # artifacts during a step before the step writes its own artifact, so merge
  # against the locked current row rather than a possibly stale instance copy.
  def set_artifact!(key, value)
    key = key.to_s
    self.class.transaction do
      locked = self.class.lock.find(id)
      if value.nil?
        locked.workflow_artifact_values.where(key: key).delete_all
      else
        entry = locked.workflow_artifact_values.find_or_initialize_by(key: key)
        entry.value = value
        # Serialized values may have been read and mutated through another
        # Workflow instance. Force the targeted write instead of relying on
        # serialized dirty tracking to notice the replacement.
        entry.new_record? ? entry.save! : entry.update_column(:value, value)
      end
      if defined?(@assigned_external_artifacts) && @assigned_external_artifacts
        # This key has been persisted directly; do not leave a staged copy
        # that can survive reload and mask a later write from another instance.
        @assigned_external_artifacts.delete(key)
      end
      workflow_artifact_values.reset
      value
    end
  end

  # Remove selected artifacts without replacing values concurrently written
  # through another instance of this Workflow.
  def delete_artifacts!(*keys)
    keys = keys.map(&:to_s)
    self.class.transaction do
      locked = self.class.lock.find(id)
      locked.workflow_artifact_values.where(key: keys).delete_all
      workflow_artifact_values.reset
    end
  end

  # Single call site for mutating chain_template at runtime (e.g. bumping a
  # loop/retry_until node's max_iterations from Steps::GraderFanout). Yields a
  # deep-duped copy of the current template array for the caller to mutate in
  # place, then persists it in the same JSON format the dispatcher's own
  # materialization logic reads.
  def extend_chain!
    template = Array(chain_template).map(&:dup)
    yield template
    update!(chain_template: template)
  end

  # Plugin names detected in this Run's workspace by Steps::Prepare (see
  # RepoPluginDetector), e.g. ["ruby", "syrus-rails", "javascript"]. Empty
  # array if Steps::Prepare hasn't run yet or found no matches; never nil.
  def detected_plugins
    Array(artifact("detected_plugins"))
  end

  # Shared replace-on-type write for the 'typed_artifacts' array, used by
  # both SyrusMcp::SubmitArtifactTool and SyrusMcp::SubmitVisualArtifactTool
  # so the idempotent-replace semantics live in one place. Replace-on-type is
  # scoped to THIS workflow's own array; App::JobDetailPayload#typed_artifacts_json
  # is what decides whether same-type entries from other workflows (other
  # review rounds) are collapsed or kept side by side with provenance.
  #
  # workflow_id/trigger_kind are always known (this workflow); run_id,
  # step_id, base_sha, head_sha, and diff_review_version_id are caller-supplied
  # best-effort provenance and are only recorded when present, so an entry
  # written without them is honestly presentable as "unversioned" downstream.
  def set_typed_artifact!(type:, title:, payload:, original_type: nil, renderer_type: nil,
                           run_id: nil, step_id: nil, base_sha: nil, head_sha: nil, diff_review_version_id: nil)
    entry = {
      "type"         => type,
      "title"        => title,
      "payload"      => payload,
      "created_at"   => Time.current.iso8601,
      "workflow_id"  => id,
      "trigger_kind" => trigger_kind
    }
    entry["original_type"] = original_type if original_type.present?
    entry["renderer_type"] = renderer_type.to_s if renderer_type.present?
    entry["run_id"] = run_id if run_id.present?
    entry["step_id"] = step_id if step_id.present?
    entry["base_sha"] = base_sha if base_sha.present?
    entry["head_sha"] = head_sha if head_sha.present?
    entry["diff_review_version_id"] = diff_review_version_id if diff_review_version_id.present?
    updated = Array(artifact("typed_artifacts")).reject { |e| e["type"] == type }
    updated << entry
    set_artifact!("typed_artifacts", updated)
    entry
  end

  # Increment the workflow's failure counter and auto-fail the
  # workflow if it crosses the threshold. Per-Workflow scope: a
  # bad CiFailure burst doesn't take down a Job whose Initial was
  # clean.
  # Lineage takes the WorkUnit's member Jobs and the Job's other active
  # Workflows with it.
  def lock_event_lineage! = Lineage.lock!(self)

  def record_run_failure!
    # Ancestry first, top down (NY40): auto-failing propagates to the Job.
    # Then reloaded as with_lock would.
    self.class.transaction do
      Lineage.lock!(self)
      reload(lock: true)
      self.failure_count += 1
      if state == "running" && failure_count >= AppSetting.max_job_failures && may_fail?
        # Name the reason: this transition used to leave failure_reason empty,
        # so a Workflow failed by the limit read as failed for no reason.
        reason = run_failure_limit_reason
        self.failure_reason = reason
        self.artifacts = (artifacts || {}).merge(
          "failure_reason" => reason,
          "run_failure_limit" => { "failure_count" => failure_count, "max_job_failures" => AppSetting.max_job_failures }
        )
        # The carrier is the last failed Run's Problem, not the limit itself:
        # the limit says how many times it failed, the Problem says why.
        declare_problem_from_last_failed_run(
          evidence: { failure_count: failure_count, max_job_failures: AppSetting.max_job_failures }
        )
        # Persist the counter and state transition in the same transaction.
        # RunJob may retry this method after a transient lock conflict, so the
        # increment must roll back if the threshold transition cannot commit.
        fail!
      else
        save!
      end
    end
  end

  def reusable_authority?
    !ManualAgenticRun.requires_fresh_confirmation?(self)
  end

  def complete_break_glass
    BreakGlass::Completion.call(self) if trigger_kind == Workflows::BreakGlassRepair.trigger_kind
  end

  def schedule_auto_retry!
    return unless failed? && reusable_authority?

    WorkEngine::Reconciler.request(source: "Workflow", job: job, workflow: self)
  rescue SolidQueue::Job::EnqueueError, ActiveRecord::StatementInvalid => e
    # Runs as an after_update_commit callback on every Workflow that fails,
    # including from deep inside RunJob's own failure-handling cascade
    # (Run#fail! -> Step#fail_workflow! -> Workflow#fail!). A transient DB
    # blip during that exact commit would otherwise raise out of an
    # after_commit callback and crash whatever caller triggered the failure
    # transition, on top of losing the retry. ReapStaleRunsJob's
    # every-minute unscoped reconciler sweep still catches workflows left
    # without a scheduled auto-retry, so it's safe to log and move on.
    Rails.logger.warn(
      "[Workflow##{id}] schedule_auto_retry! failed to enqueue ReconcileJob: #{e.class}: #{e.message}"
    )
  end

  # "run_failure_limit_reached (3/3): <the failure that reached it>". The last
  # failure's own text stays in the reason because landing failure handling
  # reads failure_reason before the Run's diagnostic.
  def run_failure_limit_reason
    prefix = "#{RUN_FAILURE_LIMIT_REASON} (#{failure_count}/#{AppSetting.max_job_failures})"
    last_failed = Run.where(step_id: steps.select(:id), state: "failed").reorder(id: :desc).first
    diagnostic = last_failed&.run_diagnostic
    detail = diagnostic ? "#{diagnostic.error_class}: #{diagnostic.error_message}" : last_failed&.agent_outcome
    [ prefix, detail.presence ].compact.join(": ").squish.truncate(255)
  end

  def first_step
    steps.where(position: 0).first
  end

  def current_step
    entries = projected_steps
    entries.find { |entry| entry.projection.active? }&.step || entries.last&.step
  end

  def current_iteration
    projected_steps
      .select { |entry| entry.projection.active? && entry.step.loop_id.present? }
      .group_by { |entry| entry.step.loop_id }
      .values
      .filter_map { |entries| entries.map { |entry| entry.step.iteration }.compact.max }
      .max
  end

  def trigger_kind_humanized
    trigger_kind.tr("_", " ")
  end

  # Landing-flow workflows own their Job's state through their own
  # machinery (LandingQueueProcessor#start_landing!, the merge/land step,
  # and the fail handler that reverts members), so the generic
  # workflow→Job state propagation (propagate_*_to_job!) and the
  # new-workflow auto-retry path must NOT touch the Job for them.
  LANDING_TRIGGER_KINDS = %w[ auto_merge external_pr_merge merge_train ].freeze
  INFRASTRUCTURE_TRIGGER_KINDS = %w[ main_grader agent_insight main_branch_repair landing_validation merge_train_validation ].freeze

  # Trigger kinds whose workflow template dispatches to the `:runs` queue —
  # the agent-invoking workflows subject to the per-subscription
  # agent-concurrency cap (ProviderAccount#effective_max_concurrent_runs). Derived from the template registry
  # so new trigger kinds are classified automatically. Memoized (registry is
  # static at boot).
  def self.runs_queue_trigger_kinds
    @runs_queue_trigger_kinds ||= Workflow::TriggerKind.values.select do |kind|
      Workflow::TriggerKind.template_for(kind).queue_name == :runs
    end.freeze
  end

  # Per-storage SolidQueue queue that only workers sharing the same durable
  # data root consume (declared in config/queue*.yml). Used to route "Retry
  # from failed step" and post-crash re-enqueues back to a worker that can see
  # the workflow's on-disk workspace. In node-local hostPath deployments this
  # is effectively node affinity; in shared-PVC deployments all workers share
  # one key and can safely share one resume queue.
  def self.resume_queue_name(storage_key)
    "resume-#{storage_key}"
  end

  # Record the worker pod for diagnostics and the durable storage key for
  # resume routing. Cheap update_columns — no callbacks/validation.
  def record_worker_identity!
    host = SyrusVersion.hostname
    storage_key = WorkerStorageIdentity.queue_key
    WorkflowWorkspaceLifecycle.record_identity!(self, hostname: host, storage_key: storage_key, actor: "workflow")
  end
  alias_method :record_worker_hostname!, :record_worker_identity!

  def landing_workflow?
    WorkDefinitions.landing_workflow_kinds.include?(trigger_kind)
  end

  def queued_landing_before_first_run?
    queued? && landing_workflow? && !first_step&.runs&.exists?
  end

  def coding_handoff_workflow?
    trigger_kind == "coding_handoff"
  end

  def local_mode_handoff_workflow?
    trigger_kind == "local_mode_handoff"
  end

  def external_pr_ingest_workflow?
    trigger_kind == "external_pr_ingest"
  end


  # Workflows whose definitions manage their own Job lifecycle via
  # after_success/after_fail hooks skip the normal propagate_*_to_job! cascade.
  # Kept under the legacy method name because many callers still ask whether
  # a workflow should be excluded from ordinary user-work handling.
  def infrastructure_workflow?
    work_definition.manages_own_job_lifecycle?
  end

  # Whether an automatic retry of this workflow continues the failed Step in
  # place, which needs the workspace to still be on disk.
  def resumes_failed_steps?
    policy = work_definition.retry_policy
    policy.automatic? && policy.continuation?(steps.where(state: "failed").order(:position).last)
  rescue WorkDefinitions::UnknownKind
    false
  end

  # An existing Workflow resolves its definition even when the plugin that
  # owns its kind is disabled or unhealthy, so it can still be finished or
  # cancelled; launching new work uses WorkDefinitions.for (NY14).
  def work_definition
    WorkDefinitions.for_existing(trigger_kind)
  end


  # Attaches base64-decoded image bytes as a visual artifact, tagged with
  # `type` in blob metadata so visual_artifact_for(type) can look it up
  # later without parsing filenames. Purges any existing blob for the same
  # type first (replace-on-type, mirroring set_typed_artifact!) so
  # re-submission doesn't leak orphaned blobs. identify: false trusts the
  # caller's validated content_type instead of Marcel's byte-sniffed guess,
  # so the stored blob's content_type always matches what was validated
  # against SubmitVisualArtifactTool::ALLOWED_CONTENT_TYPES and what the
  # typed_artifacts payload records.
  #
  # The bytes are uploaded (StoredUpload) before anything is recorded or the
  # previous blob purged, so a storage failure leaves the old artifact intact.
  def attach_visual_artifact!(type:, data:, content_type:, filename:)
    blob = StoredUpload.blob!(
      io: StringIO.new(data),
      filename: filename,
      content_type: content_type,
      identify: false,
      metadata: { "artifact_type" => type.to_s }
    )
    purge_visual_artifact!(type)
    visual_artifacts.attach(blob)
    visual_artifact_for(type)
  end

  # Finds the attached visual artifact blob for the given type, if any.
  def visual_artifact_for(type)
    visual_artifacts.find { |attachment| attachment.blob.metadata["artifact_type"] == type.to_s }
  end

  # Detach and delete the visual artifact blob for the given type.
  def purge_visual_artifact!(type)
    visual_artifact_for(type)&.purge
  end

  def purge_prepared_source_snapshot_archives!
    source_snapshots.includes(prepared_workspace_archive_attachment: :blob).find_each(&:purge_prepared_workspace_archive!)
  rescue StandardError => e
    Rails.logger.warn("[Workflow] purge prepared source snapshot archives failed for Workflow ##{id}: #{e.class}: #{e.message}")
  end

  def release_landing_validation_prefetch_source!
    LandingValidationPrefetchSource.release!(self)
  rescue StandardError => e
    Rails.logger.warn("[Workflow] release landing validation prefetch source failed for Workflow ##{id}: #{e.class}: #{e.message}")
  end


  private

  def invalidate_dashboard_counts
    return unless App::DashboardChromeCache.count_relevant_change?(committed_columns)

    App::DashboardChromeCache.invalidate_counts!(job&.repository_id, subjects: %w[job workflow])
  end

  def persist_assigned_external_artifacts
    return unless defined?(@assigned_external_artifacts) && @assigned_external_artifacts

    # Write only keys this instance changed. Rewriting an unchanged key would
    # revert a value another writer stored after this instance loaded it.
    assigned = staged_artifact_changes
    # after_save runs inside Active Record's save transaction. Keep the side
    # table replacement in that transaction so a failed artifact write rolls
    # back the workflows row too.
    workflow_artifact_values.where(key: Array(@assigned_external_artifact_deletions)).delete_all
    assigned.each do |key, value|
      if value.nil?
        workflow_artifact_values.where(key: key).delete_all
      else
        write_artifact_value!(key, value)
      end
    end
    workflow_artifact_values.reset
    @assigned_external_artifacts = nil
    @assigned_external_artifact_deletions = nil
  end

  # `(workflow_id, key)` is uniquely indexed, and two saves of the same
  # Workflow raced here: both looked, both saw no row for the key, and both
  # inserted, so the loser raised out of an after_save and failed the Run that
  # was saving. Unlike set_artifact!, this path holds no row lock to serialize
  # behind -- an assignment that leaves the workflows row unchanged performs no
  # UPDATE, so there is no lock to inherit.
  #
  # Adopt the winner's row instead of trusting the lookup. Both failure shapes
  # have to be caught: the model validates key uniqueness, so a contended
  # insert usually raises RecordInvalid from a validation SELECT that lost the
  # same race, and only reaches the index -- RecordNotUnique -- when the two
  # inserts are closer together than that.
  #
  # The candidate is built with `workflow_id`, not through the association:
  # pushing it into a loaded `workflow_artifact_values` leaves a rejected
  # record behind for the next save to autosave into the same duplicate.
  # Its `workflow` is set to this instance directly, which pushes nothing,
  # so the required-workflow validation does not read this row back once
  # per key written.
  def write_artifact_value!(key, value)
    existing = workflow_artifact_values.find_by(key: key)
    return existing.tap { |row| row.update_column(:value, value) } if existing

    WorkflowArtifactValue.new(workflow_id: id, key: key, value: value).tap do |row|
      row.association(:workflow).target = self
      row.save!
    end
  rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
    adopted = workflow_artifact_values.where(key: key).take!
    # Serialized values may have been read and mutated through another
    # instance, so force the write rather than trusting dirty tracking --
    # matching set_artifact!'s reasoning for the same column.
    adopted.tap { |row| row.update_column(:value, value) }
  end

  def retry_until_barrier_step?(step)
    Step::Kind.fetch(step.kind).fail_policy == :loop_iteration
  rescue ArgumentError
    false
  end

  def publication_branch_name
    artifact("publication_branch").presence || job.branch_name.presence
  end

  def publication_branch_name_for(candidate)
    candidate.artifact("publication_branch").presence || candidate.job.branch_name.presence
  end

  def default_user_from_job
    # Share the Job's own user object when it is also the execution owner so
    # in-memory updates to that record stay visible; only load owner_user when
    # execution ownership has been taken over by a different user.
    self.user ||= job && (job.owner_user_id.nil? || job.owner_user_id == job.user_id ? job.user : job.owner_user)
  end

  def default_provider_account
    self.provider_account = nil if provider_account && provider_account.provider_key != agent_provider && will_save_change_to_agent_provider?
    self.provider_account ||= user&.default_provider_account(agent_provider)
  end

  def provider_account_matches_execution
    return unless provider_account
    return if provider_account.user_id == user_id && provider_account.provider_key == agent_provider

    errors.add(:provider_account, I18n.t("server.errors.provider_accounts.workflow_mismatch"))
  end

  def user_matches_job
    return if user_id.blank? || job.blank?

    allowed_user_ids = [ job.user_id, job.owner_user_id ].compact
    errors.add(:user, "must match the Job owner") unless user_id.in?(allowed_user_ids)
  end

  def job_for_progress_broadcast
    job
  end

  # Look up the workflow-template class by trigger_kind and invoke
  # its lifecycle hook (after_success / after_fail / after_cancel).
  # Each `Workflows::*` class declares only the hooks it cares
  # about; the rest default to no-ops via Workflows::Base. Hooks
  # are best-effort — exceptions are caught and logged so a
  # downstream failure (queue blip, race) doesn't roll back the
  # workflow's already-committed state transition.
  def dispatch_hook(name)
    klass = begin
      Workflows.for(trigger_kind: trigger_kind)
    rescue ArgumentError
      # Unknown trigger_kind — no template, no hook. Old workflows
      # whose trigger_kind has since been retired land here; that's fine.
      return nil
    end
    # Hooks run inside the terminal transition's transaction. The savepoint
    # makes a failing hook all-or-nothing: without it, whatever the hook wrote
    # before raising committed with the transition (a half-run merge-train
    # failure handler could leave its train active beside partial
    # bookkeeping). The transition itself still commits.
    self.class.transaction(requires_new: true) { klass.public_send(name, self) }
  rescue ActiveRecord::TransactionRollbackError
    # A deadlock or serialization failure already rolled the whole
    # transaction back in the database; swallowing it would let the caller
    # keep writing outside any transaction.
    raise
  rescue StandardError => e
    Rails.logger.warn("[Workflow##{id}] #{name} hook raised: #{e.class}: #{e.message}")
  end

  # Write a JobLog entry on the latest run so cleanup activity is
  # visible in the transcript UI. Best-effort — failure here must
  # not block cleanup or state transitions.
  def log_workspace_event(message)
    run = Run.where(step_id: steps.select(:id)).order(created_at: :desc).first
    return unless run
    JobLog.append!(run: run, chunk: message, kind: "system")
  rescue StandardError
    # Logging is informational; never let it interfere with cleanup.
  end
end
