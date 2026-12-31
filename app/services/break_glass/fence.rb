module BreakGlass
  module Fence
    def self.repairs
      WorkUnit.where(kind: Workflows::BreakGlassRepair.trigger_kind, state: WorkUnits::Ownership::ACTIVE_STATES)
    end

    def self.active_job_ids
      repairs.where(scope_type: "job").pluck(:scope_id).compact.to_set |
        WorkUnitMember.where(work_unit_id: repairs.select(:id)).pluck(:job_id).to_set
    end

    # Resolve each association once per batch. An aggregate intent can own
    # several units, each with multiple member Jobs and no Job scope.
    def self.job_sets(subjects)
      rows = subjects.map { |ids| ids.symbolize_keys.transform_values { |values| Array(values).compact.map(&:to_i) } }
      all = ->(key) { rows.flat_map { |row| row.fetch(key, []) }.uniq }
      owners = Hash.new { |hash, key| hash[key] = Set.new }
      # Run and Step issues may omit both the Workflow and the WorkUnit.
      # Walk up to the owning Workflow without expanding unrelated work
      # that happens to share its representative Job.
      runs = Run.where(id: all.call(:run_ids)).pluck(:id, :job_id, :step_id)
      steps = Step.where(id: all.call(:step_ids) | runs.map(&:last).compact).pluck(:id, :workflow_id)
      workflows = all.call(:workflow_ids) | steps.map(&:last).compact
      Workflow.where(id: workflows).pluck(:id, :job_id).each { |id, job| owners[[:workflow_ids, id]] << job }
      intents = all.call(:work_intent_ids)
      WorkIntent.where(id: intents, scope_type: "job").pluck(:id, :scope_id).each { |id, job| owners[[:work_intent_ids, id]] << job }
      units = WorkUnit.where(id: all.call(:work_unit_ids)).or(WorkUnit.where(work_intent_id: intents))
        .or(WorkUnit.where(workflow_id: workflows))
        .pluck(:id, :work_intent_id, :scope_type, :scope_id, :workflow_id)
      WorkUnitMember.where(work_unit_id: units.map(&:first)).pluck(:work_unit_id, :job_id).each do |id, job|
        owners[[:work_unit_ids, id]] << job
      end
      units.each do |id, intent, scope, job, workflow|
        members = owners[[:work_unit_ids, id]]
        members << job if scope == "job"
        owners[[:work_intent_ids, intent]].merge(members)
        owners[[:workflow_ids, workflow]].merge(members) if workflow
      end
      steps.each { |id, workflow| owners[[:step_ids, id]].merge(owners[[:workflow_ids, workflow]]) }
      runs.each do |id, job, step|
        owners[[:run_ids, id]] << job
        owners[[:run_ids, id]].merge(owners[[:step_ids, step]]) if step
      end
      rows.map do |row|
        jobs = row.fetch(:job_ids, []).to_set
        row.each { |key, ids| ids.each { |id| jobs.merge(owners.fetch([key, id], [])) } }
        jobs.delete(nil)
      end
    end

    def self.unfenced(issues)
      active = active_job_ids
      return issues if active.empty?

      jobs = job_sets(issues.map(&:affected_ids))
      issues.each_with_index.filter_map { |issue, index| issue if jobs[index].disjoint?(active) }
    end

    def self.plan_jobs(plan)
      target = "#{plan.target_type.underscore}_ids"
      ids = plan.affected_ids.stringify_keys
      ids[target] = Array(ids[target]) + [ plan.target_id ].compact
      ids["job_ids"] = Array(ids["job_ids"]) + [ plan.preconditions["repair_job_id"] ].compact
      ids["workflow_ids"] = Array(ids["workflow_ids"]) + [ plan.preconditions["keeper_workflow_id"] ].compact
      job_sets([ ids ]).sole
    end

    # The Job lock serializes reservation and mutation. Under REPEATABLE
    # READ, discovery before the lock may have pinned an older snapshot.
    def self.synchronize(job_ids, workflow: nil)
      job_ids = job_sets([ { job_ids:, workflow_ids: [ workflow.id ] } ]).sole if workflow
      return yield(false) if job_ids.empty?

      ApplicationRecord.transaction do
        jobs = Job.where(id: job_ids).order(:id).to_a
        if (train_id = workflow&.artifact("merge_train_id")).present? && (train = MergeTrain.find_by(id: train_id))
          train.epic&.lock!
          jobs |= LandingRetrier.lock_targets_for(train)
        end
        job_ids = jobs.map(&:id) | Lineage.train_member_jobs(Array(workflow)).map(&:first)
        if workflow
          Lineage.lock_all!([ *jobs, workflow ])
        else
          # Executor policies may need an intent outside the active Workflow
          # lineage. Stop at the shared reservation lock until the policy
          # knows which descendants it needs, in hierarchy order.
          epic_ids = jobs.filter_map(&:epic_id).uniq
          Epic.where(id: epic_ids).order(:id).lock.to_a if epic_ids.any?
          Job.where(id: job_ids).order(:id).lock.to_a
        end
        active = repairs.where(scope_type: "job", scope_id: job_ids).lock.exists? ||
          WorkUnitMember.joins(:work_unit).merge(repairs).where(job_id: job_ids).lock.exists?
        yield active
      end
    end

    # The caller holds the Job lineage through creation of the replacement
    # locks. Waiting units reacquire their keys on resume. Never displace an
    # executing unit or a second repair.
    def self.take_keys!(job)
      members = WorkUnitMember.where(job_id: job.id).select(:work_unit_id)
      units = WorkUnit.where(id: members).or(WorkUnit.where(scope_type: "job", scope_id: job.id))
        .where(state: WorkUnits::Ownership::ACTIVE_STATES)
        .order(:id).lock.to_a
      owner = units.find { |unit| unit.running? || ManualAgenticRun::REPAIR_KINDS.include?(unit.kind) }
      raise WorkUnits::Launcher::LockConflict.new(lock_key: "job:#{job.id}", work_unit: owner) if owner

      locks = WorkUnitLock.active.where(work_unit_id: units.map(&:id)).order(:lock_key).lock.to_a
      locks.each(&:release!)
      locks.map(&:lock_key)
    end
  end
end
