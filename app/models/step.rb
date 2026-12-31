class Step < ApplicationRecord
  # Before the dependent: :destroy cascades below run (prepend): lock its Workflow's
  # whole subtree top down, siblings included, so the cascade's child-first
  # deletes stay in the hierarchical row-lock order (NY40). An association's
  # destroy_all deletes every sibling in one transaction.
  before_destroy(prepend: true) { Lineage.lock_subtree!(workflow || self) }

  include AASM
  include CoalescesJobRollups
  include RecordsStateTransitions
  include Revisionable
  include BroadcastsJobProgress
  include Step::FailureCarrier

  # The step-kind vocabulary changes while a process runs: a plugin's kinds
  # are installed when it becomes active and removed when it stops. As
  # constants assigned when this file loaded, KINDS and AGENTIC_KINDS kept
  # whichever kinds were installed at that moment -- a plugin enabled later
  # had its agentic steps counted as non-agentic until a restart. They are
  # read from the registry instead, under the same names.
  def self.const_missing(name)
    case name
    when :KINDS then Step::Kind.values
    when :AGENTIC_KINDS then Step::Kind.agentic_values
    else super
    end
  end

  belongs_to :workflow
  has_many :workflow_outcome_overrides, dependent: :restrict_with_error
  belongs_to :next_step, class_name: "Step", optional: true
  has_one :previous_step, class_name: "Step", foreign_key: :next_step_id
  has_many :target_health_records, dependent: :nullify
  # Now that backfill (commit 8) has populated runs.step_id for
  # every existing Run, Step is the canonical owner of Runs. Job's
  # has_many :runs cascade was removed in the same change — the
  # cascade path is Job → Workflow → Step → Run.
  has_many :runs, -> { order(:created_at) }, dependent: :destroy
  has_many :workflow_visual_evidences, dependent: :destroy
  # Large detail values (grader output) live here, not in the `details` column,
  # so selecting whole Step rows never sorts them. FK is ON DELETE CASCADE.
  has_many :step_detail_values, dependent: :destroy, inverse_of: :step
  has_many :run_resource_summaries, dependent: :destroy
  has_many :created_source_snapshots,
    class_name: "WorkflowSourceSnapshot",
    foreign_key: :creator_step_id,
    dependent: :restrict_with_error

  # workflow-engine-v3 A5: the graph edges. `next_step_id` still orders the
  # chain; these say what a Step is *waiting for*, which is what turns "find
  # next" into a ready-set query and lets fan-in be an edge rather than a
  # sentinel plus a per-kind rule.
  #
  # Empty means "just my predecessor", so an existing Step with no edges
  # behaves exactly as it did.
  # MySQL 8 rejects defaults on JSON columns, so the empty list is seeded here
  # rather than by the schema (see CLAUDE.md).
  after_initialize :seed_depends_on_ids, if: :new_record?

  def depends_on_step_ids = Array(depends_on_ids).map(&:to_i)

  def depends_on_steps
    return [] if depends_on_step_ids.empty?

    # Sorted in Ruby: MySQL cannot filesort a row larger than its sort
    # buffer, and one oversized Step made every collector readiness check
    # on its Workflow raise, so the collector was never started.
    workflow.steps.unscope(:order).where(id: depends_on_step_ids).to_a.sort_by { |step| [ step.position.to_i, step.id ] }
  end

  # A Step is ready when everything it waits for has finished, whatever the
  # outcome -- a failed dependency is still a settled one, and what happens
  # next is the remediation table's business, not the graph's.
  def dependencies_settled?(settled_step: nil)
    settled_step_id = settled_step&.terminal? ? settled_step.id : nil

    if depends_on_step_ids.empty?
      predecessor = previous_step
      return true if predecessor.nil?

      return true if predecessor.terminal?
      return predecessor.id == settled_step_id
    end

    depends_on_steps.all? { |dependency| dependency.terminal? || dependency.id == settled_step_id }
  end

  def seed_depends_on_ids
    self.depends_on_ids = [] if depends_on_ids.nil?
  end

  # See Workflow#trigger_kind: resolved per validation so plugin-contributed
  # step kinds are honoured.
  # Checked against the live registry only when the kind is set or changed:
  # an existing row keeps the kind it was created with, so work of a disabled
  # plugin's kind can still be cancelled and finished
  # (formal/SyrusModel/PluginDisableRecovery.lean).
  validates :kind, presence: true
  validates :kind, inclusion: { in: ->(_) { Step::Kind.values } }, if: -> { new_record? || will_save_change_to_kind? }
  validates :placement_policy, presence: true, inclusion: { in: PlacementPolicy::VALUES }
  validates :position, presence: true, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validate :placement_policy_requires_distributed_gate

  ACTIVE_STATES = %w[ queued running ].freeze
  TERMINAL_STATES = %w[ succeeded failed cancelled skipped blocked ].freeze
  RETRY_UNTIL_BARRIER_SUPERSEDED_DETAIL_KEY = "retry_until_barrier_superseded".freeze

  # Keys `Workflow#active_descendant_cancellation_details` merges into
  # `details` when force-cancelling a step. Any path that revives or
  # force-succeeds a step that was previously cancelled must strip these
  # so a step no longer in the cancelled state doesn't keep narrating why
  # it was cancelled.
  CANCELLATION_DETAIL_KEYS = %w[
    cancelled_by
    cancelled_reason
    cancelled_workflow_id
    cancelled_workflow_state
    cancelled_source_step_id
    cancelled_source_step_kind
    cancellation_attribution
  ].freeze
  # The `cancelled_by` marker `Workflow#active_descendant_cancellation_details`
  # writes, whatever cleanup reason the cancellation carried.
  TERMINAL_WORKFLOW_CLEANUP = "terminal_workflow_cleanup".freeze

  # MySQL 8 rejects defaults on JSON columns, so seed `{}` on new
  # records via after_initialize instead of a column default. Existing
  # rows were backfilled by the AddDetailsToSteps migration.
  # (Native JSON column handles encode/decode — no explicit
  # serialize: needed.)
  after_initialize :default_details, if: :new_record?

  after_save :persist_assigned_external_details

  # `details` is the historical single bag, but the large values named in
  # StepDetailValue::EXTERNALIZED_KEYS (grader `output` and the other
  # values that can grow large) live in
  # step_detail_values so `SELECT steps.*` never drags them through a sort.
  #
  # Laziness: loading a Step never touches the side table. The side table is
  # read only when `details` itself is called (one query, then memoized on the
  # `step_detail_values` association). Callers that only need the structural
  # keys can call `inline_details`, which never queries it. External values
  # win over inline ones; the inline fallback keeps rows written before the
  # backfill readable (and a rolling deploy safe).
  def inline_details
    self[:details] || {}
  end

  def details
    inline = inline_details
    return inline unless persisted? || defined?(@assigned_external_details)

    external = if defined?(@assigned_external_details) && @assigned_external_details
      @assigned_external_details
    elsif persisted?
      step_detail_values.to_h { |entry| [ entry.key, entry.value ] }
    else
      {}
    end
    external.empty? ? inline : inline.merge(external)
  end

  def details=(values)
    normalized = values.to_h.deep_stringify_keys
    external = normalized.slice(*StepDetailValue::EXTERNALIZED_KEYS).compact
    @assigned_external_details = external
    super(normalized.except(*StepDetailValue::EXTERNALIZED_KEYS))
  end

  # For the raw `update_columns` sites: write a whole details bag (plus any
  # extra columns) without callbacks, routing externalized keys to the side
  # table.
  def update_details_columns!(values, **columns)
    normalized = values.to_h.deep_stringify_keys
    write_external_details!(normalized.slice(*StepDetailValue::EXTERNALIZED_KEYS).compact)
    @assigned_external_details = nil
    update_columns(details: normalized.except(*StepDetailValue::EXTERNALIZED_KEYS), **columns)
  end

  def reload(...)
    super.tap { @assigned_external_details = nil }
  end

  scope :active, -> { where(state: ACTIVE_STATES) }
  scope :terminal, -> { where(state: TERMINAL_STATES) }

  # When a Step transitions to :cancelled, `cancel_workflow_chain!`
  # normally cascades the cancellation to downstream queued steps
  # and (if the workflow is left with no active work) cancels the
  # workflow itself. That cascade is what we want for "this step
  # was the current chain — the workflow is dead" cases.
  #
  # Historical "skip one future step" callsites used cancelled with the
  # cascade suppressed. New benign no-op paths should use :skipped instead;
  # this suppression remains for real cancellation propagation that must not
  # fan out further.
  #
  # Audited callers: Workflow terminal cleanup and the immutable-review
  # barrier cancel Steps and therefore depend on suppression surviving until
  # commit. LifecyclePropagation uses it while cancelling an entire tail so
  # each descendant does not start a second cascade. StepDispatcher's
  # post-loop cancellation has the same requirement. Steps::Base, RunJob,
  # MergeTrainRebase, MergeTrainReconcile, and MergeabilityPreflight now only
  # skip descendants; their blocks are harmless but retained to make the
  # orchestration boundary explicit.
  def self.suppress_cancel_cascade
    prior = Thread.current[:syrus_step_suppress_cancel_cascade]
    Thread.current[:syrus_step_suppress_cancel_cascade] = true
    yield
  ensure
    Thread.current[:syrus_step_suppress_cancel_cascade] = prior
  end

  # `cancel_workflow_chain!` runs after the surrounding transaction commits,
  # which may be later than the suppress_cancel_cascade block that saved this
  # record. Capture the suppression on the record while the transition is
  # being persisted so the commit callback observes the intended behavior.
  before_update :capture_cancel_cascade_suppression

  aasm column: :state, whiny_transitions: false do
    # Every event rolls up to the Workflow, WorkUnit, intent and Job, so the
    # ancestry is locked first, top down (NY40). Locking queries keep the
    # caller's unsaved changes.
    before_all_events { Lineage.lock!(self) if persisted? }
    after_all_transitions :record_state_transition!
    state :queued, initial: true
    state :running, :awaiting_answer, :succeeded, :failed, :cancelled, :skipped, :blocked

    event :start do
      transitions from: :queued, to: :running, after: -> { self.started_at ||= Time.current }
    end

    event :succeed do
      transitions from: :running, to: :succeeded, after: -> { self.finished_at = Time.current }
    end

    event :fail, before: :ensure_failure_problem do
      transitions from: [ :queued, :running ], to: :failed, after: -> { self.finished_at = Time.current }
    end

    event :cancel do
      transitions from: [ :queued, :running, :awaiting_answer ], to: :cancelled, after: -> { self.finished_at = Time.current }
    end

    event :skip do
      transitions from: [ :queued, :running ], to: :skipped, after: -> { self.finished_at = Time.current }
    end

    event :block do
      transitions from: [ :queued, :running ], to: :blocked, after: -> { self.finished_at = Time.current }
    end

    event :await_answer do
      transitions from: :running, to: :awaiting_answer
    end

    event :resume_from_answer do
      transitions from: [ :awaiting_answer, :blocked ], to: :running
    end

    # Reopen a failed Step so a new Run can be created on it. Used
    # by the retry-step command. Resets the timing fields — the
    # next perform_step's start! callback will repopulate started_at.
    # The failed prior Run stays on the Step as historical record.
    event :reopen do
      transitions from: :failed, to: :queued, after: -> {
        self.started_at = nil
        self.finished_at = nil
      }
    end
  end

  def agentic?
    Step::Kind.agentic_values.include?(kind)
  end

  def distributed_workflow_dag_enabled?
    repository = workflow&.job&.repository
    return false unless repository

    Feature.distributed_workflow_dag_enabled?(repository)
  end

  def slug
    "STEP-#{id || 'new'}"
  end

  def terminal?
    TERMINAL_STATES.include?(state)
  end

  def retry_until_barrier_superseded?
    details.to_h[RETRY_UNTIL_BARRIER_SUPERSEDED_DETAIL_KEY] == true
  end

  # Cancelled by its Workflow's terminal cleanup. Every path that revives such
  # a Step reads this one marker, not the cleanup's reason: the reason varies
  # with the caller (a reconciler repair, the default cleanup,
  # `workspace_recovery_failed`), and a path keyed on one reason left the
  # others cancelled under a reopened Workflow until the reconciler's
  # stranded-cleanup repair noticed them.
  def terminal_workflow_cleanup_cancelled?
    details.to_h["cancelled_by"] == TERMINAL_WORKFLOW_CLEANUP
  end

  # A review-panel fanout or member. The panel's review_panel_collect Step owns
  # the loop decision for the panel, so neither the dispatcher nor the
  # reconciler continues a review loop from one of these.
  def review_panel_participant?
    details = self.details.to_h
    details["panel_fanout"].present? || details["panel_member"].present?
  end

  # A later iteration of the same loop exists, so this Step's outcome no longer
  # decides anything: the loop already acted on it and moved on. Retrying it
  # re-runs a stale iteration -- in production that revived a Workflow whose
  # loop had deliberately stopped, hourly, for eight hours.
  def superseded_by_later_loop_iteration?
    return false if loop_id.blank? || workflow_id.blank?

    Step.where(workflow_id: workflow_id, loop_id: loop_id).where("iteration > ?", iteration.to_i).exists?
  end

  def superseded_retry_until_failure?
    retry_until_barrier_superseded? ||
      details.to_h["superseded_by_manual_grade_loop_restart"] == true
  end

  # A `try` Step records this when StepDispatcher expands one of its declared
  # failure branches, so its own failure has already been handed to recovery
  # steps inserted after it -- it is not an unhandled failure, and the chain
  # it belongs to is still moving.
  #
  # The merge train is the case that matters. `merge_train_land` raises
  # BaseMoved when the base branch moved under a graded integration branch,
  # and the branch rebases the integration branch onto the new tip, skips the
  # agent when the rebase is clean, carries the green grade forward and lands
  # again. That worked in production -- and then the work-engine reconciler
  # saw a failed Step, no active Run (the final land step was waiting on host
  # admission) and a live workflow, called it an orphaned failure, and failed
  # the workflow out from under the recovery seconds after the rebase
  # succeeded. Eight trains died that way in one week, discarding around
  # fifteen hours of grading between them, every one of them recoverable.
  #
  # Two conditions, because the marker alone outlives the recovery. The chain
  # must have moved past this Step -- some later Step is no longer queued, so
  # the branch actually ran -- and it must still have somewhere to go. An
  # ordinary failed Step sits in front of a queued tail that never started,
  # which is exactly the orphaned failure the reconciler exists to clean up,
  # and that still reads as one here.
  #
  # When the recovery is finally exhausted it is the branch's own last Step
  # that fails, and the reconciler picks the furthest failed Step, so the
  # workflow still fails on a dead recovery -- through that Step rather than
  # through this one.
  #
  # Asked of the database rather than of whatever the caller happens to have
  # loaded: the reconciler holds Steps across state changes, and a stale
  # association would answer with the chain as it was rather than as it is.
  def superseded_try_branch_failure?
    return false unless details.to_h["try_branch_expanded"] == true

    later = workflow.steps.where("steps.position > ?", position.to_i)
    later.where.not(state: "queued").exists? &&
      later.where.not(state: TERMINAL_STATES).exists?
  end

  def state_projection(runs: nil)
    Steps::StateProjection.for(self, runs: runs)
  end

  def visible_state(runs: nil)
    state_projection(runs: runs).visible_state
  end

  def skip_with_reason!(reason)
    return false unless may_skip?

    self.details = details.to_h.merge("skipped" => true, "skip_reason" => reason)
    skip!
    save!
  end

  with_options unless: :break_glass_transition? do
    after_update_commit :advance_next_step!, if: :saved_change_to_state_to_succeeded?
    after_update_commit :apply_auto_approval_rule!, if: :saved_change_to_succeeded_grade?
    after_update_commit :fail_workflow!, if: :saved_change_to_state_to_failed?
    after_update_commit :cancel_workflow_chain!, if: :saved_change_to_state_to_cancelled?
    after_update_commit :block_workflow!, if: :saved_change_to_state_to_blocked?
  end

  def saved_change_to_state_to_succeeded?
    saved_change_to_state? && state == "succeeded"
  end

  def saved_change_to_state_to_failed?
    saved_change_to_state? && state == "failed"
  end

  def saved_change_to_state_to_cancelled?
    saved_change_to_state? && state == "cancelled"
  end

  def saved_change_to_state_to_blocked?
    saved_change_to_state? && state == "blocked"
  end

  def saved_change_to_succeeded_grade?
    saved_change_to_state_to_succeeded? &&
      Step::Kind.fetch(kind).triggers_auto_approval
  rescue ArgumentError
    false
  end

  def advance_next_step!
    Steps::LifecyclePropagation.succeeded!(self)
  end

  def apply_auto_approval_rule!
    Steps::LifecyclePropagation.succeeded_grade!(self)
  end

  def fail_workflow!
    Steps::LifecyclePropagation.failed!(self)
  end

  def cancel_workflow_chain!
    return if cancel_cascade_suppressed?

    Steps::LifecyclePropagation.cancelled!(self)
  ensure
    @cancel_cascade_suppressed = nil
  end

  def cancel_cascade_suppressed?
    @cancel_cascade_suppressed == true
  end

  def block_workflow!
    Steps::LifecyclePropagation.blocked!(self)
  end

  def capture_cancel_cascade_suppression
    return unless will_save_change_to_state? && state == "cancelled"

    @cancel_cascade_suppressed = true if Thread.current[:syrus_step_suppress_cancel_cascade]
  end
  private :capture_cancel_cascade_suppression

  # Queued with nothing driving it: no active Run and no scheduled retry of
  # an earlier one. A Step reopened after an infrastructure failure keeps
  # its failed Runs as history; they must not read as "a Run already
  # exists", or every later admission check skips the Step and the
  # Workflow sits queued forever.
  def awaiting_run?
    return false unless queued?
    return false if runs.active.exists?

    !AutoRetryAttempt.pending.where(run_id: runs.select(:id)).exists?
  end

  # The most recently created Run on this Step — i.e. the latest
  # attempt. Failed retries become previous Runs; the latest Run
  # is what reflects the step's current state.
  def latest_run
    runs.order(:created_at).last
  end

  # The session_id from the latest succeeded agentic Run upstream,
  # used by this Step's Run as `parent_session_id` so the next
  # agent call resumes the prior conversation. Walks backwards
  # through `previous_step` ancestors, skipping non-agentic steps
  # like grade/prepare/pr_open which legitimately have no session
  # — without the walk, Summarize after `loop(implement → grade)`
  # would see grade as its immediate predecessor, find no session
  # there, and spawn the agent with no `--resume` despite the
  # Summarize prompt promising "your previous conversation".
  # Bails out (returns nil) the moment it hits a non-succeeded
  # ancestor: the chain hasn't progressed past that step, so any
  # session further back is stale or unreachable.
  def upstream_session_id
    cursor = previous_step

    while cursor
      return nil unless cursor.state == "succeeded"

      session_id = cursor.latest_run&.provider_session&.session_id
      return session_id if session_id.present?

      cursor = cursor.previous_step
    end

    nil
  end

  private

  def job_for_progress_broadcast
    workflow&.job
  end

  def default_details
    self.details = {} if self[:details].nil?
  end

  def persist_assigned_external_details
    return unless defined?(@assigned_external_details) && @assigned_external_details
    # A brand-new Step with nothing to externalize has nothing to delete either.
    if @assigned_external_details.empty? && saved_change_to_id?
      @assigned_external_details = nil
      return
    end

    write_external_details!(@assigned_external_details)
    @assigned_external_details = nil
  end

  def write_external_details!(assigned)
    keys = StepDetailValue::EXTERNALIZED_KEYS
    step_detail_values.where(key: keys - assigned.keys).delete_all
    assigned.each do |key, value|
      if value.nil?
        step_detail_values.where(key: key).delete_all
        next
      end
      existing = step_detail_values.find_by(key: key)
      if existing
        existing.update_column(:value, value)
      else
        begin
          StepDetailValue.create!(step_id: id, key: key, value: value)
        rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
          step_detail_values.where(key: key).take!.update_column(:value, value)
        end
      end
    end
    step_detail_values.reset
  end

  def placement_policy_requires_distributed_gate
    return unless new_record? || will_save_change_to_placement_policy?
    return if placement_policy == PlacementPolicy::PINNED_WORKFLOW_WORKSPACE
    return if distributed_workflow_dag_enabled?

    errors.add(:placement_policy, "requires distributed workflow DAG execution to be enabled for this repository")
  end
end
