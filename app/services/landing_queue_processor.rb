class LandingQueueProcessor
  MERGEABILITY_RECHECK_DELAY = 1.minute
  MERGEABILITY_WAIT_REASON = { key: "waiting_github_mergeability" }.freeze
  REBASE_REQUIRED_MERGEABLE_STATES = %w[ behind dirty ].freeze
  REBASE_SLOT_WAIT_KEY = "waiting_rebase_slot".freeze
  ATTENTION_BLOCKER_KEYS = {
    Job::REQUESTED_CHANGES_ATTENTION_REASON => "review_requested_changes",
    Job::UNAPPLIED_FEEDBACK_ATTENTION_REASON => "unapplied_chat_feedback"
  }.freeze
  TRY_LAND_LOCK_RETRIES = 2
  TRY_LAND_LOCK_ERRORS = [
    ActiveRecord::Deadlocked,
    ActiveRecord::LockWaitTimeout
  ].freeze
  PRIORITY_ORDER_SQL = [
    "CASE jobs.priority",
    "WHEN 'urgent' THEN 0",
    "WHEN 'high' THEN 1",
    "WHEN 'medium' THEN 2",
    "WHEN 'low' THEN 3",
    "ELSE 4 END"
  ].join(" ").freeze

  # How many Jobs at the front of a repository's landing queue are
  # worth keeping rebased ahead of time. Proactive rebasing of the
  # whole approved backlog is O(N^2) waste: every merge moves the base
  # and re-dirties all the others, so rebasing PR #30 thirty times
  # before it ever reaches the front is pure churn. The front Job is
  # rebased inline by the auto_merge preflight when it lands anyway;
  # this only warms up the next couple so they're ready when they
  # advance. See PollMergeStateJob#dispatch_rebase.
  REBASE_PREFETCH_DEPTH = 3
  URGENT_ACTIVE_STATES = %w[ needs_triage triaging blocked_by_epic queued running implemented approved landing coding ].freeze

  Entry = Struct.new(:job, :position, :blocked_reason, :waiting_for, :waiting_for_jobs, :landing_unit_key, :blocker_jobs, :dependency_edges, keyword_init: true) do
    def eligible?
      blocked_reason.blank?
    end

    def job_id = job.id
  end
  LandingUnit = Struct.new(:key, :jobs, :position, keyword_init: true)
  LandingUnitEntry = Struct.new(:key, :jobs, :position, :blocker_jobs, :dependency_edges, keyword_init: true) do
    def job_ids = jobs.map(&:id)
  end

  def self.call = new.call

  def self.entries(scope = Job.all)
    new.entries(scope)
  end

  def self.landing_units(scope = Job.all)
    new.landing_units(scope)
  end

  # The queue's Jobs in landing order, without the blockers, dependency edges
  # and blockage that landing_units and entries add.
  def self.ordered_jobs(scope = Job.all)
    new.ordered_jobs(scope)
  end

  def self.refresh_snapshot!(scope = Job.landing_queue)
    new.refresh_snapshot!(scope)
  end

  # Is this Job within the first `depth` of its repository's landing
  # queue order? Used by PollMergeStateJob to limit proactive rebases
  # to the Jobs about to land.
  def self.rebase_prefetch_candidate?(job, depth: REBASE_PREFETCH_DEPTH)
    new.rebase_prefetch_candidate?(job, depth: depth)
  end

  # Topologically sort a set of Jobs by their landing-queue
  # prerequisites (parent_job + satisfied dependencies). Used by the
  # Epic merge-train to order members for integration.
  def self.dependency_ordered(jobs)
    new.send(:dependency_order, jobs.to_a)
  end

  # The landing-unit grouping key a Job currently falls under: an Epic's
  # children always share "epic:<id>"; an epicless Job already landing as
  # part of a dispatched bundle shares "job_bundle:<merge_train_id>";
  # everything else is keyed individually as "job:<id>". Used by
  # LandingValidationPrefetcher to identify which landing_units entry a
  # currently-landing Job's own Workflow corresponds to.
  def self.landing_unit_key(job)
    new.send(:landing_unit_key, job)
  end

  # Whether this epicless, approved Job currently has enough same-tier
  # siblings to land as a JobBundleDispatcher bundle rather than solo.
  # Used by LandingValidationPrefetcher to route speculative prefetch for
  # not-yet-dispatched bundle candidates the same way it already routes
  # Epic children.
  def self.bundle_eligible_epicless_job?(job)
    new.send(:bundle_eligible_epicless_job?, job)
  end

  # Try to land a specific Job right now. Used by callers that have
  # just made a Job land-able and don't want to wait for the next
  # recurring tick — e.g. a Rebase workflow's success callback when
  # the Job is still approved. Returns the dispatched Workflow or
  # nil if the Job wasn't landable (not approved, blockage present,
  # landing already in progress for the same repository). With no Job,
  # kick the queue job immediately so it can choose the next eligible
  # approved Job.
  def self.try_land!(job = nil)
    return LandingQueueProcessorJob.perform_later unless job

    attempts = 0

    begin
      new.try_land!(job)
    rescue *TRY_LAND_LOCK_ERRORS => e
      attempts += 1
      if attempts <= TRY_LAND_LOCK_RETRIES
        Rails.logger.warn(
          "[LandingQueueProcessor] #{job.slug} try_land lock conflict (#{e.class}); " \
          "retrying attempt #{attempts}/#{TRY_LAND_LOCK_RETRIES}"
        )
        sleep(0.05 * attempts) unless Rails.env.test?
        job.reload
        retry
      end

      Rails.logger.warn(
        "[LandingQueueProcessor] #{job.slug} try_land lock conflict persisted (#{e.class}); " \
        "queueing landing processor retry"
      )
      LandingQueueProcessorJob.perform_later
      WorkEngine::Reconciler.request(source: "#{name}.try_land_lock_conflict", job: job)
      nil
    end
  end

  def self.unrelated_urgent_jobs_for(job)
    new.unrelated_urgent_jobs_for(job)
  end

  def try_land!(job)
    cancel_obsolete_automatic_visual_diffs!(job.repository.jobs.approved)
    release_main_health_blocked_landing_slots_for_repair!(job) if BaseBranchHealth.repair_job?(job)
    release_urgent_blocked_landing_slots_for_urgent_job!(job) if job.priority == "urgent"
    return if landing_in_progress_for_job?(job)
    return unless job.approved?
    return unless landing_approval_satisfied?(job)

    # When merge-trains are on, an Epic child lands only as part of its
    # Epic's atomic train — never individually (that would create a
    # half-merged Epic). Route it to the train dispatcher instead of the
    # per-Job path.
    return MergeTrainDispatcher.try_dispatch!(job.epic) if merge_train_for_epic_child?(job)
    # Same idea for epicless Jobs once enough same-tier candidates exist:
    # land them together as one bundle instead of racing each other for
    # the repo's single landing slot.
    return JobBundleDispatcher.try_dispatch!(job.repository) if bundle_eligible_epicless_job?(job)

    if mergeability_refresh_required?(job)
      PollMergeStateJob.perform_later(job.id)
      return
    end

    return unless blockage_for(job)[:blocked_reason].blank?
    # The inline door must pick what the ordered pass would: a Job approved
    # while an earlier unit of the same landing slot is already eligible
    # would otherwise take the slot ahead of it (QueueOrder.lean).
    return call if earlier_eligible_unit_for?(job)

    land(job)
  end

  def call
    start_ready_epic_sibling_jobs!
    cancel_obsolete_automatic_visual_diffs!(Job.landing_queue)

    landed_workflows = resume_cleared_urgent_blocked_landing_workflows!

    queue_entries = refresh_snapshot!(Job.landing_queue)
    released_slots = release_main_health_blocked_landing_slots_for_repair_jobs!(queue_entries)
    released_slots.concat(release_urgent_blocked_landing_slots_for_urgent_jobs!(queue_entries))
    queue_entries = refresh_snapshot!(Job.landing_queue) if released_slots.any?
    occupied_lock_keys = active_landing_lock_keys

    queue_entries.group_by(&:landing_unit_key).each_value do |unit_entries|
      first_entry = unit_entries.first
      lane_keys = landing_lane_keys_for(first_entry.job)
      # Occupied only when every lane is: a free lane takes the unit. Units
      # draining on lanes above a lowered setting still count.
      next if WorkDefinitions.landing_capacity_full?(
        first_entry.job, policy: delivery_policy_for(first_entry.job), occupied_keys: occupied_lock_keys
      )

      workflow = if merge_train_unit?(first_entry)
        next if first_entry.blocker_jobs.any?
        next if unit_entries.any? { |entry| entry.blocked_reason&.dig(:key) == "approval_not_satisfied" }

        MergeTrainDispatcher.try_dispatch!(first_entry.job.epic)
      elsif bundle_eligible_epicless_job?(first_entry.job)
        next if first_entry.blocker_jobs.any?
        next if unit_entries.any? { |entry| entry.blocked_reason&.dig(:key) == "approval_not_satisfied" }

        JobBundleDispatcher.try_dispatch!(first_entry.job.repository)
      else
        entry = unit_entries.find(&:eligible?)
        land(entry.job) if entry
      end
      next unless workflow

      landed_workflows << workflow
      occupied_lock_keys.merge(claimed_lane_keys(workflow, lane_keys))
    end

    refresh_snapshot!(Job.landing_queue) if landed_workflows.any?

    landed_workflows.first
  end

  def entries(scope = Job.all)
    reset_blockage_caches!
    position = 0
    units = landing_units(scope.preload(:job_approvals))
    jobs = units.flat_map(&:jobs)
    exhausted = exhausted_job_ids(jobs.group_by { |job| landing_definition(job) })
    rebases = RebaseWorkflowSelector.group_by_definition(jobs.select { |job| RebaseAttemptGuard.rebase_needed?(job) })
    rebase_exhausted = exhausted_job_ids(rebases)
    units.flat_map do |unit|
      unit.jobs.map do |job|
        position += 1
        Entry.new(
          job: job,
          position: position,
          landing_unit_key: unit.key,
          blocker_jobs: unit.blocker_jobs,
          dependency_edges: unit.dependency_edges,
          **blockage_for(job, approvals: job.job_approvals.to_a,
            exhausted: exhausted.include?(job.id), rebase_exhausted: rebase_exhausted.include?(job.id))
        )
      end
    end
  end

  def cancel_obsolete_automatic_visual_diffs!(jobs)
    VisualDiffSubmission.cancel_obsolete_automatic_work!(jobs)
  end

  def refresh_snapshot!(scope = Job.landing_queue)
    queue_entries = entries(scope)
    persist_snapshot!(scope, queue_entries)
    queue_entries
  end

  def landing_units(scope = Job.all)
    next_position = 1
    ordered_units(scope).map do |unit, ordered_jobs|
      unit_job_ids = ordered_jobs.map(&:id).to_set
      blocker_jobs = transitive_blocker_jobs_for(ordered_jobs, unit_job_ids)
      graph_jobs = ordered_jobs + blocker_jobs
      position = next_position
      next_position += ordered_jobs.size

      LandingUnitEntry.new(
        key: unit.key,
        jobs: ordered_jobs,
        position: position,
        blocker_jobs: blocker_jobs,
        dependency_edges: dependency_edges_for(graph_jobs)
      )
    end
  end

  def ordered_jobs(scope = Job.all)
    ordered_units(scope).flat_map(&:last)
  end

  # [unit, its Jobs in dependency order], units in landing order.
  def ordered_units(scope)
    chronological = queue_candidates(scope)
    preload_active_trigger_kinds(chronological)
    preload_active_unit_kinds(chronological)
    ordered_landing_units(landing_units_for(chronological), chronological).map do |unit|
      [ unit, dependency_order(unit.jobs) ]
    end
  end

  def rebase_prefetch_candidate?(job, depth: REBASE_PREFETCH_DEPTH)
    return false unless job.repository_id

    ordered_queue(Job.where(repository_id: job.repository_id))
      .first(depth)
      .any? { |candidate| candidate.id == job.id }
  end

  def unrelated_urgent_jobs_for(job)
    active_urgent_jobs = active_urgent_jobs_for_repository(job.repository_id).reject { |urgent_job| urgent_job.id == job.id }

    active_urgent_jobs.group_by { |urgent_job| landing_unit_key(urgent_job) }.each_value.flat_map do |unit_jobs|
      transitive_landing_queue_prerequisite_ids(unit_jobs).include?(job.id) ? [] : unit_jobs
    end
  end

  private

  def resume_cleared_urgent_blocked_landing_workflows!
    WorkUnit.where(state: "blocked", blocked_reason: StepDispatcher::URGENT_BLOCK_REASON)
      .includes(workflow: [ :job, { steps: :runs } ])
      .filter_map do |unit|
        workflow = unit.workflow
        next unless workflow&.queued_landing_before_first_run?
        next unless workflow.job.landing?
        next if unrelated_urgent_jobs_for(workflow.job).any?

        result = WorkUnits::Launcher.start!(workflow)
        workflow if result.started?
      rescue WorkUnits::Launcher::LockConflict
        nil
      end
  end

  def persist_snapshot!(scope, queue_entries)
    now = Time.current
    cached_ids = []
    eligible_position = 0

    queue_entries.each do |entry|
      cached_ids << entry.job_id
      position = if entry.eligible? || entry.job.landing?
        eligible_position += 1
      end
      before_snapshot = landing_queue_snapshot_for(entry.job)
      after_snapshot = {
        "landing_queue_position" => position,
        "landing_queue_entry_position" => entry.position,
        "landing_queue_blocked_reason" => entry.blocked_reason,
        "landing_queue_entry_key" => entry.landing_unit_key,
        "landing_queue_blocker_job_ids" => entry.blocker_jobs.map(&:id),
        "landing_queue_waiting_job_ids" => landing_queue_waiting_job_ids(entry),
        "landing_queue_dependency_edges" => entry.dependency_edges
      }
      snapshot_changed = landing_queue_snapshot_changed?(before_snapshot, after_snapshot)
      lock_key = landing_lane_keys_for(entry.job).first

      if snapshot_changed || entry.job.landing_queue_cached_at.blank? || entry.job.landing_queue_lock_key != lock_key
        entry.job.update_columns(
          landing_queue_position: after_snapshot.fetch("landing_queue_position"),
          landing_queue_entry_position: after_snapshot.fetch("landing_queue_entry_position"),
          landing_queue_blocked_reason: after_snapshot.fetch("landing_queue_blocked_reason"),
          landing_queue_entry_key: after_snapshot.fetch("landing_queue_entry_key"),
          landing_queue_blocker_job_ids: after_snapshot.fetch("landing_queue_blocker_job_ids"),
          landing_queue_waiting_job_ids: after_snapshot.fetch("landing_queue_waiting_job_ids"),
          landing_queue_dependency_edges: after_snapshot.fetch("landing_queue_dependency_edges"),
          landing_queue_lock_key: lock_key,
          landing_queue_cached_at: now
        )
      end
      WorkflowActivity.landing_queue_changed!(entry.job, before: before_snapshot, after: after_snapshot) if snapshot_changed
    end

    clear_stale_snapshot!(scope, cached_ids)
  end

  def landing_queue_snapshot_for(job)
    {
      "landing_queue_position" => job.landing_queue_position,
      "landing_queue_entry_position" => job.landing_queue_entry_position,
      "landing_queue_blocked_reason" => job.landing_queue_blocked_reason,
      "landing_queue_entry_key" => job.landing_queue_entry_key,
      "landing_queue_blocker_job_ids" => Array(job.landing_queue_blocker_job_ids),
      "landing_queue_waiting_job_ids" => Array(job.landing_queue_waiting_job_ids),
      "landing_queue_dependency_edges" => Array(job.landing_queue_dependency_edges)
    }
  end

  def landing_queue_snapshot_changed?(before_snapshot, after_snapshot)
    before_snapshot != JSON.parse(JSON.generate(after_snapshot))
  end

  def landing_queue_waiting_job_ids(entry)
    ids = entry.waiting_for_jobs.map(&:id)
    ids << entry.waiting_for.id if entry.waiting_for.is_a?(Job)
    ids.uniq
  end

  def clear_stale_snapshot!(scope, cached_ids)
    clear_values = {
      landing_queue_position: nil,
      landing_queue_entry_position: nil,
      landing_queue_blocked_reason: nil,
      landing_queue_entry_key: nil,
      landing_queue_blocker_job_ids: nil,
      landing_queue_waiting_job_ids: nil,
      landing_queue_dependency_edges: nil,
      landing_queue_lock_key: nil,
      landing_queue_cached_at: nil
    }

    scope.where.not(id: cached_ids).where.not(landing_queue_cached_at: nil).update_all(clear_values)
    Job.where.not(state: %w[ approved landing ]).where.not(landing_queue_cached_at: nil).update_all(clear_values)
  end

  def ordered_queue(scope)
    chronological = queue_candidates(scope)

    epic_grouped_dependency_order(chronological)
  end

  def queue_candidates(scope)
    scope.without_requested_changes_attention
         .where(state: %w[ approved landing ])
         .includes(:user, :repository, :epic, :parent_job, dependencies: [ :depends_on_job, :depends_on_epic ])
         .order(Arel.sql(PRIORITY_ORDER_SQL), Arel.sql("COALESCE(jobs.approved_at, jobs.updated_at) ASC"), :id)
         .to_a
  end

  def merge_train_unit?(entry)
    merge_train_for_epic_child?(entry.job)
  end

  def epic_grouped_dependency_order(jobs)
    landing_units = landing_units_for(jobs)
    ordered_landing_units(landing_units, jobs).flat_map do |unit|
      dependency_order(unit.jobs)
    end
  end

  def landing_units_for(jobs)
    units_by_key = {}
    jobs.each_with_index do |job, index|
      key = landing_unit_key(job)
      units_by_key[key] ||= LandingUnit.new(key: key, jobs: [], position: index)
      units_by_key[key].jobs << job
    end
    units_by_key.values
  end

  def landing_unit_key(job)
    return "epic:#{job.epic_id}" if job.epic_id.present?

    bundle_id = active_epicless_bundle_id(job)
    bundle_id ? "job_bundle:#{bundle_id}" : "job:#{job.id}"
  end

  # Only set once JobBundleDispatcher has actually persisted a bundle for
  # this Job (i.e. it's landing as part of one) — a same-tier candidate
  # pool that hasn't been dispatched yet still keys off the individual
  # Job so it can be blocked/routed per-Job by blockage_for/try_land!.
  def active_epicless_bundle_id(job)
    MergeTrainMember.joins(:merge_train)
      .where(job_id: job.id)
      .merge(MergeTrain.active.where.not(priority: nil))
      .pick(:merge_train_id)
  end

  def ordered_landing_units(units, jobs)
    by_job_id = jobs.index_by(&:id)
    unit_by_key = units.index_by(&:key)
    unit_key_by_job_id = units.each_with_object({}) do |unit, index|
      unit.jobs.each { |job| index[job.id] = unit.key }
    end
    incoming = Hash.new { |hash, key| hash[key] = Set.new }
    outgoing = Hash.new { |hash, key| hash[key] = Set.new }

    units.each { |unit| incoming[unit.key] }
    jobs.each do |job|
      job_unit_key = unit_key_by_job_id.fetch(job.id)
      landing_queue_prerequisite_ids(job).each do |prerequisite_id|
        prerequisite = by_job_id[prerequisite_id]
        next unless prerequisite

        prerequisite_unit_key = unit_key_by_job_id.fetch(prerequisite.id)
        next if prerequisite_unit_key == job_unit_key

        outgoing[prerequisite_unit_key] << job_unit_key
        incoming[job_unit_key] << prerequisite_unit_key
      end
    end

    ready = units.select { |unit| incoming[unit.key].empty? }.sort_by(&:position)
    ordered = []

    until ready.empty?
      unit = ready.shift
      ordered << unit

      outgoing[unit.key].sort_by { |key| unit_by_key.fetch(key).position }.each do |dependent_key|
        incoming[dependent_key].delete(unit.key)
        ready << unit_by_key.fetch(dependent_key) if incoming[dependent_key].empty?
      end
      ready.sort_by!(&:position)
    end

    ordered + units.reject { |unit| ordered.include?(unit) }
  end

  def dependency_order(jobs)
    by_id = jobs.index_by(&:id)
    original_index = jobs.each_with_index.to_h
    incoming = Hash.new { |hash, key| hash[key] = Set.new }
    outgoing = Hash.new { |hash, key| hash[key] = Set.new }

    jobs.each { |job| incoming[job.id] }
    jobs.each do |job|
      landing_queue_prerequisite_ids(job).each do |prerequisite_id|
        next unless by_id.key?(prerequisite_id)

        outgoing[prerequisite_id] << job.id
        incoming[job.id] << prerequisite_id
      end
    end

    ready = jobs.select { |job| incoming[job.id].empty? }
                .sort_by { |job| original_index.fetch(job) }
    ordered = []

    until ready.empty?
      job = ready.shift
      ordered << job

      outgoing[job.id].sort_by { |dependent_id| original_index.fetch(by_id.fetch(dependent_id)) }.each do |dependent_id|
        incoming[dependent_id].delete(job.id)
        ready << by_id.fetch(dependent_id) if incoming[dependent_id].empty?
      end
      ready.sort_by! { |ready_job| original_index.fetch(ready_job) }
    end

    ordered + jobs.reject { |job| ordered.include?(job) }
  end

  def landing_queue_prerequisite_ids(job)
    ids = []
    ids << job.parent_job_id if job.parent_job_id.present?
    job.dependencies.each do |dependency|
      next if job.dependencies_overridden_at.present?
      next if dependency.pending? || dependency.depends_on_job_id.blank?

      ids << dependency.depends_on_job_id
    end
    ids.uniq
  end

  def transitive_blocker_jobs_for(jobs, unit_job_ids)
    seen_ids = Set.new
    blocker_ids = Set.new
    pending_ids = jobs.flat_map { |job| landing_queue_prerequisite_ids(job) }.uniq

    until pending_ids.empty?
      batch_ids = pending_ids - seen_ids.to_a
      break if batch_ids.empty?

      seen_ids.merge(batch_ids)
      dependencies = Job.where(id: batch_ids)
                        .includes(:repository, :epic, :parent_job, dependencies: [ :depends_on_job, :depends_on_epic ])
                        .to_a
      dependencies.each do |dependency|
        blocker_ids << dependency.id if dependency_blocker?(dependency, unit_job_ids)
        pending_ids.concat(landing_queue_prerequisite_ids(dependency))
      end
    end

    blocker_ids.merge(unapproved_epic_sibling_blocker_ids_for(jobs, unit_job_ids))

    dependency_order(Job.where(id: blocker_ids.to_a)
                        .includes(:repository, :epic, :parent_job, dependencies: [ :depends_on_job, :depends_on_epic ])
                        .to_a)
  end

  def unapproved_epic_sibling_blocker_ids_for(jobs, unit_job_ids)
    epic_ids = jobs.map(&:epic_id).compact.uniq
    return [] unless epic_ids.one?

    epic_id = epic_ids.first
    Job.where(epic_id: epic_id)
       .where.not(id: unit_job_ids.to_a)
       .where.not(state: %w[ approved closed ])
       .order(:id)
       .pluck(:id)
  end

  def dependency_blocker?(job, unit_job_ids)
    !unit_job_ids.include?(job.id) && !job.closed?
  end

  def dependency_edges_for(jobs)
    job_ids = jobs.map(&:id).to_set
    jobs.flat_map do |job|
      landing_queue_prerequisite_ids(job).filter_map do |prerequisite_id|
        next unless job_ids.include?(prerequisite_id)

        { from_job_id: prerequisite_id, to_job_id: job.id }
      end
    end.uniq
  end

  def start_ready_epic_sibling_jobs!
    epic_ids = Job.approved.where.not(epic_id: nil).distinct.pluck(:epic_id)
    return if epic_ids.blank?

    # Deliberately no :workflows preload: the wakeup finds its queued workflows
    # through a targeted WorkUnitMember query, so loading every historical
    # workflow per Job only grows cost with history.
    Job.queued
       .where(epic_id: epic_ids)
       .includes(:repository, dependencies: [ :depends_on_job, :depends_on_epic ])
       .find_each(&:start_pending_workflows_if_dependencies_satisfied!)
  end

  def exhausted_job_ids(groups)
    groups.each_with_object(Set.new) do |(definition, jobs), ids|
      ids.merge(WorkEngine::RelaunchCircuit.open_job_ids(jobs.map(&:id), definition:))
    end
  end

  # Bundle eligibility is checked before the solo circuit, and the bundle
  # dispatcher checks its assembled members against the bundle definition.
  def landing_definition(job)
    merge_train_for_epic_child?(job) ? MergeTrainDispatcher::TRAIN_KIND : solo_definition(job)
  end

  def solo_definition(job)
    job.external_pr? ? "external_pr_merge" : "auto_merge"
  end

  def land(job)
    workflow = nil
    landed = false
    refresh_mergeability = false
    Job.transaction do
      job.lock!
      lane = WorkDefinitions.free_landing_lane_for(job, policy: delivery_policy_for(job))
      raise ActiveRecord::Rollback if lane.nil? && landing_lock_key_for(job)
      raise ActiveRecord::Rollback if active_landing_workflow_for_job?(job)
      raise ActiveRecord::Rollback unless job.approved?
      # This re-check is the race guard against state that changed since the
      # queue snapshot was taken (e.g. an urgent Job going active in between,
      # or an Epic sibling's state/PR checks changing) — it must see fresh
      # data, not whatever entries() cached earlier on this same instance.
      # Drop the memoized urgent-job, prerequisite-closure, and Epic caches before re-validating.
      @active_urgent_jobs_by_repository_id&.delete(job.repository_id)
      @transitive_landing_queue_prerequisite_ids_by_job_ids&.clear
      @epic_work_jobs_by_epic_id&.delete(job.epic_id) if job.epic_id
      raise ActiveRecord::Rollback unless blockage_for(job, consume_override: true)[:blocked_reason].blank?

      # Approval and merge-state polling are independent wakeups. Make the
      # final landing decision while holding the Job lock so cached evidence
      # that already requires a rebase cannot briefly create an auto_merge
      # WorkUnit before the poller dispatches that rebase. The poller remains
      # the sole owner of rebase selection and all of its guards.
      unless mergeability_admits_landing?(job)
        refresh_mergeability = true
        raise ActiveRecord::Rollback
      end

      job.landing_failure_reason = nil
      job.landing_failure_code = nil
      job.start_landing!
      job.save!
      work_kind = solo_definition(job)
      workflow = WorkUnits::Launcher.instantiate(
        kind: work_kind,
        job: job,
        artifacts: WorkDefinitions.landing_lane_artifacts(lane).presence
      )
      audit(job, "landing_queue: dispatching #{workflow.trigger_kind} #{workflow.slug}")
      WorkflowActivity.landing_workflow_dispatched!(job, workflow)
      landed = true
    end
    PollMergeStateJob.perform_later(job.id) if refresh_mergeability
    return unless landed

    WorkUnits::Launcher.start!(workflow)
    workflow
  rescue WorkUnits::Launcher::LockConflict
    # Another WorkUnit took the Job's lock between the queue snapshot and the
    # launch (the transaction above rolled back, including start_landing!).
    # That owner is already advancing the Job; retry on the next tick instead
    # of failing the whole queue pass.
    nil
  end

  def mergeability_admits_landing?(job)
    return true if job.external_pr?
    return false if mergeability_refresh_required?(job)

    state = job.github_mergeable_state
    return false if REBASE_REQUIRED_MERGEABLE_STATES.include?(state)

    true
  end

  def mergeability_refresh_required?(job)
    return false if job.external_pr?
    return true if job.mergeability_checked_at.blank?
    return true if job.mergeability_checked_at <= MERGEABILITY_RECHECK_DELAY.ago

    job.github_mergeable_state.blank? || job.github_mergeable_state == "unknown"
  end

  # Whether the landing slot `job` would occupy is already taken — keyed by
  # the Job's resolved delivery-track target ref (see
  # `WorkDefinitions.landing_lock_key_for`), not bare `repository_id`, so a
  # `hotfix` track landing straight to `main` doesn't contend with a
  # `default` track landing to `develop`. Two Jobs resolving to the same
  # branch still serialize exactly as before.
  def earlier_eligible_unit_for?(job)
    lock_key = landing_lock_key_for(job)
    own_unit_key = landing_unit_key(job)
    entries(Job.landing_queue.where(repository_id: job.repository_id)).each do |entry|
      return false if entry.landing_unit_key == own_unit_key
      next unless entry.eligible?
      return true if landing_lock_key_for(entry.job) == lock_key
    end
    false
  end

  # A landing is in progress for queue purposes only when every lane of the
  # Job's landing branch is occupied (with one lane: when the slot is).
  def landing_in_progress_for_job?(job)
    WorkDefinitions.landing_capacity_full?(job, policy: delivery_policy_for(job))
  end

  def landing_lane_keys_for(job)
    WorkDefinitions.landing_lane_keys_for(job, policy: delivery_policy_for(job))
  end

  # The lane keys the freshly dispatched unit actually holds, falling back to
  # the first lane when the unit holds none yet.
  def claimed_lane_keys(workflow, lane_keys)
    unit = workflow.respond_to?(:work_unit) ? workflow.work_unit : nil
    held = unit&.work_unit_locks&.active&.pluck(:lock_key).to_a & lane_keys
    held.presence || lane_keys.first(1)
  end

  def landing_lock_key_for(job)
    WorkDefinitions.landing_lock_key_for(job, policy: delivery_policy_for(job))
  end

  def active_landing_lock_keys
    WorkUnitLock
      .joins(:work_unit)
      .where(work_units: { state: WorkUnits::Ownership::ACTIVE_STATES, kind: WorkDefinitions.landing_lock_kinds })
      .where(released_at: nil)
      .distinct
      .pluck(:lock_key)
      .to_set
  end

  # Memoized per repository_id for the same reason
  # active_urgent_jobs_for_repository is (see comment there): DeliveryPolicy
  # shells out to read `.syrus.yml` from the repository's bare clone, and a
  # single entries()/call pass resolves the landing lock key for many Jobs
  # in the same repository. Not busted by reset_blockage_caches! — the
  # repository's delivery config doesn't change mid-tick, and re-reading it
  # on every race-guard re-check would defeat the point of caching it.
  def delivery_policy_for(job)
    @delivery_policies_by_repository_id ||= {}
    @delivery_policies_by_repository_id[job.repository_id] ||= DeliveryPolicy.for(repository: job.repository)
  end

  def landing_approval_satisfied?(job, approvals: nil)
    LandingApprovalGate.satisfied?(job, policy: delivery_policy_for(job), approvals:)
  end

  def release_main_health_blocked_landing_slots_for_repair_jobs!(queue_entries)
    queue_entries
      .select(&:eligible?)
      .map(&:job)
      .select { |job| BaseBranchHealth.repair_job?(job) }
      .flat_map { |job| release_main_health_blocked_landing_slots_for_repair!(job) }
  end

  def release_main_health_blocked_landing_slots_for_repair!(repair_job)
    return [] unless repair_job&.approved?

    release_blocked_landing_slots!(
      repository_id: repair_job.repository_id,
      except_job_id: repair_job.id,
      start_blocked_reason: StepDispatcher::MAIN_HEALTH_BLOCK_REASON,
      audit_reason: "so #{repair_job.slug} can repair broken main"
    )
  end

  def release_urgent_blocked_landing_slots_for_urgent_jobs!(queue_entries)
    queue_entries
      .select(&:eligible?)
      .map(&:job)
      .select { |job| job.priority == "urgent" }
      .flat_map { |job| release_urgent_blocked_landing_slots_for_urgent_job!(job) }
  end

  def release_urgent_blocked_landing_slots_for_urgent_job!(urgent_job)
    return [] unless urgent_job&.approved?

    active_blocked_landing_workflows(
      urgent_job.repository_id,
      except_job_id: urgent_job.id,
      start_blocked_reason: StepDispatcher::URGENT_BLOCK_REASON
    ).filter_map do |workflow|
      unit = workflow.work_unit
      unit.with_lock do
        unit.reload(lock: true)
        workflow.reload(lock: true)
        next unless unit.blocked? && unit.blocked_reason == StepDispatcher::URGENT_BLOCK_REASON
        next unless workflow.queued_landing_before_first_run?
        next unless unrelated_urgent_jobs_for(workflow.job.reload).any? { |job| job.id == urgent_job.id }
        next unless unit.work_unit_locks.active.where("lock_key LIKE ?", "#{WorkUnit::LANDING_LOCK_KEY_PREFIX}%").exists?

        unit.release_landing_locks!
        audit(workflow.job, "landing_queue: released #{workflow.slug}'s repository landing slot so urgent #{urgent_job.slug} can land first")
        workflow
      end
    end
  end

  def release_blocked_landing_slots!(repository_id:, except_job_id:, start_blocked_reason:, audit_reason:)
    released = []
    active_blocked_landing_workflows(repository_id, except_job_id: except_job_id, start_blocked_reason: start_blocked_reason).each do |workflow|
      Job.transaction do
        # The Workflow's ancestry, top down (NY40): cancelling a landing Job
        # locks them in that order, so this release could deadlock with it.
        blocked_job = workflow.job
        Lineage.lock!(workflow)
        blocked_job.reload(lock: true)
        workflow.reload(lock: true)
        next unless workflow.queued?
        next unless workflow.landing_workflow?
        next unless workflow_blocked_for_start_reason?(workflow, start_blocked_reason)
        next if workflow.first_step&.runs&.exists?
        next unless blocked_job.landing?

        # Parked, never failed: the Workflow stays queued with its start block
        # and only gives the repository slot back, as the urgent release does.
        unit = workflow.work_unit
        next unless unit&.work_unit_locks&.active&.where("lock_key LIKE ?", "#{WorkUnit::LANDING_LOCK_KEY_PREFIX}%")&.exists?

        unit.release_landing_locks!
        audit(
          blocked_job,
          "landing_queue: released #{workflow.trigger_kind} #{workflow.slug}'s repository landing slot #{audit_reason}"
        )
        released << workflow
      end
    end
    released
  end

  def active_blocked_landing_workflows(repository_id, except_job_id:, start_blocked_reason:)
    WorkUnit
      .joins(workflow: :job)
      .where(state: "blocked", blocked_reason: work_unit_blocked_reason_for(start_blocked_reason))
      .where(workflows: { state: Workflow::TriggerKind::ACTIVE_STATES, trigger_kind: WorkDefinitions.landing_workflow_kinds })
      .where(jobs: { repository_id: repository_id, state: "landing" })
      .where.not(jobs: { id: except_job_id })
      .includes(:workflow)
      .order(:id)
      .map(&:workflow)
  end

  def workflow_blocked_for_start_reason?(workflow, start_blocked_reason)
    WorkUnits::StartBlock.for(workflow).blocked_for?(start_blocked_reason)
  end

  def work_unit_blocked_reason_for(start_blocked_reason)
    WorkUnits::StartBlock.work_unit_reason_for(start_blocked_reason)
  end

  def active_landing_workflow_for_job?(job)
    WorkUnits::Ownership.active_for_job_kind?(job, WorkDefinitions.landing_work_unit_kinds)
  end

  def merge_train_for_epic_child?(job)
    job.epic_id.present?
  end

  # Parallels merge_train_for_epic_child?: once enough same-tier, same-owner
  # epicless own-PR candidates exist for the repo, the Job lands only as
  # part of JobBundleDispatcher's bundle rather than racing for the landing
  # slot on its own. A single ready candidate falls through to the ordinary
  # per-Job auto_merge path (LandingBundleAssembler::Scopes::PriorityTier::MIN_BUNDLE_SIZE).
  # Uses #ready_for_job? (not #ready_for_priority?) so a Job is only blocked
  # on a bundle from its own effective owner/priority partition. Jobs outside
  # the current bundle cap still wait here: otherwise they could bypass their
  # partition's ready bundle and consume the repository landing slot solo.
  def bundle_eligible_epicless_job?(job)
    return false unless Feature.epicless_job_bundling_enabled?
    return false if job.epic_id.present? || job.external_pr?

    LandingBundleAssembler.ready_for_job?(job)
  end

  def blockage_for(job, consume_override: false, approvals: nil, exhausted: nil, rebase_exhausted: nil)
    if job.landing?
      return blocked({ key: "landing_paused" }) if job.user.landing_paused? || job.owner_user&.landing_paused?

      if (retry_after = active_landing_start_blocker_retry_after(job))
        return blocked({ key: "landing_start_blocked_retrying", params: { retry_at: retry_after.iso8601 } })
      end

      return { blocked_reason: nil, waiting_for: nil, waiting_for_jobs: [] }
    end
    return blocked({ key: "manual_pause" }) if job.manual_paused?
    override_applied = false
    result = catch(:landing_blocked) do
      check_blocker = lambda do |reason, waiting_for = nil, waiting_for_jobs: []|
        blockage = override_or_block(job, reason, waiting_for, waiting_for_jobs: waiting_for_jobs)
        throw(:landing_blocked, blockage) if blockage

        override_applied = true
      end

    check_blocker.call({ key: "landing_paused" }) if job.user.landing_paused? || job.owner_user&.landing_paused?
    if WorkGates.evaluate(job:, landing: true).vetoes.any?(&:landing?)
      check_blocker.call({ key: "landing_paused_main_broken" })
    end
    check_blocker.call({ key: "repository_archived" }) if job.repository.archived?
    if job.priority != "urgent" && unrelated_urgent_job_active_for_repository?(job)
      check_blocker.call({ key: "urgent_job_active" })
    end
    check_blocker.call({ key: "waiting_epic_release" }) if job.blocked_by_epic_before_execution?
    return blocked({ key: "approval_not_satisfied" }) unless landing_approval_satisfied?(job, approvals:)
    # Same idea, epicless: once a same-tier bundle is forming, keep the
    # Job in :approved with a clear reason instead of letting it try to
    # land solo — JobBundleDispatcher picks the group up atomically.
    check_blocker.call(epicless_bundle_wait_reason(job)) if bundle_eligible_epicless_job?(job)
    exhausted = WorkEngine::RelaunchCircuit.open?(job, definition: landing_definition(job)) if exhausted.nil?
    if exhausted
      return blocked({ key: "landing_repair_exhausted" })
    end
    if (retry_after = landing_start_blocker_retry_after(job) || transient_landing_retry_after(job))
      return blocked({ key: "landing_start_blocked_retrying", params: { retry_at: retry_after.iso8601 } })
    end
    # The last landing could not place a step on any live worker: do not
    # re-launch it until a worker with those capabilities is back.
    # The column check keeps this free for every other Job (no per-entry query).
    if job.landing_failure_code == LandingFailureCode::NO_CAPABLE_WORKER && LandingCapabilityHold.active_for([ job.id ])
      return blocked({ key: "waiting_for_capable_worker" })
    end
    # Don't burn a fail_landing cycle on a Job whose repo isn't set
    # up for auto-merge — that wipes the operator's approval without
    # surfacing the real misconfiguration. Keep the Job in :approved
    # with a clear blocked_reason; once the repo flips
    # auto_merge_enabled=true the queue picks it up immediately.
    check_blocker.call({ key: "auto_merge_not_enabled" }) unless job.auto_merge_enabled?
    # NY56 (B): a rule's approval does not land past a pending evidence
    # warning; dismissing it, or an operator override for exactly these
    # warnings, does.
    if job.approved_via_auto_rule? && (warning_ids = WorkflowWarning.holding_automation_ids(job)).any?
      check_blocker.call({ key: "evidence_warning_pending", params: { warning_ids: warning_ids } })
    end
    attention_blocker_key = ATTENTION_BLOCKER_KEYS[job.needs_attention_reason]
    check_blocker.call({ key: attention_blocker_key }) if attention_blocker_key
    return blocked({ key: "missing_pull_request" }) if job.pr_number.blank? && job.external_pr_number.blank?
    if job.epic
      unapproved_siblings = unapproved_epic_siblings(job)
      check_blocker.call({ key: "waiting_epic_siblings" }, waiting_for_jobs: unapproved_siblings) if unapproved_siblings.any?
    end
    # Surface a specific reason when a ci_failure workflow is the active one, so
    # operators can distinguish "agent is fixing CI" from other in-progress workflow types.
    # One pluck covers both checks instead of two separate EXISTS round trips per Job.
    active_trigger_kinds = active_trigger_kinds_for(job)
    if active_trigger_kinds.include?("ci_failure")
      check_blocker.call({ key: "ci_failure_in_progress", params: { slug: job.slug } })
    end
    check_blocker.call({ key: "queued_in_bundle" }) if active_unit_kinds_for(job).include?("job_bundle")
    check_blocker.call({ key: "active_workflow" }) if active_trigger_kinds.any?
    # Block on failing or pending PR check-run state cached by PollPullRequestJob.
    # nil / "unknown" / "passing" allow landing; only "failing" and "pending" hold.
    #
    # pr_check_gate = "none" opts out of the whole PR-check gate. The signal keeps
    # flowing -- PollPullRequestJob still caches the state and still feeds
    # target health and main-branch repair -- it just stops deciding whether a
    # Job may land.
    #
    # Worth opting out when a repository's own graders already cover what its CI
    # runs: the gate then adds no coverage and can only disagree. The two run in
    # different environments, and a difference as small as a Node version is
    # enough to have a CI job red and its equivalent grader green on the same
    # commit -- at which point the gate is a second opinion from a narrower
    # suite, deciding whether work may land. A deployment whose graders cannot
    # run everything locally should leave it on; that is what it is for.
    #
    # Under this gate an approved Epic child repairs its own CI instead of
    # waiting for the merge train (see
    # PollPullRequestJob#ci_repair_deferred_to_epic_merge_train?): the train
    # cannot start while the member is held here, so deferring the repair to it
    # deadlocked the Epic.
    if job.repository.pr_checks_gate_landing?
      if no_effective_ci_repair?(job) && job.pr_checks_state.in?(%w[failing pending])
        return blocked({ key: "ci_repair_no_effective_change", params: { slug: job.slug } })
      end
      case job.pr_checks_state
      when "failing"
        # A failing check is only this Job's problem when it is not already
        # failing on the base. An inherited failure still holds the Job -- name
        # matching is too coarse to prove innocence (one "rspec" check can be red
        # on main for spec A and red here for A *and* B) -- but it is a different
        # situation and says so, and unlike an own failure the operator can
        # override it. Blocking both identically is what left 33 Jobs looking
        # equally guilty while main was broken.
        attribution = PrCheckAttribution.for(job)
        if attribution.inherited?
          if inherited_pr_check_evidence_stale?(job, attribution)
            trigger_pr_check_consistency_refresh(job, attribution)
            check_blocker.call(
              {
                key: "pr_checks_failing_base_stale",
                params: { slug: job.slug, checks: attribution.failing_names.join(", "), base_sha: attribution.base_sha }
              }
            )
          end

          trigger_main_repair_for_inherited_pr_checks(job, attribution)
          # Repositories whose check names are granular enough that "same check
          # name" really does mean "same failure" can opt out of this hold and keep
          # landing while main is red. Note this only clears the *checks* gate --
          # execution falls through to the remaining ones (mergeability, rebase
          # cap, epic siblings, parent, dependencies) rather than declaring the Job
          # landable, which returning an empty blockage here would wrongly do.
          unless job.repository.land_on_inherited_check_failure?
            check_blocker.call({ key: "pr_checks_failing_inherited", params: { slug: job.slug, checks: attribution.failing_names.join(", ") } })
          end
        else
          if attribution.unknown? && attribution.failing_names.any?
            trigger_main_health_poll_for_unknown_pr_check_attribution(job, attribution)
            check_blocker.call(
              {
                key: "pr_checks_failing_base_unknown",
                params: { slug: job.slug, checks: attribution.failing_names.join(", "), reason: attribution.reason }
              }
            )
          end

          return blocked({ key: "pr_checks_failing", params: { slug: job.slug } })
        end
      when "pending"
        return blocked({ key: "pr_checks_pending", params: { slug: job.slug } })
      end
    end
    check_blocker.call(MERGEABILITY_WAIT_REASON) if waiting_for_github_mergeability?(job)
    check_blocker.call({ key: "waiting_github_mergeability_noop" }) if RebaseLoopGuard.waiting_after_noop?(job)
    check_blocker.call({ key: "rebase_cap_reached" }) if RebaseAttemptGuard.blocking_landing?(job, exhausted: rebase_exhausted)
    if job.epic
      if (blocker = ci_failure_workflow_epic_sibling(job))
        check_blocker.call({ key: "ci_failure_in_progress", params: { slug: blocker.slug } }, waiting_for_jobs: [blocker])
      end
      # Honours the same switch as the Job's own checks above: a single sibling
      # with red or pending checks holds the entire Epic, so leaving this gate
      # on would make opting out a no-op for exactly the Jobs it matters for.
      if job.repository.pr_checks_gate_landing? && (check_issue = pr_checks_unclean_epic_sibling(job))
        check_key = no_effective_ci_repair?(check_issue[:sibling]) ? "ci_repair_no_effective_change" :
          (check_issue[:label] == "failing" ? "pr_checks_failing" : "pr_checks_pending")
        return blocked({ key: check_key, params: { slug: check_issue[:sibling].slug } }, waiting_for_jobs: [check_issue[:sibling]])
      end
    end

    parent = job.parent_job
    if parent && !stack_parent_satisfied_for_landing?(job, parent)
      check_blocker.call({ key: "waiting_to_merge", params: { slug: parent.slug } }, parent)
    end

    dependency = job.dependencies_overridden_at.present? ? nil : unmerged_dependency(job)
    if dependency
      if dependency.depends_on_epic_id.present?
        check_blocker.call({ key: "waiting_epic_to_complete", params: { number: dependency.depends_on_epic.number } }, dependency.depends_on_epic)
      else
        waiting = dependency.pending? ? dependency.unresolved_slug : dependency.depends_on_job
        check_blocker.call(dependency_wait_reason(dependency, waiting), waiting)
      end
    end

    # Epic children never land via the per-Job path. Keep this generic
    # reason last so actionable member and sibling blockers remain visible,
    # and so MergeTrainDispatcher can reject a train containing them.
    check_blocker.call({ key: "waiting_epic_merge_train" }) if merge_train_for_epic_child?(job)

    # Last, so any actionable reason above wins. Not overridable: an override
    # cannot make GitHub call the PR mergeable, and `land` would still roll
    # back on mergeability_admits_landing?.
    if (slot_wait = rebase_slot_wait_reason(job))
      return blocked(slot_wait)
    end

    { blocked_reason: nil, waiting_for: nil, waiting_for_jobs: [] }
    end

    consume_landing_blocker_override(job) if override_applied && consume_override && result[:blocked_reason].blank?
    result
  end

  def override_or_block(job, reason, waiting_for = nil, waiting_for_jobs: [])
    return blocked(reason, waiting_for, waiting_for_jobs: waiting_for_jobs) unless landing_blocker_override_matches?(job, reason)

    nil
  end

  def consume_landing_blocker_override(job)
    job.update_columns(landing_blocker_override_used_at: Time.current, updated_at: Time.current)
    audit(job, "landing_queue: one-shot override consumed for blocker #{job.landing_blocker_override_key}; reason=#{job.landing_blocker_override_reason}")
  end

  # An override is one operator decision about one blocker instance: its key
  # and its parameters (which Job's CI repair, which checks, which parent). A
  # different instance under the same key needs its own decision
  # (formal/SyrusModel/LandingOverride.lean).
  def landing_blocker_override_matches?(job, reason)
    key = reason[:key].to_s
    return false if key.in?(LandingBlockerOverride::NON_OVERRIDABLE_KEYS)
    return false if job.landing_blocker_override_used_at.present?
    return false unless job.landing_blocker_override_key.to_s == key

    LandingBlockerOverride.params_for(reason) == LandingBlockerOverride.normalize_params(job.landing_blocker_override_params)
  end

  def blocked(reason, waiting_for = nil, waiting_for_jobs: [])
    { blocked_reason: reason, waiting_for: waiting_for, waiting_for_jobs: waiting_for_jobs }
  end

  def trigger_main_repair_for_inherited_pr_checks(job, attribution)
    repository = job.repository
    return unless job.effective_base_branch == repository.default_branch
    return unless repository.main_branch_health_enabled?
    return unless repository.main_branch_repair_enabled?
    return if attribution.base_sha.blank?

    if repository.ci_health_broken? && repository.last_ci_evaluated_sha == attribution.base_sha
      BaseBranchHealth.ensure_repair!(repository)
      return
    end

    repository.update!(
      ci_health: "broken",
      last_health_checked_sha: attribution.base_sha,
      last_ci_evaluated_sha: attribution.base_sha
    )
    BaseBranchHealth.health_changed!(repository.reload)
  end

  def trigger_main_health_poll_for_unknown_pr_check_attribution(job, attribution)
    repository = job.repository
    return unless repository.main_branch_health_enabled?

    Rails.logger.info(
      "[LandingQueueProcessor] #{job.slug} PR checks are failing, but base attribution is #{attribution.reason}; " \
      "requesting main-health poll for #{repository.slug}"
    )
    BaseBranchHealth.poll_later(repository.id)
  end

  def inherited_pr_check_evidence_stale?(job, attribution)
    repository = job.repository
    return false unless job.effective_base_branch == repository.default_branch
    return false unless repository.main_branch_health_enabled?
    return false unless repository.ci_health_healthy?
    return false if attribution.base_sha.blank?

    repository.last_ci_evaluated_sha.present? && repository.last_ci_evaluated_sha != attribution.base_sha
  end

  def trigger_pr_check_consistency_refresh(job, attribution)
    Rails.logger.info(
      "[LandingQueueProcessor] #{job.slug} PR checks look inherited from stale base #{attribution.base_sha}; " \
      "refreshing main health and mergeability before final blocker decision"
    )
    BaseBranchHealth.poll_later(job.repository_id)
    PollRebaseJob.enqueue_manual_check(job.id)
  end

  # An approved Job whose PR GitHub reports behind or dirty cannot land
  # (mergeability_admits_landing? refuses, so `land` rolls back) until
  # PollMergeStateJob rebases it, and the poller declines while every rebase
  # slot of the repository is held by runnable work. Without a name for that
  # wait the Job sat in the queue with no reason at all
  # (formal/SyrusModel/ApprovedProgress.lean). Stale mergeability evidence is
  # still evidence the PR needs a rebase; the merge-state poll refreshes it.
  def rebase_slot_wait_reason(job)
    return nil if job.external_pr?
    return nil unless REBASE_REQUIRED_MERGEABLE_STATES.include?(job.github_mergeable_state.to_s)

    held = RebaseWorkflowSelector.active_in_repository(job.repository).count
    cap = PollRebaseJob::CONCURRENT_REBASES_PER_REPO
    return nil if held < cap

    { key: REBASE_SLOT_WAIT_KEY, params: { held: held, cap: cap } }
  end

  def waiting_for_github_mergeability?(job)
    return false unless AutoMergeGate::TRANSIENT_MERGEABLE_STATES.include?(job.github_mergeable_state.to_s)
    return false if job.local_mergeable == false
    return false if job.mergeability_checked_at.blank?

    job.mergeability_checked_at > MERGEABILITY_RECHECK_DELAY.ago
  end

  def landing_start_blocker_retry_after(job)
    return unless job.landing_failure_kind&.landing_start_blocker?

    workflow = job.workflows
      .where(trigger_kind: WorkDefinitions.landing_workflow_kinds)
      .reorder(id: :desc)
      .detect { |wf| WorkUnits::StartBlock.for(wf).landing_start_blocker? }
    retry_after = workflow ? WorkUnits::StartBlock.for(workflow).next_check_at : nil
    retry_after if retry_after&.future?
  end

  # A transient landing failure keeps the Job approved and lets the next pass
  # relaunch it, which is right for a GitHub blip and wrong for a cause that
  # outlives the pass: a production Job relaunched its landing 46 times in
  # eight hours, every one a full prepare that failed the same way on a
  # worker missing a native library. Back off by how many landings have
  # failed since the Job was approved, so a blip still retries at once and a
  # persistent cause costs one attempt an hour.
  TRANSIENT_LANDING_BACKOFFS = [ 0, 0, 10.minutes, 30.minutes, 1.hour ].freeze

  def transient_landing_retry_after(job)
    return unless job.landing_failure_code == LandingFailureCode::TRANSIENT_BLOCKER

    failed = job.workflows
      .where(trigger_kind: WorkDefinitions.landing_workflow_kinds, state: "failed")
      .where.not(finished_at: nil)
    failed = failed.where("finished_at > ?", job.approved_at) if job.approved_at
    count = failed.count
    return if count.zero?

    backoff = TRANSIENT_LANDING_BACKOFFS[[ count, TRANSIENT_LANDING_BACKOFFS.size ].min - 1]
    return if backoff.zero?

    retry_after = failed.maximum(:finished_at) + backoff
    retry_after if retry_after.future?
  end

  def active_landing_start_blocker_retry_after(job)
    workflow_ids = WorkUnits::Ownership.active_workflow_ids([ job.id ], kinds: WorkDefinitions.landing_work_unit_kinds).to_a
    workflow = Workflow
      .where(id: workflow_ids)
      .where(trigger_kind: WorkDefinitions.landing_workflow_kinds)
      .order(id: :desc)
      .detect { |wf| WorkUnits::StartBlock.for(wf).landing_start_blocker? }
    retry_after = workflow ? WorkUnits::StartBlock.for(workflow).next_check_at : nil
    retry_after if retry_after&.future?
  end

  def parse_time(value)
    Time.iso8601(value.to_s)
  rescue ArgumentError, TypeError
    nil
  end

  # Generalized from "is a single urgent Job active" to "does the active
  # landing unit for this repo contain an urgent-priority member" so an
  # urgent epicless bundle (grouped under one job_bundle: landing unit,
  # never mixed-tier per LandingBundleAssembler's priority-tier scope) preempts non-urgent Jobs the
  # same way a lone urgent Job always has. Grouping (rather than checking
  # each urgent Job individually) matters once landing units exist: if
  # `job` is a direct or transitive prerequisite for *any* member of an active urgent unit,
  # the whole unit is "related" and must not block `job` — blocking it
  # would deadlock the unit against its own prerequisite.
  def unrelated_urgent_job_active_for_repository?(job)
    unrelated_urgent_jobs_for(job).any?
  end

  def transitive_landing_queue_prerequisite_ids(jobs)
    cache_key = jobs.map(&:id).sort
    @transitive_landing_queue_prerequisite_ids_by_job_ids ||= {}
    @transitive_landing_queue_prerequisite_ids_by_job_ids[cache_key] ||= begin
      prerequisite_ids = Set.new
      pending_ids = jobs.flat_map { |candidate| landing_queue_prerequisite_ids(candidate) }.uniq

      until pending_ids.empty?
        batch_ids = pending_ids - prerequisite_ids.to_a
        break if batch_ids.empty?

        prerequisite_ids.merge(batch_ids)
        Job.where(id: batch_ids).includes(:dependencies).find_each do |prerequisite|
          pending_ids.concat(landing_queue_prerequisite_ids(prerequisite))
        end
      end

      prerequisite_ids
    end
  end

  # Memoized per repository_id so a single entries()/refresh_snapshot! pass
  # over many Jobs in the same repository issues this query once instead of
  # once per Job (LandingQueueProcessor.new is instantiated fresh per class-
  # method call, and reset_blockage_caches! clears this at the top of every
  # entries() call, so the cache never leaks stale state across separate
  # snapshots — see #call, which reuses one instance across two entries()
  # passes with Job state changes in between).
  def active_urgent_jobs_for_repository(repository_id)
    @active_urgent_jobs_by_repository_id ||= {}
    @active_urgent_jobs_by_repository_id[repository_id] ||= UrgentWorkGate.progressing(
      Job
        .where(repository_id: repository_id, priority: "urgent")
        .where(state: URGENT_ACTIVE_STATES)
        .to_a
    )
  end

  # `waiting_epicless_bundle` alone said nothing about why the bundle was not
  # forming: with free landing lanes and a dozen approved Jobs the queue sat
  # idle for over an hour and the dispatcher's own blocker -- computed on
  # every pass -- was visible nowhere. Carry it on the entry.
  def epicless_bundle_wait_reason(job)
    detail = epicless_bundle_blocker_for(job.repository)
    { key: "waiting_epicless_bundle", params: ({ detail: detail } if detail.present?) }.compact
  end

  # The dispatcher's readiness checks read the landing queue themselves, so
  # this must not recurse into another blocker computation.
  def epicless_bundle_blocker_for(repository)
    return nil if Thread.current[:syrus_epicless_bundle_blocker_in_progress]

    @epicless_bundle_blocker_by_repository_id ||= {}
    cache = @epicless_bundle_blocker_by_repository_id
    return cache[repository.id] if cache.key?(repository.id)

    begin
      Thread.current[:syrus_epicless_bundle_blocker_in_progress] = true
      cache[repository.id] = JobBundleDispatcher.blocker_reason(repository).presence
    rescue StandardError => e
      Rails.logger.warn("[LandingQueueProcessor] bundle blocker unavailable for #{repository.slug}: #{e.class}: #{e.message}")
      cache[repository.id] = nil
    ensure
      Thread.current[:syrus_epicless_bundle_blocker_in_progress] = nil
    end
  end

  def reset_blockage_caches!
    @epicless_bundle_blocker_by_repository_id = {}
    @active_urgent_jobs_by_repository_id = {}
    @transitive_landing_queue_prerequisite_ids_by_job_ids = {}
    @epic_work_jobs_by_epic_id = {}
  end

  # Memoized per epic_id for the same reason active_urgent_jobs_for_repository
  # is: entries() calls blockage_for once per Job, and an Epic's children each
  # re-query the same sibling set. Without this, a K-child Epic issues this
  # query K times per entries() pass (once per sibling-facing check, per
  # child) instead of once total. Cleared at the top of every entries() call
  # via reset_blockage_caches!, and busted per-epic in land()'s race-guard
  # re-check for the same reason active_urgent_jobs_by_repository_id is.
  def epic_sibling_jobs(job)
    @epic_work_jobs_by_epic_id ||= {}
    @epic_work_jobs_by_epic_id[job.epic_id] ||= job.epic.work_jobs.order(:id).to_a
  end

  def unapproved_epic_siblings(job)
    epic_sibling_jobs(job)
      .reject { |sibling| sibling.id == job.id }
      .reject { |sibling| sibling.state.in?(%w[ approved landing closed ]) }
  end

  def stack_parent_satisfied_for_landing?(job, parent)
    return true if merged?(parent)

    job.epic_id.present? && parent.epic_id == job.epic_id && (parent.approved? || parent.landing?)
  end

  def ci_failure_workflow_epic_sibling(job)
    siblings = epic_sibling_jobs(job).reject { |sibling| sibling.id == job.id }
    return nil if siblings.empty?

    active_trigger_kinds_by_job_id = WorkUnits::Ownership.active_trigger_kind_lists_by_job_id(siblings.map(&:id))
    siblings.find { |sibling| active_trigger_kinds_by_job_id[sibling.id].to_a.include?("ci_failure") }
  end

  def pr_checks_unclean_epic_sibling(job)
    siblings = epic_sibling_jobs(job).reject { |sibling| sibling.id == job.id || sibling.closed? }

    failing = siblings.find do |sibling|
      sibling.pr_checks_state == "failing" && !tolerated_inherited_pr_checks?(sibling)
    end
    return { sibling: failing, label: "failing" } if failing

    pending_sibling = siblings.find { |sibling| sibling.pr_checks_state == "pending" }
    return { sibling: pending_sibling, label: "pending" } if pending_sibling

    nil
  end

  # A sibling's failing checks hold the rest of its Epic only when the failure
  # is the sibling's own. The per-Job gate already draws that line -- it
  # classifies through PrCheckAttribution and, for a repository that opted into
  # `land_on_inherited_check_failure`, lets an inherited failure through -- but
  # this path read raw `pr_checks_state` and blocked regardless.
  #
  # So one broken default branch held every member of every Epic: twenty Jobs
  # whose checks were all `every_failing_check_also_failing_on_base`, each
  # blocked under the OWN-failure reason key and each naming a different member
  # as the culprit, in pairs that pointed at each other. Nothing in that set was
  # at fault and nothing in it could move.
  #
  # Memoized per tick: attribution queries MainBranchHealth::HealthCheck, and siblings
  # repeat across every member of an Epic, so an un-memoized call is quadratic
  # in Epic size.
  def tolerated_inherited_pr_checks?(sibling)
    return false unless sibling.repository&.land_on_inherited_check_failure?

    @tolerated_inherited_pr_checks ||= {}
    return @tolerated_inherited_pr_checks[sibling.id] if @tolerated_inherited_pr_checks.key?(sibling.id)

    @tolerated_inherited_pr_checks[sibling.id] = PrCheckAttribution.for(sibling).inherited?
  end

  def no_effective_ci_repair?(job)
    job.landing_failure_reason.to_s.start_with?(PollPullRequestJob::NO_EFFECTIVE_CI_REPAIR_REASON)
  end

  def preload_active_trigger_kinds(jobs)
    job_ids = jobs.map(&:id)
    @active_trigger_kinds_by_job_id = if job_ids.empty?
      {}
    else
      WorkUnits::Ownership.active_trigger_kind_lists_by_job_id(job_ids)
    end
  end

  def preload_active_unit_kinds(jobs)
    job_ids = jobs.map(&:id)
    @active_unit_kinds_by_job_id = if job_ids.empty?
      {}
    else
      WorkUnits::Ownership.active_unit_kind_lists_by_job_id(job_ids)
    end
  end

  def active_trigger_kinds_for(job)
    if defined?(@active_trigger_kinds_by_job_id) && @active_trigger_kinds_by_job_id
      return Array(@active_trigger_kinds_by_job_id[job.id])
    end

    WorkUnits::Ownership.active_trigger_kind_lists_by_job_id([ job.id ]).fetch(job.id, [])
  end

  def active_unit_kinds_for(job)
    if defined?(@active_unit_kinds_by_job_id) && @active_unit_kinds_by_job_id
      return Array(@active_unit_kinds_by_job_id[job.id])
    end

    WorkUnits::Ownership.active_unit_kind_lists_by_job_id([ job.id ]).fetch(job.id, [])
  end

  def merged?(job)
    job.closed? && job.closure_reason == "pr_merged"
  end

  def unmerged_dependency(job)
    job.dependencies.includes({ depends_on_job: [ :repository, :deployment_stage_statuses ] }, :depends_on_epic).find do |dependency|
      dependency.pending? || !dependency.dependency_succeeded?
    end
  end

  def dependency_label(waiting)
    return waiting if waiting.is_a?(String)

    waiting.slug
  end

  def dependency_wait_reason(dependency, waiting)
    slug = dependency_label(waiting)
    return { key: "waiting_for_landing", params: { slug: slug } } if dependency.satisfaction_mode == "landed"
    return { key: "waiting_to_merge", params: { slug: slug } } unless dependency.satisfaction_mode == "deployment_stage"

    params = {
      slug: slug,
      stage: dependency.required_deployment_stage_name
    }
    latest = App::DependencyGatePayload.for(dependency)[:latest_deployment_stage]
    params[:latest_stage] = latest[:label] || latest[:name] if latest
    { key: "waiting_for_deployment_stage", params: params.compact }
  end

  def audit(job, message)
    run = job.current_run
    return unless run

    JobLog.append!(run: run, chunk: message, kind: "system")
  end
end
