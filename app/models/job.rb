class Job < ApplicationRecord
  has_many :live_activities, dependent: :destroy
  after_update_commit :enqueue_live_activity_update, if: :live_activity_state_changed?

  private def enqueue_live_activity_update
    LiveActivityUpdateJob.perform_later(id) if live_activities.active.exists?
  end

  private def live_activity_state_changed?
    saved_change_to_state?
  end
  include HasAgentQuestionPolicy
  # Before the dependent: :destroy cascades below run (prepend): lock the
  # subtree top down, so the cascade's child-first deletes stay in the
  # hierarchical row-lock order (NY40).
  before_destroy(prepend: true) { Lineage.lock_subtree!(self) }

  include HasProposer
  include AuthorizationCheckpointOrigin
  has_many :planned_execution_overrides, dependent: :destroy
  has_many :workflow_outcome_overrides, dependent: :restrict_with_error
  include AASM
  include CoalescesJobRollups
  include RecordsStateTransitions
  include Revisionable
  include TracksCommittedColumns
  include ValidatesAgentProvider
  include JobCodingMode
  include JobNeedsAttention
  include JobWorkflowAccessors
  include JobCost
  include JobStackBase
  include JobDependencies
  include JobExecutionAccessors
  include JobLifecycle
  include NormalizesPlannedExecutionRequirements

  attr_accessor :visual_diff_transition_source_workflow_id

  def waiting_for_permission?
    super ||
      ChatPendingAction.waiting_for_permission.where(origin: workflows).exists? ||
      ChatPendingAction.waiting_for_permission.where(origin: runs).exists?
  end

  MAIN_GRADER_CLOSURE_REASON = "main_grader".freeze
  DEPLOY_CLOSURE_REASON = "deploy".freeze
  SYSTEM_KIND_MAIN_BRANCH_REPAIR = "main_branch_repair".freeze
  SYSTEM_KINDS = [ SYSTEM_KIND_MAIN_BRANCH_REPAIR ].freeze
  MAIN_BRANCH_REPAIR_TITLE = "Fix broken main branch".freeze
  MAX_CONSECUTIVE_FAILED_WORKFLOWS = 10
  MAX_TOTAL_WORKFLOWS = 50
  CREDENTIAL_MODES = %w[ app pat ].freeze
  PREPARE_SKIP_LABEL = "syrus-skip-prepare".freeze
  STATES = %w[
    backlog
    needs_triage
    triaging
    blocked_by_epic
    queued
    running
    implemented
    coding
    failed
    no_change_needed
    approved
    landing
    closed
  ].freeze
  DEFINITION_EDITABLE_STATES = %w[backlog needs_triage triaging blocked_by_epic queued].freeze
  TERMINAL_STATES = %w[ closed no_change_needed ].freeze
  REQUESTED_CHANGES_ATTENTION_REASON = "upstream_pr_changes_requested".freeze
  UNAPPLIED_FEEDBACK_ATTENTION_REASON = "unapplied_chat_feedback".freeze
  LANDING_HOLD_ATTENTION_REASONS = [
    REQUESTED_CHANGES_ATTENTION_REASON,
    UNAPPLIED_FEEDBACK_ATTENTION_REASON
  ].freeze
  INVESTIGATION_ESCALATED_ATTENTION_REASON = "investigation_escalated".freeze
  INVESTIGATION_EPIC_ERROR = "Investigation Jobs cannot belong to Epics".freeze
  MAIN_GRADER_EPIC_ERROR = "Main grader Jobs cannot belong to Epics".freeze
  WITHDRAWN_APPROVAL_DEPENDENCY_BLOCK_REASON = "dependency_approval_withdrawn".freeze

  PRIORITIES = %w[ urgent high medium low ].freeze
  STACK_BASES = %w[ auto main ].freeze
  VALIDITIES = %w[ valid duplicate already_implemented ].freeze
  TRIAGING_REASONS = %w[ classifier_pending pending_epic_ref classifier_uncertain placement_confirmation proposed_job ].freeze
  APPROVAL_VIAS = %w[ operator bulk github_review auto_rule ].freeze
  PLACEMENT_RECOMMENDATION_STATUSES = %w[ pending accepted rejected ].freeze
  # Maps priority label → SolidQueue priority integer. SolidQueue dispatches
  # lower numbers first, so urgent (-10) runs before high (0), medium (10),
  # and low (20). The gap of 10 between levels leaves room for future additions
  # without renumbering existing entries.
  PRIORITY_TO_SQ = { "urgent" => -10, "high" => 0, "medium" => 10, "low" => 20 }.freeze
  # Raw SQL predicate for "effectively owned by :id" — owner_user_id when
  # set, else the creating user. Mirrors the `owner_user_id.presence ||
  # user_id` convention so a job with a NULL owner still counts as its
  # creator's for owner-scoped views. Shared with
  # Filters::Chips::Jobs::EligibleApprover so the ownership-fallback rule
  # lives in exactly one place.
  EFFECTIVE_OWNER_SQL = "jobs.owner_user_id = :id OR (jobs.owner_user_id IS NULL AND jobs.user_id = :id)"
  attr_accessor :prepare_skip_reason_override, :pending_dependency_warnings, :notify_job_implemented_on_transition, :releasing_from_backlog

  belongs_to :user
  belongs_to :owner_user, class_name: "User", optional: true
  belongs_to :repository
  belongs_to :input_source, optional: true
  belongs_to :epic, optional: true
  belongs_to :chat_goal, optional: true
  belongs_to :parent_job, class_name: "Job", optional: true
  belongs_to :dependencies_overridden_by_user, class_name: "User", optional: true
  belongs_to :approved_by_user, class_name: "User", optional: true
  belongs_to :claimed_by_user, class_name: "User", optional: true
  belongs_to :manual_paused_by_user, class_name: "User", optional: true
  belongs_to :landing_blocker_override_requested_by_user, class_name: "User", optional: true
  belongs_to :emergency_landed_by_user, class_name: "User", optional: true
  belongs_to :rollback_of, class_name: "Job", optional: true, inverse_of: :rollback_jobs
  belongs_to :canonical_job, class_name: "Job", optional: true, inverse_of: :superseded_jobs
  belongs_to :rollback_epic, class_name: "Epic", optional: true, inverse_of: :rollback_jobs
  belongs_to :target_repository, class_name: "Repository", optional: true
  belongs_to :pr_repository, class_name: "Repository", optional: true
  belongs_to :linked_chat, class_name: "ChatSession", optional: true
  has_many :job_chat_feedbacks, dependent: :destroy
  has_many :job_approvals, dependent: :destroy
  has_many :pr_links, class_name: "JobPrLink", dependent: :destroy
  has_many :pr_review_comments, dependent: :destroy
  has_many :diff_review_comments, dependent: :destroy
  has_many :diff_review_versions, dependent: :destroy
  has_many :approving_users, through: :job_approvals, source: :user
  has_many :chat_proposals, dependent: :nullify
  has_many :chat_attachments, as: :attachable, dependent: :destroy
  # Before the :workflows and :work_unit_members cascades below delete what it
  # looks for.
  before_destroy :remember_workflowless_work_unit_ids
  has_many :workflows, -> { order(:created_at, :id) }, dependent: :destroy
  # After :workflows, whose WorkUnits take their own members with them: what
  # is left is this Job's membership in other Jobs' units. delete_all, not
  # destroy, so the cascade does not touch (and row-lock) another lineage's
  # unit out of order (NY40).
  has_many :work_unit_members, dependent: :delete_all
  after_destroy :remove_workflowless_work_engine_records
  has_many :recovery_interventions, -> { order(:performed_at, :id) }, dependent: :destroy
  has_many :workflow_warnings, dependent: :destroy
  # Runs hang off Steps now (Job → Workflow → Step → Run) — Job's
  # direct has_many :runs is a convenience accessor, NOT a cascade
  # parent. Cascade flows through workflows. Runs all carry job_id
  # for the existing Run.belongs_to :job association used widely
  # in views and queries.
  has_many :runs, -> { order(:created_at) }
  has_many :runtime_sessions, dependent: :nullify
  has_many :run_resource_summaries, dependent: :destroy
  has_many :auto_retry_attempts, dependent: :destroy
  has_many :classification_attempts, class_name: "JobClassificationAttempt", dependent: :destroy
  has_many :spawned_processes, dependent: :nullify
  has_many :job_logs, through: :runs
  has_many :mcp_tool_usages, dependent: :nullify
  has_many :job_pins, dependent: :destroy
  has_many :pinning_users, through: :job_pins, source: :user
  has_many :notifications, dependent: :nullify
  has_many :documents, -> { order(:created_at, :id) }, as: :attachable, dependent: :destroy
  has_many :job_attachments, -> { order(:created_at, :id) }, as: :attachable, class_name: "Document", dependent: :destroy
  has_many :job_tags, dependent: :destroy
  has_many :tags, -> { order(Arel.sql("LOWER(tags.name) ASC")) }, through: :job_tags
  has_many :deployment_stage_statuses,
           class_name: "JobDeploymentStageStatus",
           dependent: :destroy,
           inverse_of: :job
  has_many :dependencies,
           class_name: "JobDependency",
           dependent: :destroy,
           inverse_of: :job
  has_many :depends_on_jobs, through: :dependencies, source: :depends_on_job
  has_many :dependent_links,
           class_name: "JobDependency",
           foreign_key: :depends_on_job_id,
           dependent: :destroy,
           inverse_of: :depends_on_job
  has_many :dependents, through: :dependent_links, source: :job
  has_many :stack_children, class_name: "Job", foreign_key: :parent_job_id, dependent: :nullify, inverse_of: :parent_job
  has_many :preview_environments, dependent: :destroy
  has_many :rollback_jobs, class_name: "Job", foreign_key: :rollback_of_id,
           dependent: :restrict_with_error, inverse_of: :rollback_of
  has_many :superseded_jobs, class_name: "Job", foreign_key: :canonical_job_id,
           dependent: :nullify, inverse_of: :canonical_job

  def unlanded_by
    rollback_jobs.closed.find_by(closure_reason: SUCCESSFUL_CLOSURE_REASONS) || epic&.unlanded_by
  end

  def rollback? = rollback_of_id.present? || rollback_epic_id.present?

  def rollback_subject
    rollback_of || rollback_epic
  end

  def unland_lock_record
    epic || self
  end
  has_many :permission_leases, dependent: :nullify

  # Checked against the live registry only when the kind is set or changed:
  # an existing row keeps the kind it was created with, so work of a disabled
  # plugin's kind can still be cancelled and finished
  # (formal/SyrusModel/PluginDisableRecovery.lean).
  validates :kind, presence: true
  validates :kind, inclusion: { in: ->(_) { Job::Kind.values } }, if: -> { new_record? || will_save_change_to_kind? }
  validates :state, presence: true, inclusion: { in: STATES }
  validates :credential_mode, presence: true, inclusion: { in: CREDENTIAL_MODES }
  validates :priority, presence: true, inclusion: { in: PRIORITIES }
  validates :job_provider_setting, presence: true, inclusion: { in: ->(_) { Job.provider_settings } }
  validates :stack_base, presence: true, inclusion: { in: STACK_BASES }
  validates_agent_provider
  validates :validity, presence: true, inclusion: { in: VALIDITIES }
  validates :triaging_reason, presence: true, inclusion: { in: TRIAGING_REASONS }
  validates :approved_via, inclusion: { in: APPROVAL_VIAS }, allow_nil: true
  validates :system_kind, inclusion: { in: SYSTEM_KINDS }, allow_nil: true
  validates :planned_execution_source, inclusion: { in: PlannedExecutionRequirement::SOURCES }, allow_nil: true
  validates :placement_recommendation_status, inclusion: { in: PLACEMENT_RECOMMENDATION_STATUSES }, allow_nil: true
  validates :skill_name, format: { with: Skills::NAME_PATTERN }, allow_nil: true
  validate  :branch_name_is_valid, if: -> { branch_name.present? }
  validate  :skill_name_requires_direct_or_cron_kind, if: -> { skill_name.present? }
  validate  :investigation_requires_investigable_kind, if: :investigation?
  validate  :investigation_excludes_skill_name, if: -> { investigation? && skill_name.present? }
  validate  :investigation_excludes_epic, if: -> { investigation? && (epic_id.present? || epic.present?) }
  validate  :main_grader_excludes_epic, if: -> { main_grader? && (epic_id.present? || epic.present?) }
  validate  :definition_is_editable
  validates :issue_number,
            presence: true,
            numericality: { only_integer: true, greater_than: 0 },
            if: -> { issue? && (input_source.nil? || input_source.type == "InputSources::Github") }
  validate  :issue_number_blank_for_issueless_kind
  validate  :external_pr_starts_implemented, if: :external_pr?, on: :create
  validates :external_pr_number, presence: true, if: :external_pr?
  validates :external_pr_number, uniqueness: { scope: :repository_id }, if: :external_pr?
  validate  :epic_belongs_to_same_user_and_repository
  validate  :epic_change_closes_no_landing_unit_cycle, if: -> { persisted? && will_save_change_to_epic_id? }
  validate  :epic_children_share_one_effective_owner, if: -> { epic_id.present? && (new_record? || will_save_change_to_epic_id?) }
  before_validation :default_owner_user, on: :create
  before_validation :default_origin, on: :create
  before_validation :default_agent_provider, on: :create
  before_validation :default_credential_mode, on: :create
  before_validation :default_lifecycle_metadata, on: :create
  before_validation :set_target_repository_from_epic, on: :create
  before_validation :defer_stale_closed_epic_assignment
  before_validation :sync_epic_title
  before_save :clear_landing_failure_code_without_reason
  before_create :generate_slug

  enum :validity, VALIDITIES.index_with(&:itself), prefix: true, validate: true
  enum :triaging_reason, TRIAGING_REASONS.index_with(&:itself), prefix: true, validate: true
  enum :stack_base, STACK_BASES.index_with(&:itself), prefix: true, validate: true
  enum :approved_via, APPROVAL_VIAS.index_with(&:itself), prefix: true, validate: { allow_nil: true }

  scope :open_threads, -> { where.not(state: TERMINAL_STATES) }
  scope :closed_threads, -> { where(state: "closed") }
  scope :not_manually_paused, -> { where(manual_paused: false) }
  # Effective ownership: owner_user_id when set, else the creating user.
  # Defensive against any residual NULL owners; new jobs default
  # owner_user_id at creation (see default_owner_user).
  scope :effectively_owned_by, ->(user) {
    where(EFFECTIVE_OWNER_SQL, id: user.id)
  }
  # Jobs visible to a user: any job on a repository they're a member of
  # (directly or via a Team grant), plus jobs on upstream repositories of
  # any such repository. Mirrors Epic.accessible_to.
  scope :repository_accessible_to, ->(user) {
    member_repo_ids = Repository.accessible_repository_ids_for(user)
    upstream_ids = Repository.where(id: member_repo_ids).where.not(upstream_repository_id: nil).select(:upstream_repository_id)
    where(repository_id: member_repo_ids).or(where(repository_id: upstream_ids))
  }

  # Canonical user-facing read scope. The optional relation lets callers keep
  # an already-narrowed repository or invocation scope while still applying
  # every enabled plugin's per-origin restriction.
  def self.visible_to(user, scope: nil)
    JobVisibility.apply(scope || repository_accessible_to(user), user: user)
  end

  # Backward-compatible name for the canonical user-facing scope. Keeping the
  # restriction here makes older and plugin-owned callers fail closed instead
  # of silently falling back to repository membership alone.
  scope :accessible_to, ->(user) { visible_to(user) }
  scope :landing_queue, -> { where(state: %w[ approved landing ]) }
  scope :without_requested_changes_attention, -> {
    where(needs_attention_reason: nil).or(where.not(needs_attention_reason: LANDING_HOLD_ATTENTION_REASONS))
  }
  scope :without_landing_holds, -> { not_manually_paused.without_requested_changes_attention }
  scope :issue_kind, -> { where(kind: "issue") }
  scope :cron_kind,  -> { where(kind: "cron") }
  scope :direct_kind, -> { where(kind: "direct") }
  scope :external_pr_kind, -> { where(kind: "external_pr") }
  scope :with_pr, -> { where("pr_number IS NOT NULL OR external_pr_number IS NOT NULL") }
  scope :without_pr, -> { where(pr_number: nil, external_pr_number: nil) }

  def landing_attention? = needs_attention_reason.in?(LANDING_HOLD_ATTENTION_REASONS)

  def landing_held? = manual_paused? || landing_attention?

  def definition_editable? = definition_immutability_reason.nil?

  def definition_immutability_reason
    return "that state is outside the pre-execution editing window" unless state.in?(DEFINITION_EDITABLE_STATES)

    if (workflow = workflows.where.not(started_at: nil).or(workflows.where(state: %w[running succeeded])).order(:id).first)
      return "#{workflow.slug} has execution evidence (state #{workflow.state}, started at #{workflow.started_at || 'unknown'})"
    end

    work_units = WorkUnit.left_joins(:workflow, :work_unit_members)
      .where(
        "workflows.job_id = :job_id OR work_unit_members.job_id = :job_id " \
          "OR (work_units.scope_type = 'job' AND work_units.scope_id = :job_id)",
        job_id: id
      )
      .where("work_units.started_at IS NOT NULL OR work_units.state IN (?)", %w[running succeeded])
      .distinct
    if (work_unit = work_units.order(:id).first)
      return "#{work_unit.slug} has execution evidence (state #{work_unit.state}, started at #{work_unit.started_at || 'unknown'})"
    end

    if (run = runs.where.not(started_at: nil).or(runs.where(state: %w[running succeeded])).order(:id).first)
      "#{run.slug} has execution evidence (state #{run.state}, started at #{run.started_at || 'unknown'})"
    end
  end

  def definition_immutability_message
    "#{slug}'s title and description are immutable once execution starts; lifecycle state is #{state}; " \
      "#{definition_immutability_reason}. " \
      "Submit feedback or create a new Job instead."
  end

  def eligible_for_landing_dispatch?
    approved? && may_start_landing? && !landing_held?
  end

  # Unified free-text search, mirroring PluginRecord.search's FULLTEXT-in-
  # production / LIKE-in-dev-test pattern: MySQL gets a real FULLTEXT
  # MATCH ... AGAINST query over the text columns, sqlite (dev/test) falls
  # back to a LIKE scan since it has no FULLTEXT index type. `issue_number`
  # and `pr_number` aren't text and can't join a FULLTEXT index, so they're
  # matched separately via a LIKE on their string representation and OR'd
  # in alongside the text match.
  #
  # Deliberately excludes `pr_title`: Job has no `pr_title` column or method
  # (only Run#agent_pr_title exists, one hop away via the latest Run) --
  # confirmed against db/schema.rb. Filters::Chips::Jobs::PrTitle already
  # declares `column :pr_title` against that nonexistent column, so it's a
  # pre-existing broken/dead chip predating this change, not a real field to
  # mirror here. Wiring actual PR-title search would mean joining to the
  # job's latest Run on every search query for a field this repo doesn't
  # otherwise track on Job -- out of scope for this unified-search addition.
  SEARCH_TEXT_COLUMNS = %w[issue_title issue_body branch_name].freeze
  SEARCH_NUMBER_COLUMNS = %w[issue_number pr_number].freeze

  def self.search(query)
    query = query.to_s.strip
    return all if query.blank?

    like = "%#{sanitize_sql_like(query)}%"
    number_conditions = SEARCH_NUMBER_COLUMNS.map { |column| "CAST(#{column} AS CHAR) LIKE ? ESCAPE #{like_escape_sql}" }

    if connection.adapter_name.downcase.include?("mysql")
      where(
        "MATCH(#{SEARCH_TEXT_COLUMNS.join(', ')}) AGAINST (?) OR #{number_conditions.join(' OR ')}",
        query, *([ like ] * SEARCH_NUMBER_COLUMNS.size)
      )
    else
      text_conditions = SEARCH_TEXT_COLUMNS.map { |column| "#{column} LIKE ? ESCAPE #{like_escape_sql}" }
      conditions = text_conditions + number_conditions
      where(conditions.join(" OR "), *([ like ] * conditions.size))
    end
  end

  # Check-run names for the currently failing checks on `pr_checks_sha`, plus
  # the PR base SHA observed with those checks. The landing gate uses that pair
  # to tell a Job's own breakage from one inherited from its base (see
  # PrCheckAttribution). Collectors hand us GitHub's richer check hashes; only
  # the names are worth persisting.
  def self.failing_check_names_from(detail)
    checks = Array(detail.is_a?(Hash) ? (detail[:failed_checks] || detail["failed_checks"]) : detail)
    checks.filter_map { |check|
      next check if check.is_a?(String)
      check[:name] || check["name"] if check.is_a?(Hash)
    }.map(&:to_s).reject(&:blank?).uniq.sort
  end

  def self.find_by_tracked_pr(repository:, pr_number:)
    where(repository: repository)
      .where("pr_number = :pr_number OR external_pr_number = :pr_number", pr_number: pr_number)
      .first
  end

  def self.tracked_pr_numbers_for(repository:)
    where(repository: repository)
      .where("pr_number IS NOT NULL OR external_pr_number IS NOT NULL")
      .pluck(:pr_number, :external_pr_number)
      .flatten
      .compact
      .to_set
  end

  def self.provider_settings
    Job::ProviderSetting::Base.values
  end
  scope :with_needs_attention, -> { where(needs_attention: true) }
  scope :in_grace_period, -> { where.not(grace_period_expires_at: nil).where("grace_period_expires_at > ?", Time.current) }
  scope :with_latest_workflow_snapshot, -> {
    latest_workflow_id = Job.latest_workflow_snapshot_sql("id")
    latest_workflow_state = Job.latest_workflow_snapshot_sql("state")
    latest_workflow_trigger_kind = Job.latest_workflow_snapshot_sql("trigger_kind")
    latest_workflow_created_at = Job.latest_workflow_snapshot_sql("created_at")
    latest_run_id = Job.latest_run_snapshot_sql("id")

    select(
      "jobs.*",
      "#{latest_workflow_id} AS latest_workflow_id",
      "COALESCE(#{latest_workflow_state}, 'queued') AS latest_workflow_state",
      "#{latest_workflow_trigger_kind} AS latest_workflow_trigger_kind",
      "#{latest_workflow_created_at} AS latest_workflow_created_at",
      "#{latest_run_id} AS latest_run_id"
    )
  }

  def previewable?
    implemented? || approved? || landing? || (closed? && landed_sha.present?)
  end

  # Same "resolvable revision" shape as previewable? — a live branch head
  # (implemented/approved/landing) or a landed commit sha on a closed Job
  # (WorkflowWorkspace's :deploy-scoped commit_sha_revision? fallback
  # checks out landed_sha directly for that case). Kept as its own
  # predicate rather than reusing previewable? since Preview and Deploy are
  # independent features that may diverge later.
  def deployable?
    implemented? || approved? || landing? || (closed? && landed_sha.present?)
  end

  def visual_review_runnable?
    (implemented? || approved?) && !active_runtime_work?
  end

  def visual_diff_runnable?
    (implemented? || approved? || landing?) && !active_runtime_work?
  end

  def active_runtime_work?
    WorkUnits::TerminalWorkflowSync.for_job(self)

    any_active_run? || WorkUnits::Ownership.active_for_job?(self)
  end

  def self.priority_rank(value)
    PRIORITIES.index(value.to_s) || PRIORITIES.length
  end

  # Materialized rather than a correlated NOT EXISTS — see
  # WorkUnits::Ownership.all_active_job_ids. The subquery form survives on its
  # own, but the Inbox smart folder ORs it together with four more subqueries
  # over `jobs`, and there MySQL rewrites it into an anti-join, loses the
  # correlation, and materializes it with a full scan.
  scope :without_active_runtime_work, -> { where.not(id: WorkUnits::Ownership.all_active_job_ids) }

  def issue?
    kind == "issue"
  end

  # Narrow {job_id => [latest_workflow_id, latest_workflow_state]} lookup.
  # with_latest_workflow_snapshot selects jobs.* plus five correlated
  # subqueries, which on a large id set can exhaust the MySQL sort buffer
  # ("Out of sort memory"). Callers that only need the latest workflow
  # identity should use this instead, which reads two columns in small batches.
  def self.latest_workflow_refs_for(job_ids, batch_size: 200)
    Array(job_ids).compact.uniq.each_slice(batch_size).each_with_object({}) do |slice, result|
      where(id: slice)
        .pluck(
          Arel.sql("jobs.id"),
          Arel.sql(latest_workflow_snapshot_sql("id")),
          Arel.sql(latest_workflow_snapshot_sql("state"))
        )
        .each { |id, workflow_id, state| result[id] = [ workflow_id, state ] }
    end
  end

  def self.latest_workflow_snapshot_sql(column)
    raise ArgumentError, "unknown workflow snapshot column" unless %w[id state trigger_kind created_at].include?(column.to_s)

    <<~SQL.squish
      (
        SELECT workflows.#{column}
        FROM workflows
        WHERE workflows.job_id = jobs.id
        ORDER BY (workflows.finished_at IS NULL) DESC, workflows.finished_at DESC, workflows.id DESC
        LIMIT 1
      )
    SQL
  end

  def self.latest_run_snapshot_sql(column)
    raise ArgumentError, "unknown run snapshot column" unless %w[id].include?(column.to_s)

    <<~SQL.squish
      (
        SELECT runs.#{column}
        FROM runs
        WHERE runs.job_id = jobs.id
        ORDER BY runs.id DESC
        LIMIT 1
      )
    SQL
  end

  def self.initial_state_for_creator(user)
    user&.product_owner? ? "needs_triage" : "triaging"
  end

  def cron?
    kind == "cron"
  end

  def direct?
    kind == "direct"
  end

  def main_grader?
    kind == "main_grader"
  end

  # The single eligibility contract for ingestion classification: only a
  # newly ingested, classifiable-kind Job still waiting in
  # `triaging / classifier_pending`. Infrastructure anchors never qualify,
  # whatever lifecycle metadata they carry.
  def ingestion_classifiable?
    Job::Kind.classifiable?(kind) && triaging? && triaging_reason_classifier_pending?
  end

  # Synthetic anchor Job for a continuous-deploy auto-trigger (see
  # MaybeDeployJob) — no issue, no PR, no operator review. Distinct from
  # `deployable?`, which is about whether a *manual* deploy can target an
  # ordinary user Job; `deploy_job?` is only ever true for the synthetic
  # anchor Job, never for the ordinary Job a manual deploy targets.
  def deploy_job?
    kind == "deploy"
  end

  # Jobs whose sole purpose is running one internal-tooling Workflow and
  # then closing — no PR, no operator review/approval step. See the
  # mark_implemented event and mark_infrastructure_job_closed below.
  def infrastructure_job?
    Job::Kind.infrastructure_values.include?(kind)
  end

  def external_pr?
    kind == "external_pr"
  end

  # The most recently created external_pr_ingest Workflow for this Job,
  # if any. Used to gate automatic rebase/landing dispatch and to drive
  # the "Retry PR Ingestion" action's visibility.
  def latest_external_pr_ingest_workflow
    workflows.where(trigger_kind: "external_pr_ingest").reorder(created_at: :desc, id: :desc).first
  end

  # True when this external PR Job's most recent ingest attempt failed
  # and has not since been explicitly retried (a fresh external_pr_ingest
  # Workflow dispatched via the "Retry PR Ingestion" action). Non-retryable
  # ingestion failure is an operator-action state — automatic rebase and
  # landing repair must not treat it as an input to fix.
  def external_pr_ingest_blocked?
    return false unless external_pr?

    latest_external_pr_ingest_workflow&.failed? || false
  end

  def main_branch_repair?
    system_kind == SYSTEM_KIND_MAIN_BRANCH_REPAIR ||
      (system_kind.blank? && direct? && issue_title == MAIN_BRANCH_REPAIR_TITLE)
  end

  # Infrastructure-kind Jobs (main_grader, deploy, ...) and system_kind-tagged
  # Jobs (main_branch_repair) never had a real human requester — `user` is
  # only populated because Job#user is a required column, not because that
  # human wrote or requested the work. Git/PR authorship for these must
  # always use the shared App/bot identity, never the nominal owner's PAT.
  def infrastructure_or_system_authored?
    infrastructure_job? || system_kind.present?
  end

  # True when the shared GitHub App/bot identity should be preferred over
  # the owner's own PAT for this Job's commits and PR, mirrored by
  # BotIdentity for git authorship and GithubClient.for_authorship for PR
  # creation. The owner's own connected PAT wins whenever one exists,
  # except for infrastructure_or_system_authored? Jobs, which always
  # prefer the bot regardless of the nominal owner's PAT status — even
  # when this repository's App installation happens to be inactive right
  # now, since git commit identity is cosmetic and needs no live
  # credential. When no bot credential is actually available,
  # GithubClient.for_authorship still falls through to GithubClient.for's
  # normal installation-or-PAT resolution for the real API credential
  # instead of forcing a human identity ahead of an infrastructure Job's
  # bot preference; see #default_credential_mode for what identity
  # actually ends up authoring the PR in that case.
  def bot_authored_pull_request?
    return true if infrastructure_or_system_authored?
    return false unless repository&.app_credential_active?

    user.blank? || user.github_token.blank?
  end

  # A direct Job launched from a named Skills:: instruction set
  # (`skill_name` + `skill_args`, see SkillJobs::Creator) rather than a
  # free-form prompt. Drives Workflows::Skill instead of Workflows::Initial
  # in #create_initial_run.
  def skill_launch?
    direct? && skill_name.present?
  end

  def skill_workflow_artifacts
    { "skill_name" => skill_name, "skill_args" => skill_args.presence || {} }
  end

  # A Job marked investigation-only at creation time: no PR is expected.
  # Drives Workflows::Investigation (prepare -> investigate -> submit_report)
  # instead of Workflows::Initial in #create_initial_run, so a blank diff
  # never dead-ends the Job in the generic not_needed closure with no
  # narrative captured.
  #
  # Set either by InvestigationJobs::Creator (a `direct` Job from a confirmed
  # chat proposal) or by issue ingest when the issue carries
  # Workflows::INVESTIGATION_LABEL.
  #
  # Investigable and investigation-launching are not the same thing. An
  # infrastructure kind may carry `investigation: true` as a descriptive flag
  # while owning its own workflow entirely -- the operator-briefing plugin's
  # `briefing_generate` does exactly that -- so launching the investigation
  # chain for it would replace the workflow it defines. Only operator-facing
  # kinds, which rely on this generic chain selection, launch it.
  def investigation_launch?
    investigation? && Job::Kind.user_facing_values.include?(kind.to_s)
  end

  def infrastructure?
    WorkDefinitions.lifecycle_managed_workflow_kinds.include?(latest_workflow_trigger_kind)
  end

  def claimed?
    claimed_by_user_id.present?
  end

  def slug
    App::Presentation.job_slug(self)
  end

  def title
    issue_title.presence || slug
  end

  # The chat permanently linked to this Job via "Chat about this" (see
  # JobChatsController) -- distinct from linked_chat_id, which is Coding/Local
  # Mode's exclusive-ownership link. Earliest attachment wins so the link
  # stays stable once a discussion has started, even if the Job is later
  # attached to additional chats as ordinary context elsewhere. Soft-deleted
  # chats are skipped so archiving a discussion permits a fresh one.
  def discussion_chat
    chat_attachments
      .joins(:chat_session)
      .merge(ChatSession.active)
      .order(:attached_at, :id)
      .first
      &.chat_session
  end

  # Returns an "issue-shaped" object (responds to #title, #body) for
  # use by prompt classes that historically only knew about GitHub
  # issues. For issue Jobs this is delegated to GithubClient by the
  # caller; for cron Jobs we synthesize one from the parent
  # ScheduledTask so PrFeedback / CiFailure / PrSummarizer prompts
  # don't need to special-case kind.
  def synthetic_issue
    if (supplied = Job::Origin.synthetic_issue(self))
      # A skill run carries its own rendered prompt; the origin only names it.
      Struct.new(:title, :body).new(
        supplied[:title].to_s,
        skill_name.present? ? issue_body.to_s : supplied[:body].to_s
      )
    elsif direct?
      Struct.new(:title, :body).new(issue_title.to_s, issue_body.to_s)
    elsif external_pr?
      Struct.new(:title, :body).new(
        issue_title.presence || "External PR ##{external_pr_number}",
        issue_body.presence || "External PR ##{external_pr_number} submitted by #{external_pr_author}"
      )
    end
  end

  # Audited 2026-05-18 (`docs/job-state-audit.md`). The :open,
  # :landing_failed, and :merged states + the :land event were
  # unreachable dead code — removed. If a real need surfaces, re-add
  # with a transition that actually enters the state, not just a
  # `from:` reference.
  aasm column: :state, whiny_transitions: false do
    after_all_transitions :record_state_transition!
    state :backlog
    state :needs_triage
    state :triaging, initial: true
    state :blocked_by_epic
    state :queued
    state :running
    state :implemented
    # Coding/Local Mode state: the job's implement step is owned by a chat session.
    # Automation is blocked while this state is active; linked_chat_id identifies
    # the owning session. Exit via release_from_coding/exit_local_mode (→ implemented) or close.
    state :coding
    state :failed
    # Legacy semi-terminal state for older no-change outcomes. New automatic
    # no-change outcomes close the Job with closure_reason=not_needed.
    state :no_change_needed
    state :approved
    state :landing
    state :closed

    event :advance_after_triage do
      transitions from: :triaging, to: :blocked_by_epic, guard: :blocked_by_epic_before_execution?
      transitions from: :triaging, to: :queued, guard: :ready_for_execution?, after: :create_initial_run_if_needed
    end

    event :release_from_backlog do
      transitions from: :backlog, to: :blocked_by_epic, guard: :blocked_by_epic_before_execution?
      transitions from: :backlog, to: :queued, guard: :ready_for_execution?, after: :create_initial_run_after_backlog_release
      transitions from: :backlog, to: :triaging
    end

    event :move_to_backlog do
      transitions from: [ :needs_triage, :triaging, :blocked_by_epic, :queued ], to: :backlog, guard: :backlog_move_allowed?
    end

    event :release_for_triage do
      transitions from: :needs_triage, to: :triaging
    end

    event :mark_classifier_uncertain do
      transitions from: :triaging, to: :triaging, after: -> {
        self.triaging_reason = "classifier_uncertain"
      }
    end

    # Puts an uncertain Job back in the classifier's queue. Without this,
    # `classifier_uncertain` was terminal by omission: IngestionClassifier and
    # ClassifyIssueJob both require `classifier_pending`, the reconciler's
    # stalled-intake detector only matched `classifier_pending`, and polling
    # dedups on the existing Job -- so one transient provider error cost the
    # Job forever .
    event :retry_classification do
      transitions from: :triaging, to: :triaging,
                  guard: :classifier_retry_available?,
                  after: -> {
                    self.triaging_reason = "classifier_pending"
                    self.triaging_uncertainty_reason = nil
                  }
    end

    event :block_by_epic do
      transitions from: [ :triaging, :queued ], to: :blocked_by_epic, guard: :blocked_by_epic_before_execution?
    end

    event :release_epic_block do
      transitions from: :blocked_by_epic, to: :queued, guard: :ready_for_execution?, after: :create_initial_run_if_needed
    end

    event :reset_from_scratch do
      # Cancellation may move the Job to queued before the reset's destructive
      # cleanup finishes. Preflight still rejects an operator request that
      # starts in queued; this source only lets an already-admitted reset
      # complete atomically after cancelling compatibility runtime records.
      transitions from: %i[queued running failed implemented approved no_change_needed], to: :blocked_by_epic,
                  guard: :reset_requires_dependency_block?
      transitions from: %i[queued running failed implemented approved no_change_needed], to: :queued,
                  after: :create_initial_run_if_needed
    end

    # Fired by Workflow#start's after-callback when a workflow
    # (initial / retry / pr_comment / ci_failure / rebase, but NOT
    # auto_merge — landing has its own state) begins executing.
    # `:queued → :running` for the first attempt on a Job;
    # `:implemented → :running` when a follow-up workflow starts on
    # a Job whose PR already exists.
    event :start_running do
      transitions from: [ :queued, :implemented ], to: :running
    end

    # Steps::PrOpen transitions :running → :implemented when the
    # initial workflow's pr_open step succeeds and the PR is open.
    # For follow-up workflows (pr_comment, ci_failure, retry that
    # didn't open a new PR), Workflow#succeed's after-callback
    # transitions :running → :implemented since the PR already exists.
    #
    # infrastructure_job? Jobs never open a
    # PR and have no operator-review step, so this event routes them
    # straight to :closed instead of :implemented. Without this guard,
    # any generic caller of mark_implemented! (e.g. the reconciler's
    # catch-all queued/succeeded and running/succeeded repair cases,
    # which aren't scoped by Job#kind) would strand these Jobs at
    # :implemented forever.
    event :mark_implemented do
      transitions from: [ :queued, :running ], to: :closed, guard: :infrastructure_job?, after: :mark_infrastructure_job_closed
      transitions from: [ :queued, :running ], to: :implemented, after: :notify_job_implemented
    end

    # Fired by Workflow#fail's after-callback for non-auto_merge
    # workflows. The Job is now waiting on operator decision — Retry
    # to attempt again (failed → queued) or Close.
    event :mark_failed do
      transitions from: :running, to: :failed
    end

    # When a rebase or stack-rebase workflow is cancelled before any run
    # starts and the job is stuck in :triaging (e.g. after a close+reopen
    # cycle from runaway workflow limits), restore it to :implemented.
    # The job has an open PR (that's why a rebase was dispatched), so
    # :implemented is the correct state. Without this rollback, the
    # merge-state poller keeps dispatching cancelled rebases indefinitely
    # because the job never advances out of :triaging.
    event :restore_after_cancelled_rebase do
      transitions from: :triaging, to: :implemented
    end

    # Operator recovery path for Jobs whose workflow state no longer
    # propagated back to the Job. Leaves the Job open and retryable.
    event :force_fail do
      transitions from: [
        :backlog,
        :needs_triage,
        :triaging,
        :blocked_by_epic,
        :queued,
        :running,
        :implemented,
        :coding,
        :no_change_needed,
        :approved,
        :landing
      ], to: :failed
    end

    # Legacy repair transition for old no-change rows. Normal no-change
    # propagation now closes the Job with closure_reason=not_needed.
    event :mark_no_change_needed do
      transitions from: :running, to: :no_change_needed
    end

    # Retry pathway: the operator clicked Retry on a failed Job.
    # Goes back to :queued so a new workflow can be instantiated.
    #
    # A failed Job keeps its approval metadata so a landing-start blocker can
    # restore it to :approved (restore_approved_after_landing_start_blocker).
    # A retry starts a new attempt instead, so that approval no longer
    # describes the work: leaving it behind let a Job come back to
    # :implemented still carrying an operator approval. The merge-state poll
    # read it as approval, re-approved the Job as `github_review` with no
    # review behind it, and the landing it then launched failed "PR is not
    # approved".
    event :retry_after_failure, after: :clear_approval_metadata do
      transitions from: :failed, to: :queued
      transitions from: :running, to: :queued
    end

    # Retry pathway after an operator reopens a cancelled Job. Reopen
    # intentionally returns the Job to :triaging, but retrying should enqueue
    # exactly one fresh retry Workflow, not re-run the first-attempt triage
    # callback that may create another initial Workflow.
    event :queue_reopened_retry do
      transitions from: :triaging, to: :queued, guard: :ready_for_execution?
    end

    # Operator takes over a Job from the Local Mode chat. Acquires the coding
    # session on this Job, linking it to the chat so the agent can commit and
    # trigger graders via complete_implement_step.
    event :enter_local_mode do
      transitions from: :implemented, to: :coding
    end

    # Completes or cancels a local-mode coding session, returning the Job to
    # :implemented so it can be approved/re-edited normally.
    event :exit_local_mode do
      transitions from: :coding, to: :implemented
    end

    event :approve, before: :assign_approval_metadata do
      transitions from: :implemented, to: :approved, guard: :strict_epic_dependencies_satisfied_for_approval?
    end

    event :restore_approved_after_landing_start_blocker, after: :clear_runaway_protection do
      transitions from: :failed, to: :approved
    end

    event :unapprove, after: :clear_approval_metadata do
      transitions from: :approved, to: :implemented
    end

    # Coding Mode lifecycle events. `claim_for_coding` enters the :coding state
    # when a chat session's Coding Mode takes ownership of the implement step.
    # `release_from_coding` exits back to :implemented (taken-over job cancel /
    # eventual handoff). Closing a coding job uses the normal `close` event.
    event :claim_for_coding do
      transitions from: [ :queued, :implemented ], to: :coding
    end

    event :release_from_coding do
      transitions from: :coding, to: :implemented
    end

    event :start_landing do
      transitions from: :approved, to: :landing
    end

    # Reconciler-only repair for lifecycle-managed landing work that started
    # while the Job still looked like ordinary active work. Landing workflows
    # own their Job lifecycle; keeping the Job in :landing is what makes the
    # landing queue UI, failure handling, and slot release code agree.
    event :repair_to_landing do
      transitions from: :running, to: :landing
    end

    # Single after-callback hook on the transition. The previous
    # event-level `after: :refresh_epic_auto_state` was redundant
    # with the after_save callback and just made the wiring harder
    # to read.
    event :close do
      transitions from: [ :backlog, :needs_triage, :triaging, :blocked_by_epic, :queued, :running, :implemented, :failed, :no_change_needed, :approved, :landing, :coding ], to: :closed, after: -> {
        self.finished_at = Time.current
        self.commits_behind_base = nil
        notify_pr_merged
        refresh_epic_auto_state
      }
    end

    event :fail_landing do
      transitions from: :landing, to: :implemented, after: -> {
        clear_approval_metadata
      }
    end

    # Deferring landing is "we want to merge but not right now" — e.g.
    # mergeable_state needs a rebase first, or a transient GitHub
    # error. The approval persists (operator's intent is unchanged);
    # the Job stays in :approved so LandingQueueProcessor can re-pick
    # it up automatically once the blocker clears (rebase finishes,
    # GitHub recovers). Contrast with fail_landing, which is the
    # "give up; require operator re-approval" path.
    event :defer_landing do
      transitions from: :landing, to: :approved
    end

    # Undoes a close. Clears closure_reason + finished_at so the thread
    # looks alive again. Doesn't un-cancel any cancelled Runs (those
    # invocations really did stop) — the user follows up with
    # "Retry" to spawn a fresh Run if they want.
    # Polling resumes automatically once the Job is open again.
    event :reopen do
      transitions from: :closed, to: :triaging, after: -> {
        self.closure_reason = nil
        self.finished_at = nil
        self.failure_count = 0
        self.reopened_at = Time.current
        self.triaging_reason ||= "classifier_pending"
        self.runaway_protection = nil
        self.runaway_protection_at = nil
        forget_pull_request_closed_by_cleanup
      }
    end
  end

  # Issue Jobs autostart their initial Run on create (the standard
  # issue-driven flow). Cron Jobs do NOT — PollScheduledTasksJob
  # creates the initial Run explicitly with a pre-rendered prompt
  # (variables expanded, preamble wrapped) so that {{date}} and
  # friends reflect the fire time, not whatever moment RunJob happens
  # to start executing.
  #
  # Skip both for Jobs that are created already closed — the
  # "preempted" path where Syrus discovered an external PR already
  # targeting this issue and recorded the Job for the operator's
  # awareness without scheduling any agent work.
  after_create :seed_parsed_dependencies
  after_create :resolve_pending_dependencies_targeting_self
  after_create_commit :broadcast_app_job_created
  after_commit :invalidate_dashboard_counts
  # `after_save :refresh_epic_auto_state` used to fire on every save.
  # Keep it scoped to changes that actually affect the epic rollup:
  # state transitions, validity, epic membership, and closure metadata.
  # The :close event also calls it explicitly via the transition
  # `after:` lambda.
  after_save :refresh_epic_auto_state,
             if: -> { epic_id.present? && (saved_change_to_state? || saved_change_to_validity? || saved_change_to_epic_id? || saved_change_to_closure_reason?) }
  # The refresh writes the Epic after this Job row, so the Epic is locked
  # before the Job is written (NY40, parents before children). Same condition,
  # before the save.
  before_save :lock_epic_for_rollup!,
              if: -> {
                epic_id.present? &&
                  (will_save_change_to_state? || will_save_change_to_validity? || will_save_change_to_epic_id? ||
                    will_save_change_to_closure_reason? || will_save_change_to_parent_job_id?)
              }
  # A stack parent is a Job lock, so restore it only after the Epic lock above
  # has been acquired (the global order is Epic -> Job).
  before_save :restore_new_stack_parent_branch, if: :will_save_change_to_parent_job_id?
  after_commit :reopen_recent_closed_epic, if: :saved_change_to_epic_id?
  after_commit :suggest_stale_closed_epic_assignment, if: :stale_closed_epic_assignment?

  with_options unless: :break_glass_transition? do
    after_update_commit :rebase_stack_children_after_successful_parent_close, if: :saved_change_to_stack_parent_resolved_terminal?
    after_update_commit :start_dependent_jobs_after_implementation, if: :saved_change_to_implemented?
    after_update_commit :refresh_execution_ready_dependent_epics, if: :saved_change_to_implemented?
    after_update_commit :enqueue_deferred_visual_diff_work_after_implementation, if: :saved_change_to_implemented?
    after_update_commit :promote_queued_chat_pending_actions, if: :saved_change_to_implemented?
    after_update_commit :auto_approve_main_branch_repair_after_implementation, if: :saved_change_to_implemented_main_branch_repair?
  end
  # Domain events are published from an after_*_commit hook, not from inside
  # the AASM transition, so a subscriber never observes a state that a later
  # rollback undoes.
  # workflow-engine-v3 C4: the request's identity, independent of the door it
  # came through. Derived rather than assigned, so it cannot drift from the
  # issue/PR/task it names, and recomputed when that identity changes.
  before_save :assign_source_ref, if: -> { new_record? || will_save_change_to_issue_number? || will_save_change_to_external_pr_number? }

  after_create_commit :publish_job_created_event
  with_options unless: :break_glass_transition? do
    after_update_commit :publish_job_closed_event, if: :saved_change_to_closed?
    after_update_commit :publish_job_approved_event, if: :saved_change_to_approved?
    after_update_commit :publish_job_state_changed_event, if: :state_changed_in_transaction?
    after_update_commit :publish_deterministic_chat_outcome, if: :state_changed_in_transaction?
    after_update_commit :cancel_queued_chat_pending_actions, if: :saved_change_to_closed?
    after_update_commit :finish_stale_work_units_after_close, if: :saved_change_to_closed?
    after_update_commit :cancel_stale_work_intents_after_close, if: :saved_change_to_closed?
    after_update_commit :enqueue_runtime_session_cleanup, if: :saved_change_to_terminal_state?
    after_update_commit :enqueue_close_external_pr, if: :saved_change_to_closed_external_pr_to_close?
    after_update_commit :enqueue_abandoned_work_cleanup, if: :saved_change_to_closed_abandoned_work?
    after_update_commit :ensure_main_branch_repair_after_close, if: :saved_change_to_closed_main_branch_repair?
    after_update_commit :enqueue_urgent_job_closed, if: :saved_change_to_closed_urgent_job?
    after_update_commit :start_dependent_jobs_after_successful_close, if: :saved_change_to_successful_closed_dependency?
    after_update_commit :refresh_dependent_epics_after_close, if: :closed_dependency_evidence_changed?
    after_update_commit :start_dependent_jobs_after_approval, if: :saved_change_to_approved?
    after_update_commit :cancel_queued_retry_workflows_after_approval, if: :saved_change_to_approved?
    after_update_commit :cancel_deferred_visual_diff_work_after_approval, if: :saved_change_to_approved?
    after_update_commit :poll_pr_checks_after_approval, if: :saved_change_to_approved?
    after_update_commit :dispatch_upstream_export_after_approval, if: :saved_change_to_approved?
    after_update_commit :enqueue_landing_queue_processor, if: :saved_change_needs_landing_queue_processor?
    after_update_commit :publish_goal_implemented_event, if: :saved_change_to_implemented?
    after_update_commit :publish_goal_approved_event, if: :saved_change_to_approved?
    after_update_commit :publish_goal_closed_event, if: :saved_change_to_closed?
  end
  # One declaration for both: Rails keeps only the last commit callback
  # registered under a method name, so separate create and update lines left
  # new Jobs unannounced (and unindexed until their first update).
  after_commit :publish_job_upserted_event, on: %i[create update]
  after_update_commit :broadcast_app_job_updated
  after_update_commit :broadcast_app_chat_job_status_updates, if: :saved_change_to_state?

  def solid_queue_priority
    PRIORITY_TO_SQ.fetch(priority.to_s, PRIORITY_TO_SQ["medium"])
  end

  def enqueue_runtime_session_cleanup
    RuntimeSessionJobCleanupJob.perform_later(
      id,
      trigger: [ state, closure_reason ].compact_blank.join(":")
    )
  end

  # "The thread is alive" — any non-terminal state. Distinct from
  # the (removed) AASM :open state predicate; the name is preserved
  # to match the GitHub-issue vocabulary the rest of the codebase
  # uses (`open_threads` scope, GitHub API's "state=open" filter).
  def open?
    !closed?
  end

  def pause_manually!(by_user:)
    update!(
      manual_paused: true,
      manual_paused_at: Time.current,
      manual_paused_by_user: by_user
    )
  end

  def unpause_manually!
    update!(
      manual_paused: false,
      manual_paused_at: nil,
      manual_paused_by_user: nil
    )
  end

  # One automatic retry. A transient provider error should not cost a Job
  # forever, but a classifier that is uncertain twice is telling us something
  # about the issue rather than about the provider, and that is a person's
  # call -- which is what the triage decision is for.
  MAX_CLASSIFIER_ATTEMPTS = 2

  def classifier_retry_available?
    triaging_reason_classifier_uncertain? && classifier_attempts < MAX_CLASSIFIER_ATTEMPTS
  end

  # A person looked at the issue and said "yes, work on this". The classifier's
  # opinion (or lack of one) stops mattering at that point, so the uncertainty
  # is cleared rather than carried into execution.
  def accept_triage!
    return false unless awaiting_triage_decision?
    return false if triaging_reason_placement_confirmation?

    next_reason = triaging_reason_proposed_job? ? "proposed_job" : "classifier_pending"
    update!(triaging_reason: next_reason, triaging_uncertainty_reason: nil)
    advance_after_triage! if may_advance_after_triage?
    true
  end

  def accept_placement_confirmation!(decision)
    return false unless triaging? && triaging_reason_placement_confirmation?

    transaction do
      choices = {
        "suggested" => [ placement_recommendation.to_h["profile"], "accepted" ],
        "linux" => [ "linux", "rejected" ]
      }
      profile_name, recommendation_status = choices.fetch(decision.to_s) do
        raise ArgumentError, "placement decision must be suggested or linux"
      end
      profile = ExecutionPlacementProfile.fetch(profile_name)

      PlannedExecutionRequirement.new(
        capabilities: profile.capabilities,
        source: "operator_confirmed"
      ).assign_to(self)
      self.placement_recommendation_status = recommendation_status
      self.triaging_reason = "classifier_pending"
      save!
      advance_after_triage!
    end
    true
  end

  # And "no, this isn't something to work on". Closed as `cancelled` rather
  # than one of the successful reasons: nothing was delivered, and recording it
  # as a success would corrupt the same attribution that closure reasons exist
  # to keep honest.
  def reject_triage!
    return false unless awaiting_triage_decision?

    cancel_active_runs_and_close!("cancelled")
    true
  end

  def awaiting_triage_decision?
    triaging? && (triaging_reason_classifier_uncertain? || triaging_reason_placement_confirmation? || triaging_reason_proposed_job?)
  end

  def ready_for_execution?
    validity == "valid" && !triaging_reason_pending_epic_ref? && !blocked_by_epic_before_execution?
  end

  def has_pull_request?
    pr_number.present? || external_pr_number.present? || fork_review_pr_number.present?
  end

  def backlog_move_allowed?
    return false if has_pull_request?
    return false if workflows.where(state: %w[queued running]).exists?
    return false if runs.active.exists?

    true
  end

  def effective_target_repository
    target_repository || repository
  end

  def workflow_agent_provider
    Job::ProviderSetting::Base.for(job_provider_setting).resolve(self)
  end

  def job_provider_setting_default?
    job_provider_setting == Job::ProviderSetting::Base::DEFAULT_VALUE
  end

  def switch_job_provider_setting!(setting, model: nil, effort_level: nil)
    previous_provider = workflow_agent_provider
    assign_attributes(job_provider_setting: setting, model: model, effort_level: effort_level)
    self.agent_provider = workflow_agent_provider
    save!
    next_provider = workflow_agent_provider
    if previous_provider.present? && previous_provider != next_provider
      repin_provider_paused_unstarted_workflows!(from: previous_provider, to: next_provider)
    end
    App::ProviderAvailability.broadcast_changed(user: user, provider: previous_provider) if previous_provider.present? && previous_provider != next_provider
    App::ProviderAvailability.broadcast_changed(user: user, provider: next_provider)
    ProviderAvailabilityWakeup.call(provider: next_provider, user: user, force: true)
  end

  def effective_pr_repository
    pr_repository || repository
  end

  # True when the job is working in a fork and targeting a different upstream
  # repository. In this mode, pr_open creates a fork review PR (feature branch
  # → fork default branch) as a staging artifact rather than opening the
  # upstream PR directly. The upstream PR is created by ForkReviewApprover
  # after the fork review PR is approved or merged.
  def in_fork_review_mode?
    target_repository_id.present? && target_repository_id != repository_id
  end

  def blocked_by_epic_before_execution?
    return false unless epic
    return false if epic.releases_jobs_for_execution?

    true
  end

  def reset_requires_dependency_block?
    blocked_by_epic_before_execution? || !dependencies_satisfied_for_execution?
  end

  def prepare_skip_reason
    return "repository_configuration" unless repository.effective_prepare_enabled
    return "issue_label" if prepare_skip_reason_override == "issue_label"
    return "issue_label" if skip_prepare?
    return "issue_label" if WorkflowArtifactValue.where(workflow_id: Workflow.where(job_id: id).select(:id), key: "prepare_skipped_reason")
      .any? { |entry| entry.value == "issue_label" }

    nil
  end

  def domain_event_payload
    {
      job_id: id,
      repository_id: repository_id,
      user_id: user_id,
      kind: kind,
      state: state,
      closure_reason: closure_reason,
      origin: origin,
      origin_id: origin_id,
      epic_id: epic_id,
      issue_number: issue_number,
      pr_number: pr_number,
      external_pr_number: external_pr_number,
      approved_by_user_id: approved_by_user_id,
      scheduled_task_id: (respond_to?(:scheduled_task_id) ? scheduled_task_id : nil)
    }
  end

  def publish_job_created_event
    Syrus::Events.publish("job.created", **domain_event_payload)
  end

  def publish_job_upserted_event
    Syrus::Events.publish("job.upserted", **domain_event_payload)
  end

  # For callers that change something a Job's derived representation depends on
  # without writing the Job row itself -- JobMetadataRefreshApplier writes a
  # workflow artifact that feeds the search body, for instance. Without this
  # the change would never reach anything listening for job.upserted.
  def publish_upserted!
    publish_job_upserted_event
  end

  # Every Job that entered through the same door with the same identity, across
  # input sources. `external_ref` cannot answer this: it holds the bare issue
  # number and is only unambiguous when scoped to one input source.
  def self.for_source_ref(ref)
    return none if ref.blank?

    where(source_ref: ref)
  end

  def assign_source_ref
    self.source_ref = SourceRef.for_job(self)
  end

  def publish_job_closed_event
    Syrus::Events.publish("job.closed", **domain_event_payload, workflow_id: latest_workflow_id)
  end

  def publish_job_approved_event
    Syrus::Events.publish("job.approved", **domain_event_payload)
  end

  def publish_job_state_changed_event
    previous, current = saved_change_to_state
    Syrus::Events.publish("job.state_changed", **domain_event_payload.merge(previous_state: previous, state: current))
  end

  def publish_deterministic_chat_outcome
    transition = StateTransition.find_by(id: last_recorded_state_transition_id, subject: self)
    return unless transition && transition.to_state == state

    ChatJobOutcome.publish!(job: self, transition: transition)
  rescue StandardError => error
    Rails.logger.error("[Job] deterministic chat outcome publication failed job_id=#{id}: #{error.class}: #{error.message}")
  end

  # The stored reason under its current registry name. Rows written before a
  # rename keep the legacy name until the one-off closure-reason backfill
  # rewrites them; deciding readers (dependencies, Epic completion) compare
  # this, so a Job closed as no_changes still satisfies its dependents and
  # completes its Epic before an admin runs the backfill (F170).
  def normalized_closure_reason
    closure_reason && ClosureReason.normalize(closure_reason)
  end

  # Closing refreshes the Epic's state, so the Epic is locked before the Job
  # row is written (NY40, parents before children).
  def close_with_reason!(reason, references: [], note: nil, actor_type: nil, actor_id: nil, via: nil)
    reason = ClosureReason.normalize(reason)
    definition = ClosureReason.fetch(reason)
    references = Array(references).filter_map do |reference|
      model_type = reference.class.respond_to?(:model_name) ? reference.class.model_name.element : nil
      if model_type.in?(%w[job epic]) && reference.respond_to?(:id)
        { "type" => model_type, "id" => reference.id }
      elsif reference.respond_to?(:to_h)
        reference.to_h.stringify_keys.presence
      else
        reference.presence
      end
    end

    metadata = {
      "actor_type" => actor_type,
      "actor_id" => actor_id,
      "via" => via,
      "closure_references" => references,
      "closure_note" => note.to_s.strip.presence
    }.compact
    transaction do
      Lineage.lock!(self)
      StateTransition.with_source(StateTransition.current_source, user: StateTransition.current_user,
                                  reason: definition.reason,
                                  metadata: StateTransition.current_reason_metadata.merge(metadata)) do
        update!(closure_reason: definition.reason)
        close!
      end
    end
  end
  def approve_for_landing!
    return true if approved? || landing? || closed?

    approve!(via: "github_review")
  end

  def auto_merge_enabled?
    auto_merge_enabled || repository.auto_merge_enabled?
  end

  def mark_feedback_addressed!(addressed_at)
    return if addressed_at.blank?
    return if last_feedback_addressed_at && last_feedback_addressed_at >= addressed_at

    update!(last_feedback_addressed_at: addressed_at)
  end

  # Returns true when the repository's review_policy is satisfied by
  # the existing job_approvals. Used by the approve action and the
  # landing queue to gate the job's transition to :approved.
  def approval_satisfied?
    ReviewPolicies.for(repository.review_policy).new(self).satisfied?
  end

  # Approval may happen while an upstream Epic is still in progress. Landing
  # remains strictly gated by the Epic dependency checks in the merge-train
  # dispatcher and assemble step.
  def strict_epic_dependencies_satisfied_for_approval?
    true
  end

  # Returns true when +user+ is eligible to add a JobApproval vote.
  # The creator (user_id) is blocked unless they are also the owner.
  def can_add_job_approval?(user)
    return false unless implemented?
    return false unless strict_epic_dependencies_satisfied_for_approval?

    user.id == effective_owner_id || user.id != user_id
  end

  # owner_user_id when set, else the creating user. Mirrors the
  # `effectively_owned_by` scope so a job with a NULL owner still
  # resolves to its creator.
  def effective_owner_id
    owner_user_id.presence || user_id
  end

  def approve!(*args, **kwargs)
    raise AASM::InvalidTransition.new(self, :approve, :default) unless may_approve?

    approve(*args, **kwargs).tap { save! }
  end

  def unapprove!(*args, **kwargs)
    raise AASM::InvalidTransition.new(self, :unapprove, :default) unless may_unapprove?

    unapprove(*args, **kwargs).tap { save! }
  end

  # True while a chat_feedback or pr_comment workflow is queued/running
  # against this Job. Guards against re-approving (or otherwise advancing)
  # a Job whose PR still shows a stale GitHub APPROVED review while a fix
  # for that same feedback is actively in flight.
  def active_feedback_workflow?
    WorkUnits::Ownership.active_for_job_kind?(self, Workflow::TriggerKind.feedback_values)
  end

  def approval_withdrawn?
    approval_withdrawn_at.present?
  end

  # Whether the Job carries a recorded approval: who or what approved it, and
  # when. A Job in :approved or :landing must always have one
  # (Invariants::ApprovalBacking), and LandingApprovalGate refuses to start a
  # landing without it.
  def approval_recorded?
    approved_at.present? && approved_via.present?
  end

  def record_github_review_approval!(review_url:, approved_at: Time.current, reviewer_user: nil)
    return false unless may_approve?

    approver = reviewer_user || user
    approval = job_approvals.find_or_initialize_by(user: approver)
    stale_withdrawn_approval = approval_withdrawn? &&
      approval.approved_at.present? &&
      approval.approved_at <= approval_withdrawn_at
    if stale_withdrawn_approval
      approval.approved_at = approved_at
    else
      approval.approved_at ||= approved_at
    end
    approval.save!

    return false unless approval_satisfied?

    approve!(
      via: "github_review",
      evidence: { "github_review_url" => review_url }.compact,
      at: approved_at
    )
  end

  # Cancels every active Run on this Job and closes the thread. Used by
  # both the Cancel button (reason: "cancelled") and Restart (reason:
  # "replaced"). Idempotent on already-closed Jobs.
  def cancel_active_runs_and_close!(reason)
    return if closed?

    transaction do
      # The active work first, top down (NY40): cancelling Runs rolls up to
      # their Steps and Workflows, then closing refreshes the Epic. Then
      # reloaded as lock! did.
      Lineage.lock_active_work!(self)
      reload(lock: true)
      cancel_active_execution!
      close_with_reason!(reason)
    end
  end

  # Stops an in-progress landing attempt without closing the Job, unlike
  # cancel_active_runs_and_close!. Cancels the active landing workflow --
  # a solo auto_merge/external_pr_merge Workflow owned by this Job, or the
  # single Epic-wide merge_train Workflow when this Job is a train member
  # (active_runtime_workflows resolves that through WorkUnitMember, not
  # Workflow#job_id, so it works for any train member, not just the
  # anchor). Each landing Workflow's after_cancel hook
  # (LandingFailureHandler / MergeTrainFailureHandler) reverts the Job to
  # :implemented and clears approval, same as a genuine landing failure --
  # an explicit stop should require the operator to re-approve, not
  # silently re-enter the landing queue. The trailing fail_landing! is a
  # fallback for the (should-be-rare) case where no active landing
  # workflow was found or its hook didn't move the Job out of :landing.
  def stop_landing!
    return unless landing?

    active_runtime_workflows.select(&:landing_workflow?).each do |workflow|
      WorkUnits::WorkflowCancellation.cancel!(
        workflow,
        reason: "operator_stopped_landing",
        cause: operator_cancellation_cause("job#stop_landing!", "job_id" => id),
        artifacts: {
          "cancelled_reason" => "operator_stopped_landing",
          "cancelled_at" => Time.current.iso8601
        }
      )
    end

    reload
    fail_landing! if landing? && may_fail_landing?
  end

  # Cause for operator-initiated cancels: the signed-in user when there is one,
  # otherwise the ambient cause or a system actor.
  def operator_cancellation_cause(control_path, source = {})
    ambient = Current.cancellation_cause
    return ambient if ambient.present?

    user = Current.user
    {
      kind: "operator_cancellation",
      initiator_class: user ? "User" : "system",
      initiator_id: user&.id,
      control_path: control_path,
      source: source
    }
  end

  def cancel_active_execution!(reason: "operator_cancelled", cause: nil)
    cause ||= operator_cancellation_cause("job#cancel_active_execution!", "job_id" => id)
    transaction do
      active_runtime_workflows.each do |workflow|
        WorkUnits::WorkflowCancellation.cancel!(
          workflow,
          reason: reason,
          cause: cause,
          artifacts: {
            "cancelled_reason" => reason,
            "cancelled_at" => Time.current.iso8601
          }
        )
      end

      runs.active.find_each do |run|
        run.cancel! if run.may_cancel?
        run.save!
      end

      WorkUnits::Ownership.active_units_for_job(self).each do |unit|
        unit.preempt!(reason: reason) if unit.active?
      end

      # Workflows from before WorkUnit ownership (or of a kind it does not
      # track) are invisible to active_runtime_workflows; closing a Job left
      # one blocked under the closed Job indefinitely. Nothing may stay
      # active once the Job's execution is cancelled.
      workflows.where(state: %w[queued running blocked]).find_each do |workflow|
        WorkUnits::WorkflowCancellation.cancel!(
          workflow,
          reason: reason,
          cause: cause,
          artifacts: { "cancelled_reason" => reason, "cancelled_at" => Time.current.iso8601 }
        )
      end
    end
  end

  # Cancels every other active Workflow on this Job right before "Rebase
  # Now" starts a fresh rebase Workflow. Unlike cancel_active_runs_and_
  # close!, this does NOT close the Job — the caller starts a new Workflow
  # immediately after, which drives the Job's state itself via
  # Workflow#propagate_start_to_job!. Marks each cancelled Workflow's
  # artifacts with Workflow::SUPERSEDED_BY_REBASE_REASON so
  # Workflow#propagate_cancel_to_job! skips its own Job-state side effect
  # (it would otherwise mark a :running Job :failed moments before the
  # rebase workflow starts). Skips landing/coding-handoff/local-mode-
  # handoff/infrastructure workflows — those own their own lifecycle and
  # must not be pre-empted by a manual rebase click. Returns true if
  # anything was cancelled.
  def cancel_active_workflows_for_rebase!
    cancelled = false
    active_runtime_workflows.each do |workflow|
      next if workflow.landing_workflow? || workflow.coding_handoff_workflow? ||
              workflow.local_mode_handoff_workflow? || workflow.infrastructure_workflow?
      next unless workflow.may_cancel?

      workflow.artifacts = (workflow.artifacts || {}).merge(
        "cancelled_reason" => Workflow::SUPERSEDED_BY_REBASE_REASON,
        "cancelled_at" => Time.current.iso8601,
        "unapplied_feedback" => unapplied_chat_feedback?(workflow)
      )
      WorkUnits::WorkflowCancellation.cancel!(
        workflow,
        reason: Workflow::SUPERSEDED_BY_REBASE_REASON,
        cause: { kind: "stack_topology_repair", initiator_class: "system", control_path: "job#supersede_for_rebase",
                 source: { "job_id" => id, "workflow_id" => workflow.id } },
        artifacts: workflow.artifacts
      )
      cancelled = true
      set_needs_attention!(reason: UNAPPLIED_FEEDBACK_ATTENTION_REASON) if unapplied_chat_feedback?(workflow)
    end
    cancelled
  end

  def unapplied_chat_feedback?(workflow)
    workflow.trigger_kind == "chat_feedback" &&
      !workflow.steps.where(kind: %w[push push_after_rebase], state: "succeeded").exists?
  end
  private :unapplied_chat_feedback?

  def active_runtime_workflows
    WorkUnits::TerminalWorkflowSync.for_job(self)

    Workflow
      .where(id: WorkUnits::Ownership.active_workflow_ids([ id ], kinds: WorkDefinitions.first_class_work_unit_kinds).to_a)
      .order(:created_at, :id)
      .to_a
  end

  def mark_externally_implemented!(number)
    transaction do
      # The active work first, top down (NY40).
      Lineage.lock_active_work!(self)
      runs.active.find_each do |run|
        run.cancel! if run.may_cancel?
        run.save!
      end

      self.external_pr_number = number
      self.state = "implemented"
      self.closure_reason = nil
      self.finished_at = nil
      self.landing_failure_reason = nil
      self.landing_failure_code = nil
      clear_approval_metadata
      save!
    end
  end

  # The most recently created Run on this thread, regardless of state.
  def current_run
    runs.reorder(created_at: :desc, id: :desc).first
  end

  def landing_failure_kind
    LandingFailureCode.resolve(landing_failure_code)
  end
  # The closure reason an operator (or the close_job chat
  # tool) applies to an investigation Job after reviewing its submitted
  # report -- see Workflows::Investigation. Investigation Jobs never close
  # themselves; this is only ever applied by an explicit operator action.
  INVESTIGATION_REPORTED_CLOSURE_REASON = "investigation_reported".freeze
  SUCCESSFUL_CLOSURE_REASONS = ClosureReason.successful_values
  # --- needs_attention flag --------------------------------------------------
  # Called by RunJob after a non-rebase run fails. Increments the
  # failure counter and auto-closes the job if the configured threshold
  # is reached, preventing further polling from scheduling new runs
  # until an operator reopens it (which also resets the counter).
  def record_run_failure!
    increment!(:failure_count)
    return if closed?
    if failure_count >= AppSetting.max_job_failures
      close_with_reason!("too_many_failures")
      NotificationService.create_for(
        user: user,
        kind: "job_failed",
        job: self,
        pr_url: notification_pr_url,
        body: "#{slug} failed after repeated retries: #{title.truncate(80)}"
      )
    end
  end

  def enforce_workflow_runaway_limits!(created_workflow: nil, failed_workflow: nil)
    return if closed?
    return if runaway_protection.present?

    total = runaway_counted_workflows.count
    return close_for_workflow_runaway!("too_many_workflows", created_workflow || failed_workflow, total: total) if total >= MAX_TOTAL_WORKFLOWS
    return unless failed_workflow

    failed_streak = consecutive_failed_workflows_count
    return if failed_streak < MAX_CONSECUTIVE_FAILED_WORKFLOWS

    close_for_workflow_runaway!("too_many_failed_workflows", failed_workflow, total: total, failed_streak: failed_streak)
  end

  def consecutive_failed_workflows_count
    runaway_counted_workflows.reorder(created_at: :desc, id: :desc)
             .limit(MAX_CONSECUTIVE_FAILED_WORKFLOWS)
             .select(:id, :state, :failure_reason, :trigger_kind)
             .preload(:workflow_artifact_values)
             .take_while { |workflow| workflow.failed? && !landing_start_blocker_workflow?(workflow) }
             .count
  end

  def runaway_counted_workflows
    workflows_since_latest_reopen.where.not(id: system_rerouted_unstarted_workflows.select(:id))
  end

  def system_rerouted_unstarted_workflows
    workflows_since_latest_reopen
      .where(state: "cancelled")
      .where.not(id: Step.where.not(started_at: nil).select(:workflow_id))
      .joins(:workflow_artifact_values)
      .where(workflow_artifact_values: { key: Workflows::CancellationAttribution::ARTIFACT_KEY })
      .where("workflow_artifact_values.value LIKE ?", "%provider_rerouting%")
  end

  def landing_start_blocker_workflow?(workflow)
    return false unless workflow&.landing_workflow?

    LandingQueueReentry.landing_start_blocker?(
      workflow.failure_reason.presence ||
        workflow.artifact("failure_reason") ||
        WorkUnits::StartBlock.for(workflow).reason
    )
  end

  def workflows_since_latest_reopen
    return workflows unless reopened_at?

    workflows.where(Workflow.arel_table[:created_at].gteq(reopened_at))
  end

  def runaway_protected?
    runaway_protection.present?
  end

  def close_for_workflow_runaway!(reason, workflow, total:, failed_streak: nil)
    if workflow&.state.in?(%w[queued running]) && workflow.may_cancel?
      WorkUnits::WorkflowCancellation.cancel!(
        workflow,
        reason: "workflow_runaway",
        cause: { kind: "automatic_recovery", initiator_class: "system", control_path: "job#close_for_workflow_runaway!",
                 source: { "job_id" => id, "workflow_id" => workflow.id } },
        artifacts: {
          "cancelled_reason" => "workflow_runaway",
          "cancelled_at" => Time.current.iso8601,
          "workflow_runaway_reason" => reason
        }
      )
    end

    # Transition to :failed without closing, so the branch is preserved and
    # ReapStaleBranchesJob does not delete it. Reload to pick up any state
    # changes made by propagate_cancel_to_job! in the workflow's cancel callback.
    reload unless new_record?
    unless failed?
      force_fail! if may_force_fail?
      save!
    end

    failed_streak ||= consecutive_failed_workflows_count
    update!(
      runaway_protection:    reason,
      runaway_protection_at: Time.current
    )

    # Runaway protection fails a Job without closing it, so job.closed never
    # fires here -- an origin that keeps a failure budget still has to hear
    # about it.
    Syrus::Events.publish("job.runaway_stopped", **domain_event_payload.merge(runaway_reason: reason))

    NotificationService.create_for(
      user: user,
      kind: "job_failed",
      job: self,
      pr_url: notification_pr_url,
      body: "#{slug} stopped after runaway workflow activity: #{title.truncate(80)}"
    )
    run = workflow&.runs&.order(:id)&.last || current_run
    return unless run

    JobLog.append!(
      run: run,
      kind: "system",
      chunk: "job stopped: #{reason} (#{total} total workflows, #{failed_streak} consecutive failed workflows)"
    )
  end

  # Derives origin/origin_id from whichever column is authoritative today, so
  # every creation path records provenance without each one being taught to.
  #
  # Callers that already know their origin (a plugin creating its own Job) set
  # it explicitly and this leaves it alone. Step 4 of the Job Origin migration
  # drops the columns read here; until then they stay authoritative and this
  # keeps the new columns in step with them.
  def default_origin
    self.origin_id = derived_origin_id if origin_id.blank?
    self.origin = derived_origin if origin.blank?
  end

  def derived_origin
    return "scheduled_tasks" if scheduled_task_id.present?
    return input_source_origin if input_source&.type.present?
    return "github_source" if issue_number.present? || external_pr_number.present?

    Job::Origin::CORE
  end

  # InputSource is STI and its subclasses ship in the source plugins, which are
  # named "<source>_source" -- InputSources::Github in github_source,
  # InputSources::Linear in linear_source. Taken as a naming convention rather
  # than asked of the record, because this whole derivation is a compatibility
  # shim: creation paths set origin explicitly once they are moved onto it.
  def input_source_origin
    "#{input_source.type.to_s.demodulize.underscore}_source"
  end

  def derived_origin_id
    return scheduled_task_id.to_s if scheduled_task_id.present?
    return issue_number.to_s if issue_number.present?
    return external_pr_number.to_s if external_pr_number.present?

    nil
  end

  private

  # Touches and poll bookkeeping commit constantly without moving a count;
  # see App::DashboardChromeCache.count_relevant_change?.
  def invalidate_dashboard_counts
    return unless App::DashboardChromeCache.count_relevant_change?(committed_columns)

    repository_ids = [ repository_id ]
    repository_ids << repository_id_previously_was if repository_id_previously_changed?
    repository_ids.compact.uniq.each do |id|
      App::DashboardChromeCache.invalidate_counts!(id, subjects: %w[job epic workflow])
    end
  end

  def repin_provider_paused_unstarted_workflows!(from:, to:)
    provider_account_id = user.default_provider_account(to)&.id
    workflows
      .joins(:work_unit)
      .where(state: %w[queued running], agent_provider: from)
      .where(work_units: {
        state: "blocked",
        blocked_reason: WorkUnits::Gates::ProviderAvailability::REASON
      })
      .where.not(
        id: Workflow.joins(steps: :runs).select("workflows.id")
      )
      .update_all(agent_provider: to, provider_account_id: provider_account_id, updated_at: Time.current)
  end

  def finish_stale_work_units_after_close
    WorkUnits::Ownership.active_units_for_job(self).each do |unit|
      next unless unit.active?

      workflow = unit.workflow
      if workflow&.terminal?
        unit.mark_terminal!(workflow.state)
      elsif workflow.blank?
        unit.preempt!(reason: "job_closed")
      end
    end
  end

  # A unit not yet attached to a Workflow (blocked before launch) is the
  # Job's only through its scope or its memberships, which no Workflow
  # cascade reaches. Captured before the memberships are deleted.
  def remember_workflowless_work_unit_ids
    @workflowless_work_unit_ids = WorkUnit.where(workflow_id: nil)
      .where(scope_type: "job", scope_id: id)
      .or(WorkUnit.where(workflow_id: nil, id: WorkUnitMember.where(job_id: id).select(:work_unit_id)))
      .pluck(:id)
  end

  # Removes what the Workflow cascade cannot reach: workflow-less units that
  # were this Job's alone, and job-scoped intents no unit carries any more.
  # A workflow-less unit another Job is still a member of stays that Job's.
  def remove_workflowless_work_engine_records
    unit_ids = Array(@workflowless_work_unit_ids)
    WorkUnit.where(id: unit_ids, workflow_id: nil)
      .where.not(id: WorkUnitMember.where(work_unit_id: unit_ids).select(:work_unit_id))
      .find_each(&:destroy!)

    # Plucked: MySQL refuses an UPDATE whose subquery reads the same table.
    intent_ids = WorkIntent.where(scope_type: "job", scope_id: id)
      .where.not(id: WorkUnit.select(:work_intent_id))
      .pluck(:id)
    return if intent_ids.empty?

    WorkIntent.where(superseded_by_work_intent_id: intent_ids).update_all(superseded_by_work_intent_id: nil)
    WorkIntent.where(id: intent_ids).delete_all
  end

  def cancel_stale_work_intents_after_close
    WorkIntent
      .where(scope_type: "job", scope_id: id, state: %w[requested waiting])
      .find_each do |intent|
        next if intent.work_units.where(state: WorkIntents::TerminalUnitSync::ACTIVE_UNIT_STATES).exists?

        intent.cancel!
      end
  end

  def enqueue_deferred_visual_diff_work_after_implementation
    return if StateTransition.current_reason_key == "branch_divergence_recovery"

    transition_source = visual_diff_transition_source_workflow
    return if transition_source && !VisualDiffSubmission.visual_review_source_workflow?(transition_source)

    VisualDiffSubmission.enqueue_deferred_for_job(self)
  end

  def visual_diff_transition_source_workflow
    if visual_diff_transition_source_workflow_id.present?
      return Workflow.find_by(id: visual_diff_transition_source_workflow_id)
    end

    run_id = StateTransition.current_run_id
    return if run_id.blank?

    Run.includes(step: :workflow).find_by(id: run_id)&.workflow
  end

  def cancel_deferred_visual_diff_work_after_approval
    VisualDiffSubmission.cancel_obsolete_automatic_work!([ self ])
  end

  # An Epic lands as one unit, so moving a Job into or out of one changes the
  # landing-unit graph. JobDependency checks for unit cycles when a dependency
  # is saved; this checks the same graph when membership changes under
  # dependencies already stored (formal/SyrusModel/LandingUnitCycle.lean).
  def epic_change_closes_no_landing_unit_cycle
    graph = JobDependency::LandingUnitGraph.new(epic_overrides: { id => epic_id })
    node = epic_id.present? ? [ :epic, epic_id ] : [ :job, id ]
    return unless graph.cycle_through(node)

    target = epic_id.present? ? Epic.find_by(id: epic_id)&.slug : Epic.find_by(id: epic_id_in_database)&.slug
    if target
      errors.add(:epic, :landing_unit_cycle, epic: target)
    else
      errors.add(:epic, :landing_unit_cycle_unnamed)
    end
  end

  def generate_slug
    base = issue_title.to_s.parameterize.presence
    return unless base

    base = base.first(50)
    candidate = @lost_slug_insert_race ? suffixed_slug(base) : base
    # A taken base gets a random suffix, not the next free number. Recurring
    # Jobs (a coworker's daily journaling task, say) share one truncated base,
    # so numbering scanned every earlier slug -- 160+ queries per create --
    # and Jobs created at the same moment all chose the same "next free"
    # number and all but one failed on the unique index.
    while Job.where(slug: candidate).exists?
      candidate = suffixed_slug(base)
    end
    self[:slug] = candidate
  end

  def suffixed_slug(base)
    "#{base.first(43)}-#{SecureRandom.alphanumeric(6).downcase}"
  end

  SLUG_INSERT_ATTEMPTS = 3

  # The existence check in generate_slug cannot see a Job another process is
  # inserting at the same moment: two coworkers' same-named journaling tasks
  # fire in the same minute and both find the base slug free. The losing
  # insert is rolled back to its savepoint and created again with a
  # suffixed slug.
  def _create_record(*args, &block)
    attempts = 0
    begin
      self.class.transaction(requires_new: true) { super(*args, &block) }
    rescue ActiveRecord::RecordNotUnique => e
      attempts += 1
      raise unless attempts < SLUG_INSERT_ATTEMPTS && slug_taken_by_another_job?

      @lost_slug_insert_race = true
      retry
    end
  end

  # The adapter does not say which unique index was violated, so ask the
  # data: the violation was the slug race when another Job now holds the slug.
  def slug_taken_by_another_job?
    self[:slug].present? && self.class.unscoped.where(slug: self[:slug]).exists?
  end

  # These keep their `saved_change_to_*` names because that is what the
  # after_*_commit guards above read, but they deliberately do NOT consult
  # `saved_changes`: a callback earlier in the commit chain that writes or
  # reloads the record would disarm every guard behind it. See
  # RecordsStateTransitions#state_changed_in_transaction?.
  def saved_change_to_implemented?
    state_changed_in_transaction? && implemented?
  end

  def saved_change_to_closed?
    state_changed_in_transaction? && closed?
  end

  def saved_change_to_terminal_state?
    state_changed_in_transaction? && state.in?(TERMINAL_STATES)
  end

  def saved_change_to_closed_main_branch_repair?
    saved_change_to_closed? && main_branch_repair?
  end

  def saved_change_to_closed_urgent_job?
    saved_change_to_closed? && priority == "urgent"
  end

  def saved_change_to_closed_external_pr_to_close?
    saved_change_to_closed? && external_pr? && external_pr_number.present? &&
      !closure_reason.in?(%w[external_pr_merged external_pr_closed])
  end

  def saved_change_to_implemented_main_branch_repair?
    saved_change_to_implemented? && main_branch_repair?
  end

  def saved_change_to_approved?
    state_changed_in_transaction? && approved?
  end

  def ensure_main_branch_repair_after_close
    BaseBranchHealth.repair_job_closed(self)
  end

  def enqueue_urgent_job_closed
    UrgentJobClosedJob.perform_later(repository_id)
  end

  def enqueue_close_external_pr
    CloseExternalPrJob.perform_later(id)
  end

  PULL_REQUEST_IDENTITY_ATTRIBUTES = %i[
    pr_number pr_repository_id branch_name branch_deleted_at branch_deleted_sha
    pr_mergeable pr_mergeable_checked_at pr_checks_sha pr_checks_state
  ].freeze

  # NY52: the abandoned-work cleanup closed this Job's PR and deleted its
  # branch; a reopened Job starts from a fresh PR instead.
  def forget_pull_request_closed_by_cleanup
    return unless AbandonedJobCleanup.closed_pull_request?(self)

    PULL_REQUEST_IDENTITY_ATTRIBUTES.each { |attribute| self[attribute] = nil }
  end

  def restore_new_stack_parent_branch
    BranchCleanup::DeletionFence.ensure_present!(job: parent_job) if parent_job
  end

  def saved_change_to_closed_abandoned_work?
    saved_change_to_closed? && AbandonedJobCleanup.applicable?(self)
  end

  def enqueue_abandoned_work_cleanup
    AbandonedJobCleanupJob.set(wait: AbandonedJobCleanupJob::DELAY).perform_later(id)
  end

  def cancel_queued_retry_workflows_after_approval
    WorkUnits::WorkflowCancellation.cancel_queued_retry_workflows_for_job!(job: self, reason: "job_approved")
  end

  def poll_pr_checks_after_approval
    return if pr_number.blank?

    PollPullRequestJob.perform_later(id)
  end

  # Story 8 (docs/plans/complete/delivery-tracks-and-promotion.md): "B approves
  # locally -> Syrus opens/updates a PR to A." Fires on every transition
  # into `approved`, not just the first — `UpstreamExportDispatcher` is the
  # one that actually decides whether a new workflow is warranted (it's a
  # no-op once a PR link already exists), so this callback stays a cheap,
  # unconditional enqueue rather than trying to guess eligibility inline in
  # an AR callback.
  def dispatch_upstream_export_after_approval
    UpstreamExportDispatchJob.perform_later(id)
  end

  def promote_queued_chat_pending_actions
    ChatPendingAction.promote_queued_for_job!(self)
  end

  def auto_approve_main_branch_repair_after_implementation
    BaseBranchHealth.repair_job_implemented(self)
  end

  def notify_job_implemented
    return unless notify_job_implemented_on_transition

    NotificationService.create_for(
      user: user,
      kind: "job_implemented",
      job: self,
      pr_url: notification_pr_url,
      body: "Syrus opened PR ##{pr_number} for #{slug}: #{title.truncate(80)}"
    )
  end

  # kind doubles as the closure_reason for infrastructure_job? Jobs —
  # matches MAIN_GRADER_CLOSURE_REASON and the reason Steps::AutoClose
  # uses for its own close_with_reason! call.
  def mark_infrastructure_job_closed
    self.closure_reason = kind
    self.finished_at ||= Time.current
  end

  def notify_pr_merged
    return unless closure_reason.in?(%w[ pr_merged external_pr_merged ])

    NotificationService.create_for(
      user: user,
      kind: "pr_merged",
      job: self,
      pr_url: notification_pr_url,
      body: "#{slug} merged: #{title.truncate(80)}"
    )
  end

  def notification_pr_url
    App::Presentation.job_pr_url(self) || App::Presentation.external_pr_url(self)
  end

  def cancel_queued_chat_pending_actions
    ChatPendingAction.cancel_queued_for_job!(self)
  end

  def start_dependent_jobs_after_implementation
    return if branch_name.blank? || pr_number.blank?

    start_dependent_jobs_if_ready
  end

  def refresh_execution_ready_dependent_epics
    return if branch_name.blank? || head_sha.blank? || epic_id.blank?

    EpicDependency.where(depends_on_epic_id: epic_id).includes(:epic).find_each do |dependency|
      dependent = dependency.epic
      next unless dependent&.execution_dependencies_ready?

      dependent.refresh_auto_state!
      dependent.send(:unblock_child_jobs!) if dependent.in_progress?
    end
  end

  def start_dependent_jobs_after_approval
    start_dependent_jobs_if_ready
  end

  def start_dependent_jobs_after_successful_close
    start_dependent_jobs_if_ready
  end

  def closed_dependency_evidence_changed?
    closed? && (state_changed_in_transaction? || saved_change_to_landed_sha? || saved_change_to_closure_reason?)
  end

  def refresh_dependent_epics_after_close
    EpicDependency.where(depends_on_job_id: id).includes(:epic).find_each do |dependency|
      dependency.epic&.refresh_auto_state!
    end
  end

  def start_dependent_jobs_if_ready
    dependents.open_threads.find_each do |dependent|
      dependent.start_pending_workflows_if_dependencies_satisfied!
    end
  end

  def epic_internal_dependency?
    return false if epic_id.blank?

    dependencies.includes(:depends_on_job).any? do |dependency|
      dependency.depends_on_job&.epic_id == epic_id
    end
  end

  def broadcast_app_job_created
    broadcast_app_job_event("created")
  end

  def broadcast_app_job_updated
    broadcast_app_job_event("updated")
  end

  # A UI hint, sent after commit from Job, Workflow, Step and Run saves. The
  # status query behind it reads a lot of rows, and when it raised (MySQL
  # "Out of sort memory") the exception escaped into whatever saved the
  # record -- production grader Runs failed after their own state change had
  # already committed. Like AppEvents' unsequenced fallback, the broadcast is
  # dropped, never the work.
  def broadcast_app_chat_job_status_updates
    App::JobRollupBroadcasts.chat_status(self)
  end
  public :broadcast_app_chat_job_status_updates

  def deliver_app_chat_job_status_updates
    ChatSession.where(id: chat_session_ids_for_status_updates).find_each do |chat_session|
      chat_session.broadcast_app_job_status_update(id)
    end
  rescue ActiveRecord::ActiveRecordError => e
    Rails.logger.warn("[Job] dropped chat status broadcast for #{slug}: #{e.class}: #{e.message.to_s.truncate(200)}")
  end
  public :deliver_app_chat_job_status_updates

  def broadcast_app_job_event(action)
    return unless user

    App::JobRollupBroadcasts.job_updated(self, changed: [ "job.#{action}", *previous_changes.keys.map(&:to_s) ].uniq)
  end

  def chat_session_ids_for_status_updates
    session_ids = ChatProposal.confirmed.where(job: self).distinct.pluck(:chat_session_id)
    session_ids << linked_chat_id if linked_chat_id.present?
    session_ids << discussion_chat&.id
    session_ids.compact.uniq
  end

  # chat_session_ids_for_status_updates for many Jobs, in three queries
  # whatever their number: {job_id => [chat_session_id, ...]}.
  def self.chat_session_ids_for_status_updates(jobs)
    jobs = Array(jobs)
    session_ids = jobs.to_h { |job| [ job.id, [] ] }
    ChatProposal.confirmed.where(job_id: session_ids.keys).distinct.pluck(:job_id, :chat_session_id).each do |job_id, chat_session_id|
      session_ids[job_id] << chat_session_id
    end
    jobs.each { |job| session_ids[job.id] << job.linked_chat_id if job.linked_chat_id.present? }
    discussion_chat_ids_by_job_id(session_ids.keys).each { |job_id, chat_session_id| session_ids[job_id] << chat_session_id }
    session_ids.transform_values { |ids| ids.compact.uniq }
  end

  # Job#discussion_chat's id for many Jobs: the earliest attachment to an
  # active chat.
  def self.discussion_chat_ids_by_job_id(job_ids)
    ChatAttachment
      .joins(:chat_session)
      .merge(ChatSession.active)
      .where(attachable_type: polymorphic_name, attachable_id: job_ids)
      .order(:attached_at, :id)
      .pluck(:attachable_id, :chat_session_id)
      .each_with_object({}) { |(job_id, chat_session_id), first| first[job_id] ||= chat_session_id }
  end

  public

  def planned_execution_requirement
    PlannedExecutionRequirement.from_stored_record(self)
  end

  def planned_execution_json
    planned_execution_requirement.as_json
  end

  def ensure_planned_execution_requirements!
    requirement = PlannedExecutionPlanner.for_job(self)
    requirement.assign_to(self)
    return requirement unless persisted? && planned_execution_changed?

    save!
    requirement
  end

  def planned_execution_changed?
    (changed & %w[
      planned_execution_project_label
      planned_execution_target_label
      planned_execution_capabilities
      planned_execution_source
    ]).any?
  end

  private

  # Issue Jobs auto-instantiate Workflows::Initial on create. The
  # workflow lays out the implement → summarize → test_plan → pr_open chain;
  # WorkUnits::Launcher.start! creates the first Run. RunJob still
  # auto-enqueues via Run's after_create_commit, so background work
  # waits for the surrounding transaction to commit. Same
  # observable behavior as the v0 single-Run flow, but each
  # phase is now its own attemptable step.
  def create_initial_run
    ensure_planned_execution_requirements!

    workflow = WorkUnits::Launcher.instantiate(
      kind: initial_work_kind,
      job: self,
      artifacts: skill_launch? ? skill_workflow_artifacts : nil,
      agent_provider: job_provider_setting_default? ? nil : workflow_agent_provider,
      model: model,
      effort_level: effort_level
    )
    prompt = if direct? && !skill_launch? && !investigation_launch?
      Prompts::DirectJob.new(
        prompt: issue_body.to_s,
        epic: epic,
        job: self,
        user: user,
        repository_ids: [ repository_id ]
      ).to_s
    end
    WorkUnits::Launcher.start!(workflow, prompt: prompt)
  end

  # Auto-create the Job's first workflow when the Job reaches :queued
  # (via advance_after_triage or release_epic_block). Both issue and
  # direct Jobs use this contract — once filed and not blocked by an
  # epic or dependency, a direct Job starts on its own. Cron Jobs are
  # excluded; PollScheduledTasksJob seeds them with a pre-rendered
  # prompt at fire time.
  def create_initial_run_if_needed
    return if backlog?

    create_initial_run_unless_started
  end

  def create_initial_run_after_backlog_release
    self.releasing_from_backlog = true
    create_initial_run_unless_started
  ensure
    self.releasing_from_backlog = false
  end

  def create_initial_run_unless_started
    return if cron?
    return if infrastructure_job?
    return if current_attempt_workflows.where.not(state: "cancelled").exists?
    return if WorkUnits::Ownership.active_for_job_kind?(self, initial_work_kind)

    create_initial_run
  rescue WorkUnits::Launcher::LockConflict => e
    return if e.lock_key == "job:#{id}:#{initial_work_kind}"

    raise
  end

  # The workflows of the Job's current attempt. A reset discards every earlier
  # attempt, failed ones included -- a failed Workflow cannot be cancelled, so
  # counting it would make the reset's fresh start find the Job "already
  # started", leave it queued with nothing to run, and let the reconciler put
  # it back to failed. The reset's own transition row is written before its
  # after-callbacks run, so it bounds the attempt here and for a reset that
  # waits behind an Epic block first.
  def current_attempt_workflows
    reset_at = StateTransition.where(subject_type: Job.polymorphic_name, subject_id: id, event_name: "reset_from_scratch")
      .maximum(:created_at)
    reset_at ? workflows.where(created_at: reset_at..) : workflows
  end

  def initial_work_kind
    if skill_launch?
      "skill"
    elsif investigation_launch?
      "investigation"
    elsif main_branch_repair?
      "main_branch_repair"
    else
      "initial"
    end
  end

  def defer_stale_closed_epic_assignment
    return unless new_record? || will_save_change_to_epic_id?

    closed_epic = epic || (Epic.find_by(id: epic_id) if epic_id.present?)
    return unless closed_epic&.done?
    return if closed_epic_reopenable?(closed_epic)

    @stale_closed_epic_assignment_id = closed_epic.id
    self.epic = nil
  end

  def stale_closed_epic_assignment?
    @stale_closed_epic_assignment_id.present?
  end

  def reopen_recent_closed_epic
    return unless epic&.done?
    return unless closed_epic_reopenable?(epic)

    epic.in_progress!
    log_epic_auto_reopen(epic)
  end

  def log_epic_auto_reopen(closed_epic)
    message = "Epic #{closed_epic.slug} auto-reopened for #{slug}."
    Rails.logger.info("[EpicAssignment] #{message}")

    planning_chat_for(closed_epic)&.messages&.create!(
      role: "system",
      content: { "text" => message }
    )
  end

  def suggest_stale_closed_epic_assignment
    closed_epic = user.epics.find_by(id: @stale_closed_epic_assignment_id)
    @stale_closed_epic_assignment_id = nil
    return unless closed_epic

    chat = planning_chat_for_pending_action(closed_epic)
    text = "This new issue resembles closed #{closed_epic.slug}; reopen and attach?"
    chat.messages.create!(role: "system", content: { "text" => text })
    chat.pending_actions.create!(
      action: "reopen_epic_and_attach_job",
      repository: repository,
      user: user,
      requested_by: "agent",
      payload: {
        "confidence" => "low",
        "epic_id" => closed_epic.id,
        "job_id" => id
      }
    )
  end

  def planning_chat_for(closed_epic)
    user.chat_sessions
      .joins(:chat_attachments, messages: :bookmarks)
      .where(chat_attachments: { attachable_type: "Epic", attachable_id: closed_epic.id })
      .where(chat_bookmarks: { kind: "epic_origin" })
      .order("chat_bookmarks.created_at ASC", "chat_sessions.created_at ASC", "chat_sessions.id ASC")
      .first ||
      user.chat_sessions
        .joins(:chat_attachments)
        .where(chat_attachments: { attachable_type: "Epic", attachable_id: closed_epic.id })
        .order(created_at: :asc, id: :asc)
        .first
  end

  def create_planning_chat_for(closed_epic)
    user.chat_sessions.create!(
      repository: repository,
      title: "Planning #{closed_epic.slug}"
    ).tap do |chat|
      chat.chat_attachments.find_or_create_by!(attachable: closed_epic)
    end
  end

  def planning_chat_for_pending_action(closed_epic)
    chat = planning_chat_for(closed_epic)
    if chat && chat.repository_id.nil?
      chat.chat_attachments.find_or_create_by!(attachable: repository)
      chat.association(:attached_repositories).reset
    end

    return chat if chat&.repository_id == repository_id

    create_planning_chat_for(closed_epic)
  end

  def seed_parsed_dependencies
    return unless issue?

    text = issue_body.to_s
    return if text.blank?

    JobDependencyParser.parse(text: text, default_repository: repository).each do |reference|
      referenced_repository = user.repositories.find_by(owner: reference.owner, name: reference.repo)
      depends_on_job = referenced_repository&.jobs&.where(issue_number: reference.number)&.order(:created_at)&.last

      if depends_on_job
        dependencies.find_or_create_by!(depends_on_job: depends_on_job) do |dependency|
          dependency.source = "parsed"
        end
      else
        # Target Job doesn't exist yet. Persist a pending row; when the
        # referenced issue is later ingested as a Job, the after_create
        # hook on that Job (resolve_pending_dependencies_targeting_self)
        # promotes this row to a resolved dependency.
        dependencies.find_or_create_by!(
          unresolved_owner: reference.owner,
          unresolved_repo: reference.repo,
          unresolved_number: reference.number
        ) do |dependency|
          dependency.source = "parsed"
        end
        Rails.logger.info(
          "[JobDependency] #{slug}: Depends-on: " \
          "#{reference.owner}/#{reference.repo}##{reference.number} — " \
          "no Syrus Job exists yet; recorded as pending"
        )
      end
    end
  end

  # After this Job is created, look for any existing pending dependencies
  # whose unresolved reference points at this Job's (owner, repo,
  # issue_number) triple and promote them to resolved rows. This is the
  # "deferred resolution" half of the fix for bulk-ingest order problems:
  # a Job filed earlier with `Depends-on: #this_issue` gets its
  # placeholder row converted to a real dependency now that the target
  # Job exists.
  def resolve_pending_dependencies_targeting_self
    return unless issue? && issue_number.present?

    candidates = JobDependency.pending.where(
      unresolved_owner: repository.owner,
      unresolved_repo: repository.name,
      unresolved_number: issue_number
    )

    candidates.find_each do |dependency|
      # Only resolve for dependents owned by the same user as this Job
      # (matches the user.repositories scope used when seeding).
      next unless dependency.job.user_id == user_id

      JobDependency.transaction(requires_new: true) do
        dependency.resolve!(depends_on_job: self)
        validate_resolved_parsed_epic_child_dependency!(dependency)
      end
      Rails.logger.info(
        "[JobDependency] resolved pending dep on #{::App::Presentation.job_slug(dependency.job_id)}: " \
        "Depends-on: #{repository.owner}/#{repository.name}##{issue_number} -> #{slug}"
      )
    rescue ActiveRecord::RecordInvalid => e
      quarantine_pending_dependency_dependent!(dependency, e)
      Rails.logger.warn(
        "[JobDependency] failed to resolve pending dep on #{::App::Presentation.job_slug(dependency.job_id)}: #{e.message}"
      )
    end
  end

  def validate_resolved_parsed_epic_child_dependency!(dependency)
    dependent = dependency.job
    return unless dependency.parsed?
    return unless dependent&.issue? && dependent.epic_id.present?
    return unless dependent.epic.jobs.where.not(id: dependent.id).exists?
    return if dependent.dependencies.joins(:depends_on_job).where(jobs: { epic_id: dependent.epic_id }).exists?
    return if JobDependency.joins(:job).where(depends_on_job_id: dependent.id, jobs: { epic_id: dependent.epic_id }).exists?

    dependent.errors.add(
      :base,
      "GitHub-ingested Epic children must form one linear dependency chain. " \
      "The resolved Depends-on reference does not point at another child issue in this Epic."
    )
    raise ActiveRecord::RecordInvalid, dependent
  end

  def quarantine_pending_dependency_dependent!(dependency, error)
    dependent = dependency.job
    return unless dependent&.issue? && dependent.issue_number.present?

    dependent.repository.record_poll_issue_error!(
      issue_number: dependent.issue_number,
      issue_title: dependent.issue_title,
      error: error
    )

    return unless dependency.parsed?
    return if dependent.runs.where(state: %w[running succeeded failed]).exists?

    dependent.destroy!
  end

  def log_dependency_override!(user)
    run = current_run
    return unless run

    JobLog.append!(
      run: run,
      chunk: "dependencies: #{user.email_address} overrode unsatisfied dependencies",
      kind: "system"
    )
  end

  def default_owner_user
    # owner_user_id is the durable assignee that owner-scoped dashboard
    # views (notably the inbox) filter on. Non-Epic jobs (issue/cron/direct)
    # had no code populating it, so they were created with a NULL owner and
    # silently dropped out of those views. Default it from the creating user.
    #
    # Epic children inherit owner from the parent epic when the epic is
    # already claimed, so jobs added later (standalone proposals, reconciliation
    # jobs) appear under the right owner scope without waiting for a claim
    # cascade. When the epic is unclaimed (owner_user_id nil), the job stays
    # unowned — it will be cascaded when the epic is eventually claimed via
    # Epic#assign_owner!.
    if epic_id.present?
      self.owner_user_id ||= epic&.owner_user_id
      return
    end

    self.owner_user_id ||= user_id
  end

  def default_agent_provider
    effective_user = owner_user || user
    self.agent_provider ||= effective_user&.agent_provider
  end

  # Unlike #bot_authored_pull_request? (a preference that holds even without
  # a live App credential for infrastructure/system-kind Jobs), this must
  # reflect which identity actually ends up authoring the PR: "app" only
  # when a bot credential is both preferred AND actually usable right now,
  # "pat" whenever GithubClient.for_authorship would fall through to a PAT
  # instead (including an infrastructure Job whose App installation is
  # currently inactive).
  def default_credential_mode
    self.credential_mode = (bot_authored_pull_request? && repository&.app_credential_active?) ? "app" : "pat"
  end

  def default_lifecycle_metadata
    self.validity ||= "valid"
    self.triaging_reason ||= "classifier_pending"
    self.invalidation_evidence ||= []
    self.approval_evidence ||= {}
    self.pending_epic_reference ||= {}
  end

  def assign_approval_metadata(*args)
    options = args.last.is_a?(Hash) ? args.last : {}
    self.approved_at = options[:at] || Time.current
    self.approved_via = options.fetch(:via)
    self.approved_by_user = options[:by_user]
    self.approval_evidence = options[:evidence].presence || {}
    self.approval_withdrawn_at = nil
    self.landing_failure_reason = nil
  end

  def clear_approval_metadata
    if approved_at.present? || approved_via.present? || approved_by_user_id.present? || approval_evidence.present? || approved?
      self.approval_withdrawn_at ||= Time.current
    end
    self.approved_at = nil
    self.approved_via = nil
    self.approved_by_user = nil
    self.approval_evidence = {}
  end

  def clear_runaway_protection
    self.runaway_protection = nil
    self.runaway_protection_at = nil
  end

  def epic_belongs_to_same_user_and_repository
    return unless epic

    errors.add(:epic, :same_user_required) if epic.user_id != user_id
    # Allow: direct repo match, OR fork-to-upstream (job's repo is a fork whose
    # upstream is the epic's repo).
    same_repo = epic.repository_id == repository_id
    fork_to_upstream = repository && repository.upstream_repository_id == epic.repository_id
    errors.add(:epic, :same_repository_or_upstream_required) unless same_repo || fork_to_upstream
  end

  # Guards against a multi-owner Epic: all current + incoming open children
  # must share one effective owner (owner_user_id.presence || user_id). An
  # Epic with no open children yet imposes no constraint -- there's nothing
  # to conflict with -- so a still-unclaimed Epic can freely take its first
  # children regardless of who created them. This is enforced here (rather
  # than in each call site -- the assign_job_to_epic MCP tool, epic-related
  # controllers, chat proposal materialization) so it can't be bypassed by a
  # new entry point. The claim cascade intentionally uses `update_all` to
  # correct unowned legacy children; reassignment uses the execution ownership
  # service so callbacks and unstarted attempt rebinding still run.
  def epic_children_share_one_effective_owner
    return unless epic

    # "Open" here deliberately matches LandingBundleAssembler::Scopes::Epic's
    # open-children query (state != "closed"), not the TERMINAL_STATES-based
    # open_threads/open? used elsewhere on Job -- this validation exists
    # specifically to keep that scope's landing bundle single-owner.
    conflicting = epic.jobs
      .where.not(state: "closed")
      .where.not(id: id)
      .find { |sibling| sibling.effective_owner_id != effective_owner_id }
    return unless conflicting

    errors.add(:epic, :different_owner_open_child, job: conflicting.slug)
  end

  def set_target_repository_from_epic
    return unless epic
    return unless repository

    # Per docs/plans/complete/delivery-tracks-and-promotion.md's "Current
    # Implementation Debt": new work should stop routing Jobs into
    # fork-review mode once a repository has opted into the upstream-export
    # workflow. Leave `in_fork_review_mode?`/`ForkReviewApprover`/
    # `PollForkReviewPrJob` untouched for repositories/Jobs already using
    # them — this only changes what happens for a *new* Job's
    # `target_repository_id` assignment.
    return if DeliveryPolicy.for(repository: repository).upstream_export_enabled?

    if repository.upstream_repository_id == epic.repository_id
      self.target_repository_id = epic.repository_id
    end
  end

  def sync_epic_title
    if epic
      self.epic_title = epic.title
    elsif epic_id.present?
      self.epic_title = Epic.where(id: epic_id).pick(:title)
    else
      self.epic_title = nil
    end
  end

  def refresh_epic_auto_state
    epic&.refresh_auto_state!
  end

  def lock_epic_for_rollup!
    epic_ids = [ epic_id ]
    epic_ids << parent_job.epic_id if will_save_change_to_parent_job_id? && parent_job
    Epic.lock.where(id: epic_ids.compact.uniq).order(:id).to_a
  end

  # Kinds declared issueless (cron fires, direct prompts, infrastructure
  # Jobs, and plugin-contributed kinds) have no GitHub issue behind them.
  def issue_number_blank_for_issueless_kind
    return if issue_number.blank?
    return unless Job::Kind.issueless?(kind)

    errors.add(:issue_number, :blank_for_issueless_kind, kind: kind)
  end

  def skill_name_requires_direct_or_cron_kind
    errors.add(:skill_name, :requires_direct_or_cron) unless direct? || cron?
  end

  def branch_name_is_valid
    errors.add(:branch_name, :invalid_branch_name) unless GitBranchName.valid?(branch_name)
  end

  def definition_is_editable
    return unless persisted?
    return unless will_save_change_to_issue_title? || will_save_change_to_issue_body?
    # Definition writes and execution starts serialize on the Job row. This
    # makes the execution-evidence check below part of the same atomic decision
    # as persistence, including for callers that bypass JobDefinitionUpdater.
    Job.where(id: id).lock(true).pick(:id)
    return if definition_editable?

    errors.add(:base, definition_immutability_message)
  end

  def investigation_requires_investigable_kind
    return if Job::Kind.investigable?(kind)

    errors.add(:investigation, :requires_investigable_kind)
  end

  def investigation_excludes_skill_name
    errors.add(:investigation, :incompatible_with_skill_name)
  end

  def investigation_excludes_epic
    errors.add(:base, INVESTIGATION_EPIC_ERROR)
  end

  def main_grader_excludes_epic
    errors.add(:base, MAIN_GRADER_EPIC_ERROR)
  end

  def external_pr_starts_implemented
    errors.add(:state, :external_pr_must_be_implemented) unless implemented?
  end

  def saved_change_to_stack_parent_resolved_terminal?
    state_changed_in_transaction? && closed? && closure_reason.in?(%w[ pr_merged not_needed ])
  end

  def saved_change_to_successful_closed_dependency?
    state_changed_in_transaction? && closed? && SUCCESSFUL_CLOSURE_REASONS.include?(closure_reason)
  end

  def saved_change_needs_landing_queue_processor?
    return true if state_changed_in_transaction? && approved?
    return true if state_changed_in_transaction? && closed? && closure_reason.in?(%w[ pr_merged not_needed ])
    return true if saved_change_to_priority? && priority == "urgent" && (approved? || landing?)

    false
  end

  def clear_landing_failure_code_without_reason
    self.landing_failure_code = nil if landing_failure_reason.blank?
  end

  def enqueue_landing_queue_processor
    LandingQueueProcessorJob.perform_later
  end

  def publish_goal_implemented_event
    publish_goal_work_event!("job_implemented", "Job implemented", "#{slug} reached implemented.")
  end

  def publish_goal_approved_event
    publish_goal_work_event!("job_approved", "Job approved", "#{slug} was approved.")
  end

  def publish_goal_closed_event
    publish_goal_work_event!("job_closed", "Job closed", "#{slug} closed with #{closure_reason.presence || 'no closure reason'}.")
  end

  def publish_goal_work_event!(kind, subject, summary)
    return unless chat_goal&.active?

    ChatGoalWakeup.publish_work_event!(
      goal: chat_goal,
      kind: kind,
      subject: subject,
      summary: summary,
      repository: repository,
      job: self,
      work_state: {
        "job_id" => id,
        "job_slug" => slug,
        "state" => state,
        "pr_number" => pr_number,
        "closure_reason" => closure_reason
      }.compact,
      dedupe_key: "goal:#{chat_goal_id}:job:#{id}:#{kind}:#{updated_at.to_i}"
    )
  end

  def rebase_stack_children_after_successful_parent_close
    StackRebaseCoordinator.parent_merged(self)
  end
end
