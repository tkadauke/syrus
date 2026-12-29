require "set"

class JobDependency < ApplicationRecord
  SATISFACTION_MODES = %w[success landed closed deployment_stage].freeze

  belongs_to :job
  belongs_to :depends_on_job, class_name: "Job", optional: true
  belongs_to :depends_on_epic, class_name: "Epic", optional: true
  belongs_to :unresolved_chat_proposal, class_name: "ChatProposal", optional: true
  belongs_to :created_by_user, class_name: "User", optional: true

  enum :source, { parsed: "parsed", manual: "manual" }, validate: true

  validates :satisfaction_mode, presence: true, inclusion: { in: SATISFACTION_MODES }

  validate :exactly_one_target
  validate :no_self_reference
  validate :no_cycle
  validate :pending_fields_consistent
  validate :satisfaction_mode_fields_consistent
  validate :linear_chain_within_epic

  before_save :lock_dependency_jobs
  before_destroy :lock_dependency_jobs
  before_create :restore_dependency_branch

  after_commit :reconcile_derived_epic_dependencies, on: %i[create update destroy]
  # One declaration: Rails keeps only the last commit callback registered
  # under a method name, so separate save and destroy lines never rechecked
  # on save.
  after_commit :recheck_dependent_job_start_blocks, on: %i[create update destroy]

  scope :resolved, -> { where.not(depends_on_job_id: nil) }
  scope :pending, -> { where(depends_on_job_id: nil, depends_on_epic_id: nil) }

  def restore_dependency_branch
    BranchCleanup::DeletionFence.ensure_present!(job: depends_on_job) if depends_on_job
  end

  def pending?
    depends_on_job_id.nil? && depends_on_epic_id.nil?
  end

  def resolved?
    !pending?
  end

  def unresolved_slug
    return nil unless pending?
    return unresolved_chat_proposal.slug if unresolved_chat_proposal

    "#{unresolved_owner}/#{unresolved_repo}##{unresolved_number}"
  end

  def pending_reference_kind
    return nil unless pending?
    return "proposal" if unresolved_chat_proposal_id.present?

    "github_issue"
  end

  def pending_reference_state
    return nil unless pending?
    return "actionable" unless unresolved_chat_proposal
    return "actionable" if unresolved_chat_proposal.proposed?
    return "resolvable" if unresolved_chat_proposal.job_id.present?

    "orphaned"
  end

  def dependency_succeeded?
    satisfaction_policy.dependency_succeeded?
  end

  def execution_dependency_satisfied?
    return dependency_succeeded? if satisfaction_mode == "closed"
    # A withdrawn approval blocks starting on work that has not finished. Only
    # approving clears approval_withdrawn_at, so a Job merged on GitHub,
    # emergency-landed or closed with no changes after a withdrawal is
    # succeeded and still marked withdrawn; refusing then left its dependents
    # neither satisfied nor terminally failed, waiting forever
    # (formal/SyrusModel/Kernel/Dependencies.lean).
    return true if dependency_succeeded?
    return false if dependency_approval_withdrawn_for_execution?

    satisfaction_policy.execution_dependency_satisfied?
  end

  def dependency_terminal_unsuccessful_for_execution?
    satisfaction_policy.terminal_unsuccessful_for_execution?
  end

  def dependency_approval_withdrawn_for_execution?
    return false unless depends_on_job
    return false if same_epic_dependency_approved?

    depends_on_job.approval_withdrawn?
  end

  def referenced_epic
    return nil unless pending?
    return nil unless job&.user

    repository = job.user.repositories.find_by(owner: unresolved_owner, name: unresolved_repo)
    return nil unless repository

    repository.epics.find_by(github_issue_url: unresolved_github_issue_url)
  end

  # Promote a pending row to a resolved row. Caller passes the Job that
  # now exists for the previously-unresolved reference; we clear the
  # unresolved_* columns and set depends_on_job_id. Save runs the cycle
  # check against the now-real dependency.
  def resolve!(depends_on_job:)
    raise "already resolved" if resolved?

    update!(
      depends_on_job: depends_on_job,
      unresolved_chat_proposal: nil,
      unresolved_owner: nil,
      unresolved_repo: nil,
      unresolved_number: nil
    )
  end

  private

  # Train repairs read the graph under the dependent Jobs' locks. Take
  # both owners on reassignment and include the branch restoration lock
  # on creation so a new edge takes Job locks in the same ascending order.
  def lock_dependency_jobs
    ids = [ job_id_in_database, job_id ]
    ids << depends_on_job_id if new_record?
    Job.where(id: ids.compact.uniq).order(:id).lock.select(:id).load
  end

  def satisfaction_policy
    JobDependency::SatisfactionModes.for(self)
  end

  def same_epic_dependency_approved?
    return false if job&.epic_id.blank?
    return false unless depends_on_job&.epic_id == job.epic_id

    depends_on_job.approved? || depends_on_job.landing?
  end

  def unresolved_github_issue_url
    "https://github.com/#{unresolved_owner}/#{unresolved_repo}/issues/#{unresolved_number}"
  end

  def exactly_one_target
    target_count = [
      depends_on_job_id.present?,
      depends_on_epic_id.present?,
      unresolved_chat_proposal_id.present?,
      unresolved_reference_present?
    ].count(true)

    errors.add(:base, "must reference a Job, an Epic, or carry an unresolved reference") if target_count.zero?
    errors.add(:base, "must reference exactly one dependency target") if target_count > 1
  end

  def pending_fields_consistent
    return if unresolved_chat_proposal_id.present?
    return unless unresolved_reference_present?

    if unresolved_owner.blank? || unresolved_repo.blank? || unresolved_number.blank?
      errors.add(:base, "pending rows need owner, repo, and number")
    end
  end

  def satisfaction_mode_fields_consistent
    return unless SATISFACTION_MODES.include?(satisfaction_mode)

    satisfaction_policy.validate!
  end

  def no_self_reference
    return if depends_on_epic_id.present?
    return if job_id.blank? || depends_on_job_id.blank?

    errors.add(:depends_on_job, "can't be the same Job") if job_id == depends_on_job_id
  end

  def no_cycle
    no_landing_unit_cycle
    return if depends_on_epic_id.present?
    return if job_id.blank? || depends_on_job_id.blank?
    return if job_id == depends_on_job_id

    errors.add(:depends_on_job, "would create a cycle") if reaches_job?(depends_on_job_id, job_id, Set.new)
  end

  # The same check with each Epic as one node: an Epic lands as one unit, so
  # a cycle through it deadlocks its train even when the Job graph has none.
  def no_landing_unit_cycle
    return unless job
    return if depends_on_job.nil? && depends_on_epic.nil?

    from = LandingUnitGraph.node_for_job(job)
    to = depends_on_epic ? [ :epic, depends_on_epic.id ] : LandingUnitGraph.node_for_job(depends_on_job)
    return if from == to

    path = LandingUnitGraph.new.path(to, from, except: id)
    return unless path

    attribute = depends_on_epic ? :depends_on_epic : :depends_on_job
    errors.add(attribute, landing_unit_cycle_message([ from ] + path))
  end

  def landing_unit_cycle_message(cycle)
    epic_id = cycle.find { |kind, _| kind == :epic }&.last
    outside_id = cycle.find { |kind, _| kind == :job }&.last
    epic = Epic.find_by(id: epic_id)
    outside = Job.find_by(id: outside_id)
    return "would create a cycle between Epics that land as units" unless epic && outside

    "would make #{epic.slug} wait for #{outside.slug}, which waits for #{epic.slug}; an Epic lands as one unit, so neither could land"
  end

  def reaches_job?(current_id, target_id, seen)
    return true if current_id == target_id
    return false if seen.include?(current_id)

    seen << current_id
    self.class.resolved.where(job_id: current_id).pluck(:depends_on_job_id).any? do |next_id|
      reaches_job?(next_id, target_id, seen)
    end
  end

  def reconcile_derived_epic_dependencies
    EpicDependencies::DerivedEdgeReconciler.reconcile_job_dependency(self)
  end

  def recheck_dependent_job_start_blocks
    # A dependency can commit inside a savepoint whose surrounding Job import
    # subsequently rolls back. Resolve the owner again instead of reloading a
    # stale association from that abandoned import.
    dependent_job = Job.find_by(id: job_id)
    return unless dependent_job

    dependent_job.recheck_queued_workflow_start_blocks!
    # A started Job with no active Run must not keep reading `running` once an
    # edit leaves its dependencies unsatisfied. A Job that is still executing
    # is left to the tools, which reject or hold it explicitly.
    JobDependencyEditGuard.demote_if_gate_unmet!(dependent_job)
  end

  def unresolved_reference_present?
    unresolved_owner.present? || unresolved_repo.present? || unresolved_number.present?
  end

  def linear_chain_within_epic
    return if depends_on_job_id.blank?

    # Only enforce within the same epic.
    job_epic_id = job&.epic_id
    return if job_epic_id.blank?
    return unless Job.where(id: depends_on_job_id, epic_id: job_epic_id).exists?

    # No merge: this job must not already have another dependency within the same epic.
    existing_upstream = self.class
                            .where(job_id: job_id)
                            .where.not(id: id)
                            .joins(:depends_on_job)
                            .where(jobs: { epic_id: job_epic_id })
    if existing_upstream.exists?
      errors.add(:base, "Epic dependencies must form a single chain. This job would create a parallel branch.")
      return
    end

    # No fork: the upstream job must not already have another downstream job in the same epic.
    existing_downstream = self.class
                              .where(depends_on_job_id: depends_on_job_id)
                              .where.not(job_id: job_id)
                              .joins(:job)
                              .where(jobs: { epic_id: job_epic_id })
    if existing_downstream.exists?
      errors.add(:base, "Epic dependencies must form a single chain. This job would create a parallel branch.")
    end
  end
end
