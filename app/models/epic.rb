class Epic < ApplicationRecord
  include AASM
  include TracksCommittedColumns
  include AutoApproveModes
  include HasProposer

  # Raised by #start_implementing! when the Epic cannot move to
  # :in_progress (already running/finished, claimed by someone else,
  # or the actor is a product owner). Carries an operator-facing message.
  class NotStartable < StandardError; end

  BOARD_STATES = %w[ backlog ready in_progress done ].freeze
  ARCHIVED_STATE = "archived"
  STATES = (BOARD_STATES + [ ARCHIVED_STATE ]).freeze
  NON_TERMINAL_STATES = %w[ backlog ready in_progress ].freeze
  MERGED_JOB_CLOSURE_REASONS = %w[ pr_merged external_pr_merged ].freeze
  SUCCESSFUL_JOB_CLOSURE_REASONS = (MERGED_JOB_CLOSURE_REASONS + %w[ not_needed ]).freeze
  # See Repository::EPIC_DEPENDENCY_POLICIES for why this stays a policy list
  # despite the single current value.
  EPIC_DEPENDENCY_POLICIES = %w[ linear ].freeze
  ORIGINS = %w[ operator github_issue linear_issue ].freeze

  # Mirrors Job::SEARCH_TEXT_COLUMNS / Job.search's MySQL FULLTEXT vs.
  # cross-DB LIKE fallback (see AddSearchFulltextIndexToEpics).
  SEARCH_TEXT_COLUMNS = %w[title description].freeze

  attr_readonly :number
  attribute :epic_dependency_policy, :string, default: "linear"
  attribute :origin, :string, default: "operator"

  belongs_to :user
  belongs_to :chat_goal, optional: true
  belongs_to :owner, class_name: "User", optional: true, inverse_of: :owned_epics
  belongs_to :repository
  belongs_to :owner_user, class_name: "User", optional: true, inverse_of: :dashboard_owned_epics
  has_many :jobs, dependent: :nullify
  has_many :chat_proposals, dependent: :nullify
  has_many :versions, class_name: "EpicVersion", dependent: :destroy, inverse_of: :epic
  has_many :dependencies,
           class_name: "EpicDependency",
           dependent: :destroy,
           inverse_of: :epic
  has_many :depends_on_epics, through: :dependencies, source: :depends_on_epic
  has_many :dependent_links,
           class_name: "EpicDependency",
           foreign_key: :depends_on_epic_id,
           dependent: :destroy,
           inverse_of: :depends_on_epic
  has_many :dependent_epics, through: :dependent_links, source: :epic
  has_many :rollback_jobs, class_name: "Job", foreign_key: :rollback_epic_id,
           dependent: :restrict_with_error, inverse_of: :rollback_epic

  def unlanded_by
    rollback_jobs.closed.find_by(closure_reason: Job::SUCCESSFUL_CLOSURE_REASONS)
  end

  def unland_lock_record
    self
  end

  validates :number, presence: true, numericality: { only_integer: true, greater_than: 0 }, uniqueness: true
  validates :title, presence: true
  validates :state, presence: true, inclusion: { in: STATES }
  validates :epic_dependency_policy, presence: true, inclusion: { in: EPIC_DEPENDENCY_POLICIES }
  validates :origin, presence: true, inclusion: { in: ORIGINS }
  validate :user_is_repository_member

  after_initialize :default_pending_epic_dependency_refs
  before_validation :assign_number, on: :create
  before_create :generate_slug
  after_create :resolve_pending_child_jobs
  after_create :seed_parsed_epic_dependencies
  after_create :resolve_pending_epic_dependencies_targeting_self
  after_create_commit :broadcast_app_epic_created
  after_create_commit :publish_epic_created_event
  after_commit :invalidate_dashboard_counts
  after_update_commit :sync_job_epic_titles, if: :saved_change_to_title?
  after_update_commit :record_version, if: :title_or_description_changed?
  # One declaration for both -- see Job: Rails keeps only the last commit
  # callback registered under a method name.
  after_commit :publish_epic_upserted_event, on: %i[create update]
  after_update_commit :broadcast_app_epic_updated
  after_update_commit :refresh_dependent_epic_auto_states, if: :saved_change_to_state?
  after_update_commit :start_dependent_jobs_after_satisfaction, if: :saved_change_to_state?
  after_update_commit :publish_goal_boundary_event, if: :saved_change_to_goal_boundary?
  before_destroy :clear_job_epic_titles

  scope :non_terminal, -> { where(state: NON_TERMINAL_STATES) }
  scope :claimed, -> { where("owner_id IS NOT NULL OR owner_user_id IS NOT NULL") }
  scope :unclaimed, -> { where(owner_id: nil, owner_user_id: nil) }
  scope :owned_by, ->(user) { where("owner_id = :user_id OR owner_user_id = :user_id", user_id: user&.id) }
  scope :other_owned_by, ->(user) {
    where("(owner_id IS NOT NULL AND owner_id != :user_id) OR (owner_user_id IS NOT NULL AND owner_user_id != :user_id)", user_id: user&.id)
  }
  # Epics visible to a user: any epic on a repository they're a member of
  # (directly or via a Team grant), plus epics on upstream repositories of
  # any such repository.
  scope :accessible_to, ->(user) {
    member_repo_ids = Repository.accessible_repository_ids_for(user)
    upstream_ids = Repository.where(id: member_repo_ids).where.not(upstream_repository_id: nil).select(:upstream_repository_id)
    where(repository_id: member_repo_ids).or(where(repository_id: upstream_ids))
  }

  def self.search(query)
    query = query.to_s.strip
    return all if query.blank?

    like = "%#{sanitize_sql_like(query)}%"

    if connection.adapter_name.downcase.include?("mysql")
      where("MATCH(#{SEARCH_TEXT_COLUMNS.join(', ')}) AGAINST (?)", query)
    else
      conditions = SEARCH_TEXT_COLUMNS.map { |column| "#{column} LIKE ? ESCAPE #{like_escape_sql}" }
      where(conditions.join(" OR "), *([ like ] * conditions.size))
    end
  end

  aasm column: :state, whiny_transitions: false do
    state :backlog, initial: true
    state :ready, :in_progress, :done, :archived

    event :auto_ready do
      transitions from: :backlog, to: :ready, guards: [ :ready_to_start?, :actor_can_advance? ]
    end

    event :move_to_backlog do
      transitions from: :ready, to: :backlog
    end

    event :start do
      transitions from: %i[backlog ready], to: :in_progress, guard: :actor_can_advance?, after: ->(actor: nil, user: nil) {
        self.state = "in_progress"
        claim!(actor || user || self.user, force: true) unless claimed?
        unblock_child_jobs!
      }
    end

    event :unstart do
      transitions from: :in_progress, to: :ready, after: -> {
        self.state = "ready"
        restore_child_epic_blocks!
      }
    end

    event :auto_complete do
      transitions from: :in_progress, to: :done, guards: [ :complete?, :actor_can_advance? ], after: -> {
        stamp_done_at
        notify_epic_completed
        close_tracking_issue_later
      }
    end

    event :archive do
      transitions from: %i[backlog ready in_progress done], to: :archived, after: -> {
        self.state = "archived"
        self.archived_at = Time.current
        close_child_jobs_on_archive!
      }
    end
  end

  def slug
    App::Presentation.epic_slug(self)
  end

  def epic_marker_rejection(marker_origin:, marker_user:)
    return "Epic ##{number} belongs to another user" unless user_id == marker_user.id
    return if origin == marker_origin
    return "Epic ##{number} cannot be matched because the marker source was not recorded" if marker_origin.blank?

    "Epic ##{number} was not created from a #{marker_origin.humanize.downcase}"
  end

  alias_method :display_number, :slug

  # The tracking issue's number, or nil when this Epic has no GitHub issue --
  # one created through `syrus epic create` rather than from an issue marker.
  def github_issue_number
    github_issue_url.to_s[%r{/issues/(\d+)\z}, 1]&.to_i
  end

  # A finished Epic's tracking issue used to stay open and labeled forever,
  # which left it in the poller's open-issue listing. That is harmless only
  # while its marker still parses; when the marker contract changed, those
  # stale issues fell through to ordinary ingestion and each became a work Job
  # on an Epic whose children had already shipped. Closing the issue takes it
  # out of the listing entirely, so it cannot be re-ingested however the
  # marker format evolves later.
  #
  # Enqueued rather than called inline: this is an HTTP round trip hanging off
  # a state transition, and a GitHub hiccup must not fail the completion.
  def close_tracking_issue_later
    return if github_issue_number.nil?

    CloseEpicTrackingIssueJob.perform_later(id)
  end

  def notify_epic_completed
    jobs.includes(:owner_user, :user).map { |job| job.owner_user || job.user }.uniq.each do |owner|
      NotificationService.create_for(
        user: owner,
        kind: "epic_completed",
        repository: repository,
        body: "Epic \"#{title}\" completed"
      )
    end
  end

  def claimed?
    owner_id.present? || owner_user_id.present?
  end

  def claimable?
    backlog? || ready?
  end

  def claimed_by?(claimant)
    claimant_id = claimant&.id
    owner_id == claimant_id || owner_user_id == claimant_id
  end

  def claim!(claimant, force: false)
    raise ArgumentError, "claimant is required" unless claimant
    raise ArgumentError, "Epic cannot be claimed from #{state}" unless claimable? || force
    raise ArgumentError, "Epic is already claimed" if claimed? && !claimed_by?(claimant) && !force

    assign_owner!(claimant)
  end

  def unclaim!(claimant: nil, force: false)
    raise ArgumentError, "Epic cannot be unclaimed from #{state}" unless claimable? || force
    raise ArgumentError, "Epic is claimed by another user" if claimant && !claimed_by?(claimant) && !force

    transaction do
      update!(owner: nil, owner_user: nil, claimed_at: nil)
    end
  end

  def reassign!(new_owner, actor: nil)
    raise ArgumentError, "owner is required" unless new_owner
    raise ArgumentError, "Epic cannot be reassigned from #{state}" unless claimable? || in_progress?

    assign_owner!(new_owner)
  end

  def releases_jobs_for_execution?
    releasing_jobs_for_execution? || ((in_progress? || done?) && execution_dependencies_ready?)
  end

  # Epics releasing their child Jobs on this thread, by id. Releasing a child
  # saves it, and its save refreshes its Epic -- loaded through the child's
  # own association, so a different instance -- which released every child
  # again from the start. An instance flag never saw the outer pass: starting
  # a five-Job Epic released the children fifteen times and re-offered each a
  # start, so confirming one took half a minute.
  RELEASING_EPIC_IDS = :syrus_epic_ids_releasing_child_jobs

  def self.releasing_child_job_ids
    ActiveSupport::IsolatedExecutionState[RELEASING_EPIC_IDS] ||= Set.new
  end

  def releasing_jobs_for_execution?
    id.present? && Epic.releasing_child_job_ids.include?(id)
  end

  def sync_job_epic_titles
    jobs.update_all(epic_title: title)
  end

  def title_or_description_changed?
    saved_change_to_title? || saved_change_to_description?
  end

  def saved_change_to_goal_boundary?
    saved_change_to_state? && (done? || archived?)
  end

  def publish_goal_boundary_event
    return unless chat_goal&.active?

    kind = done? ? "epic_completed" : "epic_blocked"
    ChatGoalWakeup.publish_work_event!(
      goal: chat_goal,
      kind: kind,
      subject: done? ? "Epic completed" : "Epic blocked",
      summary: done? ? "#{slug} completed." : "#{slug} was archived before completion.",
      repository: repository,
      epic: self,
      work_state: {
        "epic_id" => id,
        "epic_slug" => slug,
        "state" => state,
        "done_at" => done_at&.iso8601
      }.compact,
      dedupe_key: "goal:#{chat_goal_id}:epic:#{id}:#{kind}:#{updated_at.to_i}"
    )
  end

  def record_version
    title_change = saved_change_to_title
    description_change = saved_change_to_description

    versions.create!(
      user: Current.user,
      title_before: title_change&.first,
      title_after: title_change&.last,
      description_before: description_change&.first,
      description_after: description_change&.last
    )
  end

  def clear_job_epic_titles
    jobs.update_all(epic_title: nil)
  end

  def ready_to_start?
    jobs.exists? && execution_dependencies_ready? && child_jobs_confirmed?
  end

  def actor_can_advance?(actor: nil, user: nil)
    !epic_advancement_actor(actor || user)&.product_owner?
  end

  def work_jobs
    jobs
  end

  def complete?
    child_jobs = work_jobs.reload
    child_jobs.any? && child_jobs.all? { |job| job.closed? && SUCCESSFUL_JOB_CLOSURE_REASONS.include?(job.normalized_closure_reason) }
  end

  # Landing is not a real Epic state (it's a Job-level AASM state), but it is
  # surfaced as an apparent Epic status: while any child Job is landing, the
  # Epic is effectively landing too, even though it's usually all of them.
  def landing?(jobs: work_jobs.reload)
    jobs.any?(&:landing?)
  end

  # "Stuck" means the Epic is in progress but its children have all wound
  # down without landing — nothing is running and the Epic can't complete.
  # Historical jobless in-progress Epics are awaiting children, not stuck.
  def stuck?
    child_jobs = work_jobs.reload
    in_progress? &&
      child_jobs.any? &&
      child_jobs.none?(&:open?) &&
      !child_jobs.all? { |job| job.closed? && SUCCESSFUL_JOB_CLOSURE_REASONS.include?(job.normalized_closure_reason) }
  end

  def all_jobs_closed?
    child_jobs = work_jobs.reload
    child_jobs.any? && child_jobs.all?(&:closed?)
  end

  def all_jobs_approved?
    jobs.where.not(state: "closed").where.not(state: "approved").none?
  end

  def fully_approved?
    child_jobs = work_jobs.reload
    child_jobs.any? && child_jobs.all? { |j| j.approved? || j.landing? || j.closed? }
  end

  def fully_materialized_for_stack_rebase?
    child_jobs = work_jobs.reload
    child_jobs.any? && child_jobs.all? do |job|
      job.closed? ||
        ((job.implemented? || job.approved? || job.landing?) &&
          job.branch_name.present? &&
          (job.pr_number.present? || job.external_pr_number.present?))
    end
  end

  def resolved_epic_dependency_policy
    return nil unless repository

    epic_dependency_policy
  end

  def refresh_auto_state!
    if backlog? && may_auto_ready?
      auto_ready!
    elsif in_progress?
      released = release_child_jobs_if_ready!
      return auto_complete! if may_auto_complete?

      dependent_epics.find_each(&:refresh_auto_state!) if fully_approved?

      released
    else
      false
    end
  end

  # Operator escape hatch for the card menu. This intentionally bypasses
  # the AASM graph while preserving side effects that matter to execution.
  def override_state!(target_state, actor: nil)
    target_state = target_state.to_s
    raise ArgumentError, "unknown Epic state: #{target_state}" unless STATES.include?(target_state)
    raise ArgumentError, "Product owners cannot advance Epics beyond backlog." if product_owner_advancement?(target_state, actor)

    transaction do
      was_in_progress = in_progress?
      update!(
        state: target_state,
        # Archiving keeps `done_at`: an Epic that landed and was later
        # archived still counts as landed (first-run setup completion).
        # Reopening (backlog/ready/in_progress) clears it.
        done_at: override_done_at(target_state),
        archived_at: target_state == "archived" ? Time.current : nil
      )
      if target_state == "in_progress"
        claim!(epic_advancement_actor(actor) || user, force: true) unless claimed?
        unblock_child_jobs!
      elsif was_in_progress && %w[backlog ready].include?(target_state)
        restore_child_epic_blocks!
      elsif target_state == "archived"
        close_child_jobs_on_archive!
      end
    end
  end

  def in_progress!
    override_state!("in_progress")
  end

  # "Start implementing" — the definite operator action (CLAUDE.md pattern:
  # re-check state, then dispatch side effects) that moves an Epic into
  # :in_progress and releases its held child Jobs when their execution gates
  # allow. Empty Epics are not startable: starting
  # is the release valve for already-confirmed child work, not a way to mark
  # a placeholder Epic as in progress before it has any Jobs.
  def may_start_implementing?(actor: nil)
    return false unless backlog? || ready?
    return false unless actor_can_advance?(actor: actor)

    actor_user = epic_advancement_actor(actor)
    return false if claimed? && actor_user && !claimed_by?(actor_user)
    return false unless jobs.exists?
    return false unless child_jobs_confirmed?
    true
  end

  def start_implementing!(actor: nil)
    return true if in_progress?

    raise NotStartable, start_implementing_block_reason(actor) unless may_start_implementing?(actor: actor)

    transaction do
      if may_start?(actor: actor)
        start!(actor: actor)
      else
        raise NotStartable, start_implementing_block_reason(actor)
      end
    end

    true
  end

  # Operator-facing display names of unfinished dependencies, used by the
  # detail payload's execution-blocked hint.
  def unfinished_dependency_names
    loaded_dependencies = if association(:dependencies).loaded?
      dependencies.target
    else
      dependencies.includes(:depends_on_epic, { depends_on_job: :deployment_stage_statuses }, :unresolved_chat_proposal).to_a
    end

    EpicDependency.effective(loaded_dependencies).reject(&:dependency_succeeded?).filter_map do |dependency|
      next dependency.depends_on_job.slug if dependency.depends_on_job_id.present?
      next dependency.unresolved_chat_proposal&.title if dependency.pending?

      dependency.depends_on_epic&.title
    end
  end

  def claim_unowned_child_jobs!(owner)
    jobs.where(owner_user_id: nil).update_all(owner_user_id: owner.id, updated_at: Time.current)
  end

  def start_released_child_workflows_if_ready!
    return false unless releases_jobs_for_execution?

    started = false
    jobs.find_each do |job|
      started = true if job.start_pending_workflows_if_dependencies_satisfied!
    end
    started
  end

  def reassign_child_jobs_to_owner!(owner)
    jobs.find_each do |job|
      JobExecutionOwnership.assign_owner!(job: job, user: owner)
    end
  end

  def unblock_child_jobs!
    return unless execution_dependencies_ready?

    Epic.releasing_child_job_ids << id
    begin
      # The children share their Repository and creator: one read each.
      jobs.includes(:repository, :user).find_each do |job|
        job.epic = self
        if job.blocked_by_epic? && job.may_release_epic_block?
          job.release_epic_block!
          # release_epic_block!'s after-callback (create_initial_run_if_needed)
          # bails when a workflow already exists, leaving any queued
          # workflow without a Run. Explicitly start pending workflows
          # so the chain actually advances.
          job.start_pending_workflows_if_dependencies_satisfied!
          start_legacy_child_workflows!(job)
        else
          job.start_pending_workflows_if_dependencies_satisfied!
        end
      end
    ensure
      Epic.releasing_child_job_ids.delete(id)
    end
  end

  def start_legacy_child_workflows!(job)
    return unless self.class.where(id: id, state: %w[in_progress done]).exists?

    job.workflows.where(state: "queued").find_each do |workflow|
      next if workflow.runs.exists?

      job.epic = self
      workflow.association(:job).target = job if workflow.job_id == job.id
      WorkUnits::Launcher.start!(workflow)
    rescue WorkUnits::Launcher::LockConflict => e
      Rails.logger.info(
        "[Epic] #{slug}: skipped starting #{workflow.slug}; " \
        "#{e.lock_key} is already owned by #{e.work_unit&.slug}"
      )
    end
  end

  def claim_child_jobs_to_owner!
    effective_owner_id = owner_id || owner_user_id
    return unless effective_owner_id

    jobs.includes(:repository).find_each do |job|
      next unless job.repository.user_id == effective_owner_id
      next if job.user_id == effective_owner_id

      job.update!(user: owner || owner_user)
    end
  end

  def restore_child_epic_blocks!
    jobs.find_each do |job|
      job.epic = self
      job.restore_epic_block_if_not_started!
    end
  end

  def block_queued_jobs_if_dependencies_unsatisfied!
    return if execution_dependencies_ready?
    return unless in_progress?

    restore_child_epic_blocks!
  end

  def close_child_jobs_on_archive!
    Job.where(epic_id: id).to_a.each do |job|
      next if job.closed?
      job.cancel_active_execution!
      job.close_with_reason!("epic_archived")
    end
  end

  private

  def invalidate_dashboard_counts
    return unless App::DashboardChromeCache.count_relevant_change?(committed_columns)

    App::DashboardChromeCache.invalidate_counts!(repository_id, subjects: %w[job epic])
  end

  def start_implementing_block_reason(actor)
    actor_user = epic_advancement_actor(actor)
    return I18n.t("api.epics.product_owner_forbidden") if actor_user&.product_owner?
    return I18n.t("api.epics.start_claimed_by_other") if (backlog? || ready?) && claimed? && actor_user && !claimed_by?(actor_user)
    return I18n.t("api.epics.start_children_empty") if (backlog? || ready?) && jobs.none?
    return I18n.t("api.epics.start_children_unconfirmed") if jobs.exists? && !child_jobs_confirmed?

    I18n.t("api.epics.not_startable", state: state)
  end

  def override_done_at(target_state)
    case target_state
    when "done" then Time.current
    when "archived" then done_at
    end
  end

  def generate_slug
    base = title.to_s.parameterize.presence
    return unless base

    base = base.first(50)
    n = 1
    candidate = base
    loop do
      break unless Epic.where(slug: candidate).exists?
      candidate = "#{base.first(46)}-#{n}"
      n += 1
    end
    self[:slug] = candidate
  end

  def release_child_jobs_if_ready!
    return false unless execution_dependencies_ready?
    return false if releasing_jobs_for_execution?
    return false unless jobs.where(state: "blocked_by_epic").exists?

    unblock_child_jobs!
    true
  end

  def broadcast_app_epic_created
    broadcast_app_epic_event("created")
  end

  def broadcast_app_epic_updated
    broadcast_app_epic_event("updated")
  end

  def broadcast_app_epic_event(action)
    return unless user

    event = {
      v: ApiVersion::CURRENT,
      type: "epic.updated",
      resource: "epic",
      id: id,
      changed: [ "epic.#{action}", *previous_changes.keys.map(&:to_s) ].uniq,
      occurred_at: Time.current.iso8601(3)
    }

    AppUserChannel.broadcast_to(user, event.as_json)
  end

  def assign_number
    self.number ||= (self.class.maximum(:number) || 0) + 1
  end

  def default_pending_epic_dependency_refs
    self.pending_epic_dependency_refs ||= []
  end

  def user_is_repository_member
    return unless repository && user
    return if repository.member_at_least?(user, "read")

    errors.add(:repository, "must have an active membership for the current user")
  end

  def dependencies_done?
    dependencies.all?(&:dependency_succeeded?)
  end

  def execution_dependencies_ready?
    landing_dependencies_satisfied? || EpicDependencyExecutionPolicy::Linear.new(self).ready?
  end
  public :execution_dependencies_ready?

  # Execution may be released speculatively across a same-repository Epic
  # boundary. Approval, merge trains, landing, and completion must continue to
  # use the strict dependency contract instead of that execution-only release.
  def landing_dependencies_satisfied?
    dependencies_done?
  end
  public :landing_dependencies_satisfied?

  def child_jobs_confirmed?
    jobs.where(state: "triaging").none?
  end

  def product_owner_advancement?(target_state, actor)
    target_state.in?(%w[ready in_progress done]) && epic_advancement_actor(actor)&.product_owner?
  end

  def epic_advancement_actor(actor)
    actor.respond_to?(:user) ? actor.user : actor
  end

  def stamp_done_at
    self.done_at = Time.current
  end

  def refresh_dependent_epic_auto_states
    return unless done?

    dependent_epics.find_each(&:refresh_auto_state!)
  end

  # A Job can depend on an Epic rather than on another Job
  # (JobDependency#depends_on_epic), and that dependency is satisfied once the
  # Epic reaches done or archived. Nothing told those Jobs when it happened:
  # refresh_dependent_epic_auto_states above propagates to dependent *Epics*
  # only, and the JobDependency row itself does not change, so its
  # recheck-on-save hook never fires either. A Job waiting on an Epic therefore
  # stayed queued after the Epic completed, until something unrelated happened
  # to wake it.
  #
  # Job#start_dependent_jobs_if_ready is the same move for a Job-to-Job
  # dependency; each dependent re-checks its own satisfaction, so waking on
  # either terminal state is safe.
  def start_dependent_jobs_after_satisfaction
    return unless done? || archived?

    Job.where(id: JobDependency.where(depends_on_epic_id: id).select(:job_id))
      .open_threads
      .find_each { |job| job.start_pending_workflows_if_dependencies_satisfied! }
  end

  def publish_epic_upserted_event
    Syrus::Events.publish("epic.upserted", epic_id: id, user_id: user_id, repository_id: repository_id, state: state, origin: origin)
  end

  def publish_epic_created_event
    Syrus::Events.publish("epic.created", epic_id: id, user_id: user_id, repository_id: repository_id, origin: origin)
  end

  def assign_owner!(new_owner)
    transaction do
      update!(owner: new_owner, owner_user: new_owner, claimed_at: Time.current)
      claim_child_jobs_to_owner!
    end
  end

  def resolve_pending_child_jobs
    return if github_issue_url.blank?

    Job.includes(:user)
        .triaging
        .where(triaging_reason: "pending_epic_ref")
        .find_each do |job|
      job.resolve_pending_epic_ref!(self)
    end
  end

  def seed_parsed_epic_dependencies
    text = description.to_s
    return if text.blank?

    pending_refs = pending_epic_dependency_refs.to_a.map(&:to_h)

    JobDependencyParser.parse(text: text, default_repository: repository).each do |reference|
      if (target_epic = epic_for_dependency_reference(reference))
        create_parsed_epic_dependency!(target_epic, reference)
      else
        pending_ref = pending_epic_dependency_ref(reference)
        next if pending_refs.any? { |ref| ref.slice("owner", "repo", "number") == pending_ref.slice("owner", "repo", "number") }

        pending_refs << pending_ref
        Rails.logger.info(
          "[EpicDependency] epic ##{id}: Depends-on: " \
          "#{reference.owner}/#{reference.repo}##{reference.number} - " \
          "no Syrus Epic exists yet; recorded as pending"
        )
      end
    end

    update!(pending_epic_dependency_refs: pending_refs) if pending_refs != pending_epic_dependency_refs
  end

  def resolve_pending_epic_dependencies_targeting_self
    return if github_issue_url.blank?

    user.epics.where.not(id: id).find_each do |dependent_epic|
      pending_refs = dependent_epic.pending_epic_dependency_refs.to_a.map(&:to_h)
      matches, remaining = pending_refs.partition { |ref| pending_epic_dependency_ref_targets_self?(ref) }
      next if matches.empty?

      matches.each do |reference|
        dependent_epic.send(:create_parsed_epic_dependency!, self, reference)
      end
      dependent_epic.update!(pending_epic_dependency_refs: remaining)
    end
  end

  def epic_for_dependency_reference(reference)
    referenced_repository = user.repositories.find_by(owner: reference.owner, name: reference.repo)
    return unless referenced_repository

    referenced_repository.epics.find_by(github_issue_url: github_issue_url_for(reference))
  end

  def create_parsed_epic_dependency!(target_epic, reference)
    dependencies.find_or_create_by!(depends_on_epic: target_epic, derived: false)
  rescue ActiveRecord::RecordInvalid => e
    message = "[EpicDependency] epic ##{id}: rejected parsed Depends-on: " \
              "#{reference_slug(reference)} - #{e.record.errors.full_messages.to_sentence}"
    Rails.logger.warn(message)
  rescue ActiveRecord::RecordNotUnique => e
    Rails.logger.warn(
      "[EpicDependency] epic ##{id}: duplicate parsed Depends-on: " \
      "#{reference_slug(reference)} - #{e.message}"
    )
  end

  def pending_epic_dependency_ref(reference)
    {
      "owner" => reference.owner,
      "repo" => reference.repo,
      "number" => reference.number,
      "github_issue_url" => github_issue_url_for(reference)
    }
  end

  def pending_epic_dependency_ref_targets_self?(reference)
    reference.to_h["github_issue_url"] == github_issue_url
  end

  def github_issue_url_for(reference)
    "https://github.com/#{reference.owner}/#{reference.repo}/issues/#{reference.number}"
  end

  def reference_slug(reference)
    if reference.respond_to?(:owner)
      "#{reference.owner}/#{reference.repo}##{reference.number}"
    else
      "#{reference["owner"]}/#{reference["repo"]}##{reference["number"]}"
    end
  end
end
