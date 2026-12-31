class Run < ApplicationRecord
  include AuthorizationCheckpointOrigin
  # How long an unplaceable Run waits before the capability is re-checked.
  # Matches StepDispatcher::START_BLOCKED_BACKOFF so the two paths that can
  # notice the same gap also recover on the same cadence.
  CAPABILITY_BLOCK_BACKOFF = 5.minutes

  # The execution_attempt this process claimed (RunJob#acquire_run_execution!).
  # Not persisted: it is what this executor believes it owns, compared with the
  # row by Steps::Base#ensure_run_still_active!. Nil when the Run was not
  # claimed by a RunJob in this process.
  attr_accessor :claimed_execution_attempt
  attr_accessor :agent_budget
  # Thread-local list of Runs created while a RunJob drives their Workflow
  # inline, and therefore not enqueued (see #enqueue_run_job).
  INLINE_HELD_RUN_IDS = :syrus_inline_held_run_ids

  include AASM
  include CoalescesJobRollups
  include RecordsStateTransitions
  include Revisionable
  include BroadcastsJobProgress
  include PluginDataCleanup
  include ValidatesAgentProvider

  belongs_to :job
  belongs_to :user
  belongs_to :provider_account, optional: true
  # Step is optional during the migration window: existing Runs
  # (and the existing direct-create paths in Job#after_create_commit
  # and the polling jobs) still link to Job. Once those code paths
  # have moved to instantiate Workflows + Steps, a follow-up migration
  # backfills runs.step_id on every existing Run and flips the
  # belongs_to to required.
  belongs_to :step, optional: true
  has_many :job_logs, -> { order(:sequence) }, dependent: :destroy
  has_many :target_health_records, dependent: :nullify
  has_many :mcp_tool_usages, dependent: :nullify
  has_many :run_health_snapshots, -> { order(:created_at) }, dependent: :destroy
  has_many :workflow_visual_evidences, dependent: :destroy
  has_many :auto_retry_attempts, dependent: :nullify
  has_many :spawned_processes, dependent: :nullify
  has_many :command_spans, -> { order(:sequence, :id) }, dependent: :destroy
  has_many :runtime_sessions, dependent: :nullify
  has_many :diff_review_comments, dependent: :nullify
  has_many :diff_review_versions, dependent: :nullify
  has_one :agent, as: :resumable, dependent: :destroy
  has_one :run_checkpoint, dependent: :destroy
  has_one :provider_session, as: :resumable, dependent: :destroy
  has_many :agent_questions, class_name: "AgentQuestion", dependent: :destroy
  has_one :provider_session_metadata,
          -> { metadata_only },
          as: :resumable,
          class_name: "ProviderSession"
  # The agent/step diff texts live in a side table so whole-row selects of
  # runs never drag MEDIUMTEXT through MySQL's sort buffer. Rows are created
  # lazily on first write; no diff means no row.
  has_one :run_diff, dependent: :destroy, autosave: true
  has_one :run_diagnostic, dependent: :destroy
  has_one :run_failure_classification, dependent: :destroy
  has_one :run_resource_summary, dependent: :destroy
  has_one :review_evidence, dependent: :restrict_with_exception
  has_many_attached :coverage_outputs

  # Convenience walk up to Workflow when step is set.
  def agent_diff
    run_diff&.agent_diff
  end

  def agent_diff=(value)
    write_diff_attribute(:agent_diff, value)
  end

  def step_agent_diff
    run_diff&.step_agent_diff
  end

  def step_agent_diff=(value)
    write_diff_attribute(:step_agent_diff, value)
  end

  def workflow
    step&.workflow
  end

  def workflow_id
    step&.workflow_id
  end

  def slug
    "RUN-#{id || 'new'}"
  end

  # See Workflow#trigger_kind: resolved per validation so a plugin-contributed
  # trigger kind is honoured while its plugin is enabled.
  # Checked against the live registry only when the kind is set or changed:
  # an existing row keeps the kind it was created with, so work of a disabled
  # plugin's kind can still be cancelled and finished
  # (formal/SyrusModel/PluginDisableRecovery.lean).
  validates :trigger_kind, presence: true
  validates :trigger_kind, inclusion: { in: ->(_) { Workflow::TriggerKind.values } }, if: -> { new_record? || will_save_change_to_trigger_kind? }
  validates_agent_provider
  validate :user_matches_execution_graph
  before_validation :default_user_from_job, on: :create
  before_validation :default_provider_account
  validate :provider_account_matches_execution
  before_validation :set_effective_at
  after_create :ensure_agent_record!

  # Backstop for genuine agent hangs (claude alive but making no
  # progress). Rare in practice — claude almost always streams a chunk
  # at least every few minutes. The reaper's PRIMARY signal is the
  # SolidQueue claim being gone (worker died → claim released by SQ
  # supervisor); this threshold only triggers when the claim is still
  # alive but the agent itself stopped emitting transcript output.
  # 30 min comfortably covers normal long-tool-call gaps (large file
  # reads, broad greps, multi-file edits).
  STALE_HEARTBEAT_THRESHOLD = 30.minutes
  WORKER_DIED_STEP_MAX_RETRIES = 3
  WORKER_DIED_STEP_RETRY_JITTER_SECONDS = 60
  NON_IDEMPOTENT_IN_PLACE_RETRY_STEP_KINDS = %w[
    grader_fanout
    preflight_grader_fanout
  ].freeze
  ACTIVE_STATES = %w[ queued running ].freeze
  TERMINAL_STATES = %w[ succeeded failed cancelled skipped blocked ].freeze

  scope :with_job_workflow, -> { joins(step: :workflow).where("workflows.job_id = runs.job_id") }
  scope :active, -> { where(state: ACTIVE_STATES) }
  scope :terminal, -> { where(state: TERMINAL_STATES) }

  def self.effective_timestamp_for(finished_at:, started_at:, created_at:)
    finished_at || started_at || created_at || Time.current
  end

  # Job ids with a queued/running Run, materialized on purpose.
  #
  # Passing `Run.active.select(:job_id)` straight into an IN / NOT IN against
  # `jobs` reads well but is a trap on MySQL. `runs.state` has five values and
  # InnoDB keeps no histogram, so the optimizer assumes they are evenly spread
  # and estimates the subquery matches about half the table. In reality
  # queued+running is a rounding error (11 rows out of 87k on production), but
  # on that estimate MySQL materializes the subquery with a full scan of `runs`
  # — 549MB of wide text — instead of using the covering
  # (state, job_id, updated_at) index that already exists.
  #
  # Measured on production: 4,660ms for the subquery form versus 1.26ms for the
  # same count against a literal id list. Two small queries beat one query the
  # planner mis-costs, and this stays correct regardless of table statistics.
  def self.active_job_ids
    active.distinct.pluck(:job_id)
  end
  scope :ordered, -> { order(:created_at) }
  # Currently-executing agent Runs across the cluster — the `:runs`-queue
  # workflows subject to the per-subscription agent-concurrency cap. App-DB counted, so
  # it holds across worker pods and is testable without SolidQueue tables.
  # Runs that hold an agent session right now.
  #
  # This used to filter on the WORKFLOW's trigger kind, which meant every run
  # in a runs-queue workflow counted -- including all nine of an initial
  # workflow's graders. One workflow could exhaust
  # AppSetting.max_concurrent_agent_runs by itself while no agent was waiting
  # on anything. The budget exists to protect provider sessions, rate limits
  # and spend, and a grader consumes none of those.
  scope :running_agent_runs, -> {
    where(state: "running").joins(:step).where(steps: { kind: Step::AGENTIC_KINDS })
  }
  scope :stale, -> {
    t = STALE_HEARTBEAT_THRESHOLD.ago
    where(state: "running")
      .where("last_heartbeat_at < :t OR (last_heartbeat_at IS NULL AND started_at < :t)", t: t)
  }

  aasm column: :state, whiny_transitions: false do
    # Every event rolls up to the Workflow, WorkUnit, intent and Job, so the
    # ancestry is locked first, top down (NY40). Locking queries keep the
    # caller's unsaved changes.
    before_all_events { Lineage.lock!(self) if persisted? }
    after_all_transitions :record_state_transition!
    state :queued, initial: true
    state :running, :awaiting_answer, :succeeded, :failed, :cancelled, :skipped, :blocked

    event :start do
      transitions from: :queued, to: :running, after: -> {
        self.started_at = Time.current
        self.provider_credential_generation ||= provider_account&.credential_generation
        # The revision that executed this Run, so a failure can later be told
        # apart from one the current code already fixed.
        self.app_revision ||= SyrusVersion.current
      }
    end

    event :succeed do
      transitions from: :running, to: :succeeded, after: -> { self.finished_at = Time.current }
    end

    event :fail do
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
      transitions from: [ :awaiting_answer, :blocked ], to: :queued
    end
  end

  after_create_commit :enqueue_run_job

  with_options unless: :break_glass_transition? do
    after_update_commit :propagate_cancelled_run!,
                         if: :saved_change_to_state_to_cancelled?
    after_update_commit :propagate_failed_run!,
                         if: :saved_change_to_state_to_failed?
    after_update_commit :propagate_succeeded_run!,
                         if: :saved_change_to_state_to_succeeded?
    after_update_commit :propagate_terminal_run!,
                         if: :saved_change_to_state_to_terminal?
    after_update_commit :propagate_run_state_change!, if: :saved_change_to_state?
  end

  def saved_change_to_state_to_cancelled?
    saved_change_to_state? && state == "cancelled"
  end

  def saved_change_to_state_to_failed?
    saved_change_to_state? && state == "failed"
  end

  def saved_change_to_state_to_succeeded?
    saved_change_to_state? && state == "succeeded"
  end

  def saved_change_to_state_to_terminal?
    saved_change_to_state? && terminal?
  end

  def propagate_cancelled_run!
    Runs::LifecyclePropagation.cancelled!(self)
  end

  def propagate_failed_run!
    Runs::LifecyclePropagation.failed!(self)
  end

  def propagate_succeeded_run!
    Runs::LifecyclePropagation.succeeded!(self)
  end

  def propagate_terminal_run!
    Runs::LifecyclePropagation.terminal!(self)
  end

  def wake_workflow_admission_after_completion!
    Runs::LifecyclePropagation.wake_workflow_admission!(self)
  end

  def propagate_run_state_change!
    Runs::LifecyclePropagation.state_changed!(self)
  end

  def ensure_agent_record!
    Agent.find_or_create_for!(self)
  end

  def initial?
    trigger_kind == "initial"
  end

  # Rebase Runs are maintenance attempts on an existing PR's branch —
  # they DON'T progress the Job's state. RunJob takes a different code
  # path for them: skip the closed-Job guard, skip commit_agent_changes
  # (the rebase rewrites history rather than modifying the working
  # tree), force-push-with-lease, and skip the PR-opening step.
  def rebase?
    trigger_kind == "rebase"
  end

  # Resume Runs continue an agent session whose worker died
  # mid-flight. RunJob restores the prior session's JSONL to disk
  # before invoking the provider's resume path, and uses Prompts::Resume
  # as the new prompt so the agent knows what just happened.
  def resume?
    trigger_kind == "resume"
  end

  def terminal?
    TERMINAL_STATES.include?(state)
  end

  def update_columns(attributes)
    attrs = attributes.stringify_keys
    attrs["effective_at"] = effective_timestamp_with(attrs) if effective_timestamp_attributes_changed?(attrs)

    super(attrs)
  end

  def cost_breakdown?
    cost_usd.present? ||
      input_tokens.present? ||
      output_tokens.present? ||
      cache_creation_input_tokens.present? ||
      cache_read_input_tokens.present?
  end

  private

  def set_effective_at
    if new_record? && created_at.blank?
      self.created_at = Time.current
      self.updated_at ||= created_at
    end

    self.effective_at = self.class.effective_timestamp_for(
      finished_at: finished_at,
      started_at: started_at,
      created_at: created_at
    )
  end

  def effective_timestamp_attributes_changed?(attributes)
    attributes.key?("finished_at") || attributes.key?("started_at") || attributes.key?("created_at")
  end

  def effective_timestamp_with(attributes)
    self.class.effective_timestamp_for(
      finished_at: attributes.fetch("finished_at", finished_at),
      started_at: attributes.fetch("started_at", started_at),
      created_at: attributes.fetch("created_at", created_at)
    )
  end

  public

  # True when this Run's workflow runs on the `:runs` queue — compute work
  # subject to the global agent-concurrency cap
  # (AppSetting.max_concurrent_agent_runs). This includes main-branch graders.
  # Landing/merge runs are not capped.
  def agent_queue?
    workflow_template_class.queue_name == :runs
  end

  # Whether this run occupies an agent session. The agent budgets gate on this
  # rather than on agent_queue?, which is a queue-routing question and answers
  # true for a grader that never talks to a provider.
  def agentic_step?
    step&.agentic? || false
  end

  # Sanctioned re-dispatch for a non-terminal Run that lost its
  # SolidQueue::Job (e.g. an inline-drive successor orphaned when the
  # worker died before picking it up — see ReapStaleRunsJob). Reuses
  # the same queue + priority logic as the create-commit enqueue.
  # Cancels this Run without its commit-time cascade to the Step (a cancelled
  # Run otherwise cancels its Step, and through it the Workflow), while still
  # recording the transition with the current StateTransition source and
  # reason -- the reconciler reads that marker to see past an administrative
  # cancellation to the failure that still explains the Step. Used where the
  # Step must stay as it is: a failed Workflow's queued tail.
  def cancel_without_step_cascade!
    return false unless state.in?(ACTIVE_STATES)

    from = state
    return false unless cancel_columns_if_active!
    metadata = StateTransition.transition_metadata_for(self)
    reason_key = StateTransition.reason_key_for(self)
    metadata["reason_key"] = reason_key if reason_key.present?
    StateTransition.create!(
      subject: self, from_state: from, to_state: "cancelled", event_name: "cancel",
      source: StateTransition.current_source, user_id: StateTransition.current_user&.id,
      run_id: StateTransition.current_run_id, metadata: metadata
    )
    RunResourceSummary.refresh_for(reload)
    true
  end

  # Writes the cancellation straight to the row, without callbacks, and only
  # while the row is still queued or running: a compare-and-set. Callers find
  # these Runs with plain reads after taking row locks, which under MySQL's
  # REPEATABLE READ can return a Run as running after it finished, so a blind
  # update_columns would overwrite a succeeded Run with cancelled. Returns
  # whether this call cancelled it; the in-memory copy is updated only then.
  def cancel_columns_if_active!(finished_at: Time.current, **columns)
    raise ActiveRecord::ActiveRecordError, "cannot update a new record" if new_record?

    attributes = { state: "cancelled", finished_at: finished_at, **columns }
    return false unless self.class.unscoped.where(id: id, state: ACTIVE_STATES).update_all(attributes) == 1

    attributes.each { |name, value| self[name] = value }
    clear_attribute_changes(attributes.keys)
    true
  end

  # A transactional caller can take responsibility for dispatching the
  # routed job once its audit record commits.
  def reenqueue!(ignore_workflow_affinity: false, &dispatch)
    enqueue_run_job(force: true, ignore_workflow_affinity: ignore_workflow_affinity, &dispatch)
  end

  def distributed_parallel_run?
    step&.placement_policy == Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT &&
      workflow&.job&.repository.present? &&
      Feature.distributed_workflow_dag_enabled?(workflow.job.repository)
  end

  # When this workflow already ran on a durable worker data root that still has
  # a live consumer, route back to that storage-specific resume queue so it can
  # see the existing on-disk workspace. Returns nil when no storage key was
  # recorded, or for legacy hostname-only rows when that worker pod is gone.
  # Public so callers like DiagnoseRunJob dispatch can use the same routing logic.
  def resume_worker_queue
    return nil if distributed_parallel_run?

    storage_key = workflow&.worker_storage_key.presence
    if storage_key.present?
      queue = Workflow.resume_queue_name(storage_key)
      return queue if InstanceVersion.worker_queue_live?(queue)
      return nil
    end

    host = workflow&.worker_hostname
    return nil if host.blank?

    queue = Workflow.resume_queue_name(host)
    InstanceVersion.worker_queue_live?(queue) ? queue : nil
  end

  def solid_queue_priority
    workflow ? workflow.solid_queue_priority : job.solid_queue_priority
  end

  # RunJob.hand_back_incapable! records the hold enqueue_run_job records, when
  # the last capable worker left after this Run was enqueued.
  def hold_for_missing_capable_worker!(decision) = block_for_missing_capable_worker!(decision)

  private

  def default_user_from_job
    # Share the Job's own user object when it is also the execution owner so
    # in-memory updates to that record stay visible; only load owner_user when
    # execution ownership has been taken over by a different user.
    self.user ||= job && (job.owner_user_id.nil? || job.owner_user_id == job.user_id ? job.user : job.owner_user)
  end

  def default_provider_account
    self.provider_account = nil if provider_account && provider_account.provider_key != agent_provider && will_save_change_to_agent_provider?
    workflow_account = workflow&.provider_account
    workflow_account = nil unless workflow_account&.provider_key == agent_provider
    self.provider_account ||= workflow_account || user&.default_provider_account(agent_provider)
  end

  def provider_account_matches_execution
    return unless provider_account
    return if provider_account.user_id == user_id && provider_account.provider_key == agent_provider

    errors.add(:provider_account, I18n.t("server.errors.provider_accounts.run_mismatch"))
  end

  def user_matches_execution_graph
    if user_id.present? && job.present?
      allowed_user_ids = [ job.user_id, job.owner_user_id ].compact
      errors.add(:user, "must match the Job owner") unless user_id.in?(allowed_user_ids)
    end

    return if step.blank?

    workflow = step.workflow
    if job_id.present? && workflow&.job_id.present? && job_id != workflow.job_id
      errors.add(:step, "must belong to the same Job as the Run")
    end

    if user_id.present? && workflow&.user_id.present? && user_id != workflow.user_id
      errors.add(:user, "must match the Workflow owner")
    end
  end

  def job_for_progress_broadcast
    job
  end

  def enqueue_run_job(force: false, ignore_workflow_affinity: false)
    return if terminal?
    # When a RunJob is currently driving this workflow inline, the
    # next Step's Run was just created by StepDispatcher and should
    # not bounce through SolidQueue. Immutable-source distributed Runs are the
    # exception: they are intentionally queue-owned so the worker pool can claim
    # a grader batch in parallel instead of letting the current worker consume
    # the first queued sibling inline.
    unless force
      current_workflow_id = Thread.current[:syrus_current_run]&.workflow_id
      if current_workflow_id && current_workflow_id == workflow_id && !distributed_parallel_run?
        # Recorded so the driving RunJob can hand back every Run it does not
        # pick up itself (RunJob#release_inline_held_runs!).
        (Thread.current[INLINE_HELD_RUN_IDS] ||= []) << id
        return
      end
    end
    Thread.current[INLINE_HELD_RUN_IDS]&.delete(id)

    decision = RunQueueResolver.resolve(run: self, ignore_workflow_affinity: ignore_workflow_affinity)
    return block_for_missing_capable_worker!(decision) if decision.blocked?

    record_run_queue_decision!(decision)
    options = { queue: decision.queue_name, priority: solid_queue_priority }
    return yield RunJob.new(id), options if block_given?

    RunJob.set(**options).perform_later(id)
  end

  def workflow_template_class
    Workflows.for(trigger_kind: workflow&.trigger_kind || trigger_kind)
  end

  # A capability gap is a wait, not a failure.
  #
  # Despite its name this used to fail the Run and its Step and record a
  # workflow run failure. That is how `no_capable_worker` -- a condition in
  # which the member's code never executed -- arrived at
  # MergeTrainFailureHandler looking like a member-attributed grader failure
  # and tore down whole assemblies: 14 in one day, each costing 45-167 minutes
  # of the landing lock.
  #
  # StepDispatcher.capability_worker_deferred? has always blocked and
  # rescheduled rather than failed, but it only guards a workflow's FIRST step.
  # A grader forty positions into a merge train took this path instead, so the
  # two disagreed about the same condition depending only on where in the chain
  # it was noticed. This brings a mid-chain step in line.
  #
  # Blocking is recoverable in a way failing is not: the moment a worker
  # advertising the capability joins, the recheck starts the step. A gap that
  # nothing will ever satisfy still surfaces -- as a `no_capable_worker`
  # blocked reason on the WorkUnit and in the stuck-items list -- instead of
  # silently stalling.
  def block_for_missing_capable_worker!(decision)
    message = "no live worker can satisfy Run queue requirements for #{decision.queue_name}: #{decision.requirements.inspect}"
    if (summary = decision.environment_check_summary)
      message += "; worker environment checks failed: #{summary}"
    end
    Rails.logger.warn("[Run##{id}] #{message}")
    details = decision.details.merge(
      "reason" => decision.blocked_reason,
      "blocked_at" => Time.current.iso8601
    )
    workflow&.set_artifact!("run_queue_blocked", details)
    JobLog.append!(run: self, kind: "system", chunk: message)

    return unless workflow
    return fail_and_hold_unplaceable_landing!(decision, details) if workflow.landing_workflow?

    # Deliberately the dispatcher's own recorder rather than a second
    # implementation: it writes the start_blocked_* artifacts the admin surfaces
    # read AND projects the WorkUnit block, so a gap noticed mid-chain is
    # indistinguishable in state from one noticed at a workflow's first step.
    # Two recorders drifting apart is how the fail-vs-block split arose.
    StepDispatcher.record_start_blocked!(
      workflow,
      RunQueueResolver::BLOCKED_OUTCOME,
      backoff: CAPABILITY_BLOCK_BACKOFF,
      details: details.merge("step_id" => step&.id, "step_kind" => step&.kind)
    )
    WorkflowPhaseAdmissionJob.enqueue_once(
      workflow.id,
      step&.id,
      wait: CAPABILITY_BLOCK_BACKOFF,
      priority: solid_queue_priority
    )
  end

  # A landing is the one Workflow that must not wait in place (the operator's
  # landing-slot decision, formal/SyrusModel/LandingSlot.lean: cannotPlace).
  # Blocking its WorkUnit for no_capable_worker surrenders the repository
  # landing slot while the landing stays in flight, so a later landing took
  # the slot and the parked one -- fully graded -- then waited behind it and
  # would land on a moved base. It fails and is held instead, exactly as
  # StepDispatcher.capability_worker_deferred? does when the gap is noticed at
  # a landing's first step: the members keep their approval (the
  # no_capable_worker landing failure code) and are re-launched once a capable
  # worker is live.
  def fail_and_hold_unplaceable_landing!(decision, details)
    LandingCapabilityHold.record!(workflow, decision, step: step)
    StepDispatcher.fail_in_flight_landing_workflow!(
      workflow,
      "#{LandingFailureCode::NO_CAPABLE_WORKER}: no live worker can run #{step&.kind} " \
        "(requires #{decision.requirements.to_h.to_json})",
      details: details.merge("step_id" => step&.id, "step_kind" => step&.kind),
      failure_code: LandingFailureCode::NO_CAPABLE_WORKER
    )
  end

  def record_run_queue_decision!(decision)
    entry = decision.history_details.merge(
      "blocked" => false,
      "decided_at" => Time.current.iso8601
    )
    Workflow.transaction do
      locked = Workflow.lock.find_by(id: workflow_id)
      return unless locked

      locked.artifacts = locked.artifacts.to_h.merge(
        "run_queue_decisions" => (Array(locked.artifact("run_queue_decisions")) + [ entry ]).last(50)
      )
      locked.save!
      workflow.artifacts = locked.artifacts
    end
  end

  # Writing nil to a Run with no run_diffs row is a no-op, so a Run without a
  # diff never grows an empty side row.
  def write_diff_attribute(name, value)
    return if value.nil? && run_diff.nil?

    (run_diff || build_run_diff).public_send(:"#{name}=", value)
  end
end
