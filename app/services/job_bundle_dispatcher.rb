# Dispatches an epicless Job bundle: when a repository has a ready
# same-priority group of approved own-PR Jobs (LandingBundleAssembler's
# priority-tier scope), create the MergeTrain/MergeTrainMember rows (epic_id: nil,
# priority: <tier>), lock the member Jobs into :landing (claiming the
# repo's single landing slot), and start the merge_train Workflow on
# the tip member. Mirrors MergeTrainDispatcher's transactional
# locking pattern (app/services/merge_train_dispatcher.rb:24) so it
# races safely with the recurring landing queue tick. See the shared landing-retry feature.
#
# Called from LandingQueueProcessor#try_land! and #call once a Job has
# enough same-tier epicless siblings (LandingQueueProcessor.bundle_eligible_epicless_job?).
class JobBundleDispatcher
  # Same cooldown rationale as MergeTrainDispatcher: don't immediately
  # re-dispatch after a failed bundle, so a genuinely-stuck group of
  # Jobs surfaces for an operator instead of churning every tick.
  RETRY_COOLDOWN = MergeTrainDispatcher::RETRY_COOLDOWN

  BUNDLE_KIND = "job_bundle".freeze

  def self.try_dispatch!(repository, bypass_cooldown: false) = new(repository, bypass_cooldown: bypass_cooldown).try_dispatch!
  def self.blocker_reason(repository, bypass_cooldown: false) = new(repository, bypass_cooldown: bypass_cooldown).blocker_reason

  def initialize(repository, bypass_cooldown: false, repair: nil)
    @repair = repair
    @repository = repository
    @bypass_cooldown = bypass_cooldown
  end

  def try_dispatch!
    cancel_obsolete_automatic_visual_diffs!
    return if blocker_reason

    result = @repair&.assembly || LandingBundleAssembler.for_repository(@repository)
    return unless result.ready?

    # Drain an in-flight deletion before taking the member locks. The locked
    # check below defers rather than waiting if a new claim races this preflight.
    result.members.sort_by(&:id).each { |job| BranchCleanup::DeletionFence.ensure_present!(job:) }

    workflow = nil
    # A savepoint, not a plain nested block: a caller may already hold a
    # transaction, and a LockConflict from instantiate is rescued below. As a
    # plain nested block nothing rolled back, so the caller committed a
    # building train and landing members with no workflow -- a train no one
    # would ever finish, which then blocked every later bundle for the
    # repository.
    MergeTrain.transaction(requires_new: true) do
      # Ids ascending, as Lineage.lock_all! takes Jobs: locking in bundle
      # order could deadlock against it on two shared members (Lead L16).
      locked = Job.lock.where(id: result.members.map(&:id)).order(:id).index_by(&:id)
      members = result.members.map { |job| locked.fetch(job.id) }
      raise ActiveRecord::Rollback if members.any? { |job| job.branch_deletion_claimed_at.present? }
      members.each do |job|
        BranchCleanup::DeletionFence.ensure_present!(job:) if job.branch_deleted_at.present?
      end
      delivery_policy = self.delivery_policy

      raise ActiveRecord::Rollback if landing_job_in_progress(job: members.last, policy: delivery_policy)
      raise ActiveRecord::Rollback if active_member_work?(members)
      raise ActiveRecord::Rollback if active_member_lock?(members)
      raise ActiveRecord::Rollback if RebaseWorkflowSelector.active_for_jobs?(members)
      raise ActiveRecord::Rollback unless members.all?(&:eligible_for_landing_dispatch?)
      raise ActiveRecord::Rollback unless members.all? { |job| LandingApprovalGate.satisfied?(job, policy: delivery_policy) }
      raise ActiveRecord::Rollback if runaway_hold_reason(members)
      base_branch = landing_branch_result_for(members).base_branch
      raise ActiveRecord::Rollback if base_branch.blank?
      landing_lane = WorkDefinitions.free_landing_lane_for(members.last, policy: delivery_policy)
      raise ActiveRecord::Rollback unless landing_lane

      WorkUnitLock.serialize_landing!(members.last.repository_id)
      @repair&.check_reservation!
      train = MergeTrain.create!(
        repository: @repository,
        base_branch: base_branch,
        priority: result.priority
      )

      members.each_with_index do |job, index|
        job.landing_failure_reason = nil
        job.landing_failure_code = nil
        job.start_landing!
        job.save!
        MergeTrainMember.create!(merge_train: train, job: job, position: index,
          head_sha: @repair&.heads&.fetch(job.id) || MergeTrainMember.head_for(job))
      end

      workflow = WorkUnits::Launcher.instantiate(
        kind: BUNDLE_KIND,
        job: members.last,
        artifacts: {
          "merge_train_id" => train.id,
          **(@repair ? @repair.artifacts : {}),
          # Pin the train's target. Without it the workspace base falls back to
          # the anchor Job's open stack parent, and landing_fix diffs the whole
          # integration branch against that member branch instead of the base.
          RebaseTarget::BASE_BRANCH_ARTIFACT => train.base_branch
        }.merge(fix_replay_artifacts_for(members))
          .merge(WorkDefinitions.landing_lane_artifacts(landing_lane))
      )
    end

    return unless workflow

    WorkUnits::Launcher.start!(workflow)
    workflow
  rescue WorkUnits::Launcher::LockConflict => e
    # Recorded rather than silently dropped: this is the one bundle-dispatch
    # outcome blocker_reason has to predict rather than observe, so a gap
    # between the two shows up here instead of as an unexplained idle queue.
    Rails.logger.info(
      "[JobBundleDispatcher] #{@repository.slug} bundle deferred: lock #{e.lock_key} held by " \
      "#{e.work_unit&.kind} WU-#{e.work_unit&.id}"
    )
    nil
  end

  def blocker_reason
    return "epicless job bundling is disabled" unless Feature.epicless_job_bundling_enabled?
    if (active = active_bundle_train)
      return "#{@repository.slug} already has an active job bundle (train ##{active.id}, #{active.state})"
    end
    return "#{@repository.slug} already has an active job bundle" if active_bundle_in_progress?

    if (landing_job = landing_job_in_progress)
      return "#{landing_job.slug} is already landing for #{@repository.slug}"
    end

    if !@bypass_cooldown && (failed_bundle = cooling_down_failure)
      return cooldown_reason(failed_bundle)
    end

    # Member-scoped checks run against the set that will actually land -- the
    # assembler's default scope, which already drops Jobs holding an active work
    # unit -- and never against a wider set.
    #
    # Two wider sets used to gate here, and both over-blocked. The
    # `potential_member_candidates` list is every approved epicless Job in the
    # tier with none of the assembler's eligibility filtering, and
    # `include_active: true` deliberately re-adds the Jobs the assembler just
    # dropped. Either way a Job the bundle would *exclude* could veto it, so one
    # Job carrying work that cannot finish -- a ci_failure repair blocked on
    # `ci_repair_safety` against a base SHA that will never be graded again --
    # stopped every other approved Job in the repository from landing,
    # indefinitely, while the landing queue reported only
    # `waiting_epicless_bundle` and recorded no failure anywhere.
    #
    # The wider candidate set is still worth consulting, but only to *explain* a
    # bundle that already cannot form -- never to prevent one that can. Naming
    # the work that removed a candidate is far more actionable than the
    # assembler's "fewer than N same-tier Jobs".
    readiness = @repair&.assembly || LandingBundleAssembler.for_repository(@repository)
    return candidate_exclusion_reason || readiness.reason unless readiness.ready?

    return "landing queue is paused" if landing_queue_paused?(readiness.members)
    if (runaway = runaway_hold_reason(readiness.members))
      return runaway
    end
    landing_branch_result = landing_branch_result_for(readiness.members)
    return landing_branch_result.reason unless landing_branch_result.ok?

    if (active_work = active_member_work(readiness.members))
      return active_member_work_reason(active_work)
    end

    if (active_lock = active_member_lock(readiness.members))
      return active_member_lock_reason(active_lock)
    end

    # Same rule as MergeTrainDispatcher#blocker_reason: a paused rebase blocks
    # the bundle and is named as needing an operator.
    if (paused = RebaseWorkflowSelector.paused_for_jobs(readiness.members).order(:id).first)
      return RebaseWorkflowSelector.paused_rebase_reason(paused, "job bundle")
    end
    if (workflow = RebaseWorkflowSelector.active_for_jobs(readiness.members).order(:id).first)
      return "active rebase workflow #{workflow.slug} must finish before the job bundle starts"
    end
    if RebaseWorkflowSelector.active_for_jobs?(readiness.members)
      return "active rebase workflow must finish before the job bundle starts"
    end

    if (held = held_lock_reason(readiness.members))
      return held
    end

    nil
  end

  private

  # try_dispatch! gets as far as the launcher, which refuses a bundle whose
  # locks another WorkUnit holds, and the LockConflict is rescued to nil -- so
  # the queue reported `waiting_epicless_bundle` and nothing else while a
  # main-branch grade held the repository key. Same shape as the
  # candidate-exclusion bug above: the bundle could not form and no reason
  # existed anywhere. Ask for the owner here, before the launcher does.
  def held_lock_reason(members)
    return nil if members.empty?

    definition = WorkDefinitions.for(BUNDLE_KIND)
    lane = WorkDefinitions.free_landing_lane_for(members.last, policy: delivery_policy)
    keys = definition.lock_keys_for(
      job: members.last,
      member_jobs: members,
      artifacts: WorkDefinitions.landing_lane_artifacts(lane)
    )
    key, owner = WorkUnits::Ownership.blocking_lock_owner(keys)
    return nil unless owner

    holder = owner.workflow&.slug.presence || "WU-#{owner.id}"
    "#{owner.kind} #{holder} holds #{key}; the job bundle starts once it releases"
  rescue WorkDefinitions::UnknownKind
    nil
  end

  def cancel_obsolete_automatic_visual_diffs!
    VisualDiffSubmission.cancel_obsolete_automatic_work!(potential_member_candidates)
  end

  # With more than one lane a second bundle may validate beside the first, so
  # "a bundle is active" no longer stops a dispatch by itself: the lanes being
  # full (landing_job_in_progress) does.
  def active_bundle_in_progress?
    return false if multiple_landing_lanes?

    lock_key = landing_lock_key
    return false unless lock_key

    WorkUnits::Ownership.active_for_lock_key?(
      lock_key,
      kinds: WorkDefinitions.family_kinds_for("job_bundle")
    ) || active_bundle_train.present?
  end

  # Named in the blocker reason because the bare message reads like a deadlock
  # when it is usually the opposite: a failed train is terminal and does not
  # block, so this fires when a *replacement* bundle is already running --
  # frequently one dispatched seconds after the failure that prompted the
  # rebuild. Saying which train is running turns "why is this stuck" into "it
  # is not stuck" at a glance.
  def active_bundle_train
    return @active_bundle_train if defined?(@active_bundle_train)
    return @active_bundle_train = nil if multiple_landing_lanes?

    branch = landing_branch_for_dispatch
    @active_bundle_train = branch && MergeTrain.active
      .where(repository_id: @repository.id, epic_id: nil, base_branch: branch)
      .order(:id)
      .last
  end

  def landing_job_in_progress(job: landing_lock_job, policy: delivery_policy)
    WorkDefinitions.landing_blocker_job_for(job, policy: policy)
  end

  def multiple_landing_lanes?
    WorkDefinitions.landing_lane_count(@repository) > 1
  end

  def landing_lock_key
    WorkDefinitions.landing_lock_key_for(landing_lock_job, policy: delivery_policy)
  end

  def landing_lock_job
    members = potential_member_candidates
    return if members.empty?

    branches = members.map { |member| delivery_policy.job_landing_branch(member).presence || @repository.default_branch }.uniq
    members.last if branches.one?
  end

  def landing_branch_for_dispatch
    job = landing_lock_job
    job && (delivery_policy.job_landing_branch(job).presence || @repository.default_branch)
  end

  def delivery_policy
    @delivery_policy ||= DeliveryPolicy.for(repository: @repository)
  end

  # Reporting only. Called when no bundle can form, to say *why* a candidate was
  # dropped instead of only how many were left. Must never gate dispatch: these
  # same checks over a set wider than the actual members is exactly what let one
  # permanently blocked Job hold up every other approved Job in the repository.
  def candidate_exclusion_reason
    candidates = potential_member_candidates
    return if candidates.empty?

    return "landing queue is paused" if landing_queue_paused?(candidates)

    if (active_work = active_member_work(candidates))
      return active_member_work_reason(active_work)
    end

    if (workflow = RebaseWorkflowSelector.active_for_jobs(candidates).order(:id).first)
      return "active rebase workflow #{workflow.slug} must finish before the job bundle starts"
    end
    if RebaseWorkflowSelector.active_for_jobs?(candidates)
      return "active rebase workflow must finish before the job bundle starts"
    end

    if (active_lock = active_member_lock(candidates))
      return active_member_lock_reason(active_lock)
    end

    nil
  end

  def potential_member_candidates
    Job::PRIORITIES.each do |priority|
      candidates = @repository.jobs
        .approved
        .where(epic_id: nil, priority: priority)
        .where.not(kind: "external_pr")
        .to_a
        .group_by { |job| effective_owner_id(job) }
        .values
        .find { |group| group.size >= LandingBundleAssembler::Scopes::PriorityTier::MIN_BUNDLE_SIZE }

      return candidates if candidates
    end

    []
  end

  def effective_owner_id(job)
    job.owner_user_id.presence || job.user_id
  end

  def landing_queue_paused?(jobs)
    jobs.any? { |job| job.user.landing_paused? || job.owner_user&.landing_paused? }
  end

  # Same rule as MergeTrainDispatcher#runaway_hold_reason.
  def runaway_hold_reason(members)
    MergeTrains::RunawayHold.reason_for(members) ||
      WorkEngine::RelaunchCircuit.train_hold_reason(members, definition: BUNDLE_KIND, rebuild: @bypass_cooldown)
  end

  def active_member_work?(members)
    active_member_work(members).present?
  end

  def active_member_lock?(members)
    active_member_lock(members).present?
  end

  def active_member_work(members)
    WorkUnits::Ownership
      .active_workflows_by_job_id(members.map(&:id))
      .values
      .compact
      .first
  end

  def active_member_work_reason(active_work)
    "active workflow #{active_work.slug} must finish before the job bundle starts"
  end

  def active_member_lock(members)
    members.each do |member|
      unit = WorkUnits::Ownership.active_unit_for_lock_key("job:#{member.id}")
      return unit if unit
    end

    nil
  end

  def active_member_lock_reason(unit)
    workflow = unit.workflow
    return active_member_work_reason(workflow) if workflow

    "active work unit WU-#{unit.id} must finish before the job bundle starts"
  end

  def landing_branch_result_for(members)
    MergeTrains::LandingBranchResolver.call(repository: @repository, members: members)
  end

  # Mirrors MergeTrainDispatcher#cooling_down_failure: transient
  # landing-start blockers and stale-base rebuild failures don't count
  # against the cooldown, since those aren't "genuinely stuck" bundles
  # — the approved members re-enter the queue and Syrus can retry as
  # soon as the transient blocker clears. Reuses the same reason
  # classifiers MergeTrainFailureHandler and LandingFailureHandler
  # already use instead of re-deriving the LIKE patterns.
  def cooling_down_failure
    MergeTrain
      .where(repository_id: @repository.id, epic_id: nil, state: "failed")
      .where("finished_at > ?", RETRY_COOLDOWN.ago)
      .order(finished_at: :desc)
      .find { |train| !transient_failure?(train) }
  end

  def transient_failure?(train)
    LandingFailureCode.resolve(train.failure_code)&.skip_merge_train_cooldown? || false
  end

  # Only a failed train with exactly these members can lend its repair. The
  # member match is narrowed in SQL first: eligible_source? reads the train's
  # workflow and runs (hundreds of statements), and checking it against every
  # failed bundle a repository ever had ran for minutes inside the dispatch
  # transaction, holding every member's row lock while approvals queued.
  def fix_replay_artifacts_for(members)
    member_ids = members.map(&:id)
    return MergeTrainFixReplay.source_artifacts_for(nil) if member_ids.empty?

    failed = MergeTrain
      .where(repository_id: @repository.id, epic_id: nil, state: "failed")
      .where.not(integration_branch: nil)
    same_members = MergeTrainMember.where(merge_train_id: failed.select(:id))
      .group(:merge_train_id)
      .having("COUNT(*) = ?", member_ids.size)
      .having("SUM(CASE WHEN merge_train_members.job_id IN (?) THEN 1 ELSE 0 END) = ?", member_ids, member_ids.size)
      .select(:merge_train_id)
    source = failed.where(id: same_members)
      .order(finished_at: :desc, id: :desc)
      .detect do |train|
        train.members.order(:position).pluck(:job_id) == member_ids &&
          MergeTrainFixReplay.eligible_source?(train)
      end

    MergeTrainFixReplay.source_artifacts_for(source)
  end

  def cooldown_reason(failed_bundle)
    remaining_seconds = [ failed_bundle.finished_at + RETRY_COOLDOWN - Time.current, 0 ].max
    remaining_minutes = (remaining_seconds / 60.0).ceil
    reason = failed_bundle.failure_reason.to_s.presence || "unclassified failure"
    "recent failed job bundle is cooling down for #{remaining_minutes}m: #{reason}"
  end
end
