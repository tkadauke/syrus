# Re-triggers a failed landing attempt (Epic merge-train or epicless job
# bundle) by re-approving Jobs that fell back to :implemented when the
# train failed (fail_landing clears approval), optionally first recovering
# members of a specific failed MergeTrain back from :failed to
# :implemented before re-approval. Both landing shapes already flow
# through the identical Workflows::MergeTrain step chain and
# MergeTrainFailureHandler; the only real difference is which Jobs are in
# scope for recovery/re-approval and which dispatcher restarts the train,
# so that lives here as a Scope strategy (LandingRetrier::Scopes::Epic /
# ::Bundle) rather than as two near-duplicate classes.
class LandingRetrier
  Result = Data.define(:reapproved_jobs, :recovered_jobs, :workflow) do
    def jobs = reapproved_jobs
    def any? = reapproved_jobs.any? || recovered_jobs.any? || workflow.present?
  end

  # Explicit operator repairs never grant approvals. Verify GitHub before
  # taking locks, then repeat the local gates on locked membership and Jobs.
  def self.repair!(train:, user:, origin:, eject: nil, reason: nil)
    preview = Repairs::Train.new(train, eject:).verify!(user)
    MergeTrain.transaction(requires_new: true) do
      train.lock!
      repair = Repairs::Train.new(train, eject:, lock: true)
      Lineage.lock_all!(repair.members.map(&:job))
      repair.refuse!(:train_members_changed) unless repair.identity == preview.identity && repair.authorized?(user)
      blocker = repair.blocker
      repair.refuse!(blocker) if blocker

      if (member = repair.ejected)
        member.job.unapprove! if member.job.approved?
        member.update!(state: "ejected")
      end
      workflow = repair.dispatcher.try_dispatch!
      repair.refuse!(:merge_train_dispatch_blocked) unless workflow

      action = eject ? "eject_member" : "rebuild_train"
      repair.members.each do |row|
        row.job.recovery_interventions.create!(
          action:, actor_type: "human", actor_id: user.id, actor_display: user.display_name,
          origin:, recovery_kind: action, recovery_mode: action, reason:, performed_at: Time.current,
          source_workflow: repair.source_workflow, resulting_workflow: workflow,
          failure_evidence: { train_id: train.id, heads: repair.heads, ejected_job_id: eject }
        )
      end
      workflow
    end
  rescue WorkUnits::Launcher::LockConflict
    preview.refuse!(:active_work_lock)
  end

  def self.call(scope) = new(scope).call
  def self.rebuild_merge_train!(scope) = new(scope).rebuild_merge_train!

  # Epic-backed scope: EpicLandingRetrier's former `.call` entry point.
  # The bulk "Retry landing" affordance for an Epic -- one action instead
  # of re-approving N children individually.
  def self.for_epic(epic, by_user: nil) = call(Scopes::Epic.new(epic, by_user: by_user))

  # Epic-backed scope: EpicLandingRetrier's former `.rebuild_merge_train!`
  # entry point.
  def self.rebuild_epic_merge_train!(epic, by_user: nil, source_train:)
    rebuild_merge_train!(Scopes::Epic.new(epic, by_user: by_user, source_train: source_train))
  end

  # Bundle-backed scope: JobBundleRetrier's former `.rebuild_merge_train!`
  # entry point. Bundle-backed MergeTrain rows have no Epic, so recovery is
  # scoped to the source train's member Jobs rather than an Epic's implemented
  # children.
  def self.rebuild_job_bundle!(repository, by_user: nil, source_train:)
    rebuild_merge_train!(Scopes::Bundle.new(repository, by_user: by_user, source_train: source_train))
  end

  # The Jobs rebuilding +train+ locks: its failed members and the reapproval
  # candidates. A caller that already holds Workflow rows locks these with its
  # own ancestry first (NY40: every Job before any Workflow).
  def self.lock_targets_for(train)
    scope = if train.bundle_backed?
      Scopes::Bundle.new(train.repository, source_train: train)
    else
      Scopes::Epic.new(train.epic, source_train: train)
    end
    (scope.recoverable_members.to_a + scope.reapproval_candidates.to_a).uniq
  end

  def initialize(scope)
    @scope = scope
  end

  def call
    result = reapprove_candidates

    # Kick the queue so the train dispatches without waiting for the
    # next recurring tick.
    LandingQueueProcessor.try_land! if result.reapproved_jobs.any?
    result.reapproved_jobs
  end

  def rebuild_merge_train!
    result = reapprove_candidates
    workflow = @scope.dispatch!

    Result.new(
      reapproved_jobs: result.reapproved_jobs,
      recovered_jobs: result.recovered_jobs,
      workflow: workflow
    )
  end

  private

  def reapprove_candidates
    reapproved = []
    recovered = []

    Job.transaction do
      recovered = recover_failed_train_members

      @scope.reapproval_candidates.each do |job|
        job.lock!
        next unless job.implemented?
        next unless job.pr_number.present?
        next unless job.may_approve?

        job.approve!(via: "operator", by_user: @scope.by_user)
        job.save!
        reapproved << job
      end
    end

    Result.new(reapproved_jobs: reapproved, recovered_jobs: recovered, workflow: nil)
  end

  def owned_by_active_merge_train?(job)
    MergeTrainMember
      .joins(:merge_train)
      .where(job_id: job.id)
      .merge(MergeTrain.active)
      .exists?
  end

  def recover_failed_train_members
    members = @scope.recoverable_members.to_a
    # Every member's and candidate's Epic and Job before any Workflow (NY40):
    # deferring or reopening one member cascades into its Workflows.
    Lineage.lock_all!(members + @scope.reapproval_candidates.to_a)
    members.filter_map do |job|
      job.lock!
      if job.landing?
        # The train that failed is not necessarily the train that owns this
        # Job now. The landing queue can place a member onto a replacement
        # train before this recovery runs, and deferring it then pulls a live
        # train's member out of :landing -- its land step later rejects the
        # whole assembly as "members not in :landing", discarding hours of
        # grading. MergeTrainFailureHandler guards the same race with
        # `owned_by_replacement_landing_work?`; this path had no equivalent.
        #
        # Only non-terminal trains count as owners, so the failed train being
        # recovered from never matches itself.
        next if owned_by_active_merge_train?(job)

        job.defer_landing! if job.may_defer_landing?
        job.assign_attributes(landing_failure_reason: nil, landing_failure_code: nil)
        job.save! if job.changed?
        next job
      end

      next unless job.failed?
      next unless job.pr_number.present?

      job.assign_attributes(
        state: "implemented",
        approved_at: nil,
        approved_via: nil,
        approved_by_user_id: nil,
        approval_evidence: {},
        landing_failure_reason: nil,
        landing_failure_code: nil
      )
      job.job_approvals.destroy_all
      job.save!
      job
    end
  end
end
