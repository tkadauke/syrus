module BreakGlass
  module Fence
    def self.active_job_ids
      repairs = WorkUnit.where(kind: Workflows::BreakGlassRepair.trigger_kind, state: WorkUnits::Ownership::ACTIVE_STATES)
      repairs.where(scope_type: "job").pluck(:scope_id).compact.to_set |
        WorkUnitMember.where(work_unit_id: repairs.select(:id)).pluck(:job_id).to_set
    end

    def self.covers_plan?(plan)
      fenced = active_job_ids
      return false if fenced.empty?

      target = "#{plan.target_type.underscore}_ids"
      ids = plan.affected_ids.stringify_keys
      covers?(ids.merge(target => Array(ids[target]) + [ plan.target_id ].compact), fenced:)
    end

    def self.covers?(affected_ids, fenced: active_job_ids)
      return false if fenced.empty?

      ids = affected_ids.symbolize_keys
      return true if Array(ids[:job_ids]).any? { |id| fenced.include?(id.to_i) }

      # Aggregate intents can have no Job scope of their own.
      units = WorkUnit.where(id: ids[:work_unit_ids] || [])
        .or(WorkUnit.where(work_intent_id: ids[:work_intent_ids] || []))
      return true if units.exists?(scope_type: "job", scope_id: fenced)
      return true if WorkUnitMember.where(job_id: fenced, work_unit_id: units.select(:id)).exists?
      return true if WorkIntent.exists?(id: Array(ids[:work_intent_ids]), scope_type: "job", scope_id: fenced)
      return true if Workflow.exists?(id: Array(ids[:workflow_ids]), job_id: fenced)
      return true if Step.joins(:workflow).exists?(id: Array(ids[:step_ids]), workflows: { job_id: fenced })

      Run.exists?(id: Array(ids[:run_ids]), job_id: fenced)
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
