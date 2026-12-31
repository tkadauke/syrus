# Dispatches an Epic merge-train: when the Epic is ready (every open
# child approved, within size cap), create the MergeTrain + members,
# lock the member Jobs into :landing (claiming the repo's single landing
# slot), and start the merge_train Workflow on the tip member. Mirrors
# LandingQueueProcessor#land's transactional locking so it races safely
# with the recurring queue tick. See docs/plans/landing-merge-train.md.
class MergeTrainDispatcher
  # After a train fails (e.g. an unresolvable build conflict), don't
  # immediately re-dispatch — fail_landing reverts members to
  # :implemented and PollMergeStateJob may auto-re-approve them, which
  # would otherwise spin a doomed train every tick. Wait out a cooldown
  # so a genuinely-stuck Epic surfaces for an operator instead of
  # churning.
  RETRY_COOLDOWN = 30.minutes

  TRAIN_KIND = "merge_train".freeze
  MEMBER_CI_BLOCKER_KEYS = %w[
    ci_failure_in_progress
    ci_repair_no_effective_change
    pr_checks_failing
    pr_checks_failing_base_stale
    pr_checks_failing_base_unknown
    pr_checks_failing_inherited
    pr_checks_pending
  ].freeze

  def self.try_dispatch!(epic, bypass_cooldown: false) = new(epic, bypass_cooldown: bypass_cooldown).try_dispatch!
  def self.blocker_reason(epic, bypass_cooldown: false) = new(epic, bypass_cooldown: bypass_cooldown).blocker_reason

  def initialize(epic, bypass_cooldown: false, repair: nil)
    @repair = repair
    @epic = epic
    @bypass_cooldown = bypass_cooldown
  end

  def try_dispatch!
    # Most calls come from approving one child while its siblings still wait
    # for review. A not-ready assembly is always a blocker, so it is checked
    # before the slot, hold and cooldown reads blocker_reason makes first.
    return unless assembly_readiness.ready?
    return if blocker_reason

    result = @repair&.assembly || LandingBundleAssembler.for_epic(@epic)
    return unless result.ready?

    # Do not wait on a deletion claim while retaining the Epic/member locks:
    # the deleter needs its Job lock to resolve that claim. The locked check
    # below defers if a new claim races this preflight.
    result.members.sort_by(&:id).each { |job| BranchCleanup::DeletionFence.ensure_present!(job:) }

    workflow = nil
    MergeTrain.transaction do
      @epic.lock!
      raise ActiveRecord::Rollback unless @epic.landing_dependencies_satisfied?

      members = result.members.map { |job| job.tap(&:lock!) }
      share_locked_parents!(members)
      raise ActiveRecord::Rollback if members.any? { |job| job.branch_deletion_claimed_at.present? }
      members.each do |job|
        BranchCleanup::DeletionFence.ensure_present!(job:) if job.branch_deleted_at.present?
      end
      delivery_policy = self.delivery_policy

      raise ActiveRecord::Rollback if landing_job_in_progress(job: members.last, policy: delivery_policy)
      raise ActiveRecord::Rollback if RebaseWorkflowSelector.active_for_jobs?(members)
      raise ActiveRecord::Rollback unless members.all?(&:eligible_for_landing_dispatch?)
      raise ActiveRecord::Rollback unless members.all? { |job| LandingApprovalGate.satisfied?(job, policy: delivery_policy) }
      raise ActiveRecord::Rollback if blocked_member_entry(members)
      raise ActiveRecord::Rollback if runaway_hold_reason(members)
      base_branch = landing_branch_result_for(members).base_branch
      raise ActiveRecord::Rollback if base_branch.blank?
      landing_lane = WorkDefinitions.free_landing_lane_for(members.last, policy: delivery_policy)
      raise ActiveRecord::Rollback unless landing_lane

      WorkUnitLock.serialize_landing!(members.last.repository_id)
      @repair&.check_reservation!
      train = MergeTrain.create!(
        epic: @epic,
        repository: @epic.repository,
        base_branch: base_branch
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
        kind: "merge_train",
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
  end

  def blocker_reason
    return "landing queue is paused" if landing_queue_paused?
    return "waiting for Epic to release" unless @epic.releases_jobs_for_execution?
    return "waiting for upstream Epic dependencies to complete" unless @epic.landing_dependencies_satisfied?
    return "#{@epic.slug} already has an active merge train" if active_train_in_progress?

    if (landing_job = landing_job_in_progress)
      return "#{landing_job.slug} is already landing for #{@epic.repository.slug}"
    end

    # Not a cooldown, so bypass_cooldown does not skip it: the last train could
    # not place a step on any live worker and stays held until one is back.
    held_job_ids = @epic.jobs.where(landing_failure_code: LandingFailureCode::NO_CAPABLE_WORKER).pluck(:id)
    if held_job_ids.any? && (hold = LandingCapabilityHold.active_for(@epic.jobs.pluck(:id)))
      return hold.reason
    end

    if !@bypass_cooldown && (failed_train = cooling_down_failure)
      return cooldown_reason(failed_train)
    end

    readiness = assembly_readiness
    return readiness.reason unless readiness.ready?
    if (entry = blocked_member_entry(readiness.members))
      return "#{entry.job.slug} is blocked: #{entry.blocked_reason.fetch(:key)}"
    end
    if (runaway = runaway_hold_reason(readiness.members))
      return runaway
    end
    landing_branch_result = landing_branch_result_for(readiness.members)
    return landing_branch_result.reason unless landing_branch_result.ok?

    # A paused rebase still blocks the train -- resumed, it would force-push
    # member branches under the integration build -- but it never finishes on
    # its own, so say it needs an operator rather than that it "must finish".
    if (paused = RebaseWorkflowSelector.paused_for_jobs(readiness.members).order(:id).first)
      return RebaseWorkflowSelector.paused_rebase_reason(paused, "merge train")
    end
    if (workflow = RebaseWorkflowSelector.active_for_jobs(readiness.members).order(:id).first)
      return "active rebase workflow #{workflow.slug} must finish before the merge train starts"
    end
    if RebaseWorkflowSelector.active_for_jobs?(readiness.members)
      return "active rebase workflow must finish before the merge train starts"
    end

    blockers = landing_unit_blockers_for(readiness.members)
    return "stack dependencies not ready: #{blockers.map(&:slug).join(", ")}" if blockers.any?

    if (held = held_lock_reason(readiness.members))
      return held
    end

    nil
  end

  private

  # The assembly blocker_reason judges, read once per dispatcher.
  def assembly_readiness
    @assembly_readiness ||= @repair&.assembly || LandingBundleAssembler.for_epic(@epic)
  end

  # Every member's landing save validates against, retitles from and refreshes
  # its Epic, and reads its Repository. lock! reloads a member without them, so
  # each save read both again, once per member. They are this train's Epic,
  # locked above, and that Epic's Repository.
  def share_locked_parents!(members)
    repository = @epic.repository
    members.each do |job|
      job.association(:epic).target = @epic if job.epic_id == @epic.id
      job.association(:repository).target = repository if job.repository_id == repository&.id
    end
  end

  # One automatic train attempt per operator consent for a runaway-protected
  # member (MergeTrains::RunawayHold). Not skipped by `bypass_cooldown`: the
  # reconciler's rebuild repair passes it too, and was the fastest relaunch.
  def runaway_hold_reason(members)
    MergeTrains::RunawayHold.reason_for(members) ||
      WorkEngine::RelaunchCircuit.train_hold_reason(members, definition: TRAIN_KIND, rebuild: @bypass_cooldown)
  end

  def blocked_member_entry(members)
    LandingQueueProcessor
      .entries(Job.where(id: members.map(&:id)))
      .find { |entry| MEMBER_CI_BLOCKER_KEYS.include?(entry.blocked_reason&.dig(:key)) }
  end

  # Same blind spot JobBundleDispatcher had: the launcher refuses a train whose
  # locks another WorkUnit holds, and blocker_reason -- the reason the landing
  # queue shows an operator -- never asked who held them.
  def held_lock_reason(members)
    return nil if members.empty?

    definition = WorkDefinitions.for(TRAIN_KIND)
    lane = WorkDefinitions.free_landing_lane_for(members.last, policy: delivery_policy)
    keys = definition.lock_keys_for(
      job: members.last,
      member_jobs: members,
      artifacts: WorkDefinitions.landing_lane_artifacts(lane)
    )
    key, owner = WorkUnits::Ownership.blocking_lock_owner(keys)
    return nil unless owner

    holder = owner.workflow&.slug.presence || "WU-#{owner.id}"
    "#{owner.kind} #{holder} holds #{key}; the merge train starts once it releases"
  rescue WorkDefinitions::UnknownKind
    nil
  end

  def landing_queue_paused?
    @epic.user.landing_paused? || @epic.owner_user&.landing_paused?
  end

  def active_train_in_progress?
    MergeTrain.active.where(epic_id: @epic.id).exists? ||
      WorkUnits::Ownership.active_for_epic?(
        @epic,
        kinds: WorkDefinitions.family_kinds_for("merge_train")
      )
  end

  def landing_job_in_progress(job: landing_lock_job, policy: delivery_policy)
    WorkDefinitions.landing_blocker_job_for(job, policy: policy)
  end

  # A train takes one landing slot, so its members must resolve to one branch.
  # If they disagree, leave the lock lookup alone and let the branch resolver
  # report the configuration error instead of arbitrarily choosing a member.
  def landing_lock_job
    members = @epic.jobs.approved.to_a
    return if members.empty?

    branches = members.map { |member| delivery_policy.job_landing_branch(member).presence || @epic.repository.default_branch }.uniq
    members.last if branches.one?
  end

  def delivery_policy
    @delivery_policy ||= DeliveryPolicy.for(repository: @epic.repository)
  end

  def cooling_down_failure
    MergeTrain
      .where(epic_id: @epic.id, state: "failed")
      .where("finished_at > ?", RETRY_COOLDOWN.ago)
      .order(finished_at: :desc)
      .find { |train| !skip_cooldown_failure?(train) }
  end

  def skip_cooldown_failure?(train)
    LandingFailureCode.resolve(train.failure_code)&.skip_merge_train_cooldown? || false
  end

  def fix_replay_artifacts_for(members)
    source = MergeTrain
      .where(epic_id: @epic.id, state: "failed")
      .where.not(integration_branch: nil)
      .order(finished_at: :desc, id: :desc)
      .detect do |train|
        MergeTrainFixReplay.eligible_source?(train) &&
          train.members.order(:position).pluck(:job_id) == members.map(&:id)
      end

    MergeTrainFixReplay.source_artifacts_for(source)
  end

  def landing_unit_blockers_for(members)
    unit = LandingQueueProcessor.landing_units(Job.where(id: members.map(&:id))).first
    return [] unless unit

    unit.blocker_jobs.reject { |job| @repair&.excluded_ids&.include?(job.id) }
  end

  def landing_branch_result_for(members)
    MergeTrains::LandingBranchResolver.call(repository: @epic.repository, members: members)
  end

  def cooldown_reason(failed_train)
    remaining_seconds = [ failed_train.finished_at + RETRY_COOLDOWN - Time.current, 0 ].max
    remaining_minutes = (remaining_seconds / 60.0).ceil
    reason = failed_train.failure_reason.to_s.presence || "unclassified failure"
    "recent failed merge train is cooling down for #{remaining_minutes}m: #{reason}"
  end
end
