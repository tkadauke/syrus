class StackRebasePlanReconciler
  Result = Data.define(:status, :evidence) do
    def stopped? = status.in?(%w[rejected deferred])
    def recreate? = status == "rejected"
  end

  PLAN_KEYS = %w[job_id pr_number branch_name base_branch parent_job_id].freeze

  def self.call(workflow) = new(workflow).call

  def initialize(workflow)
    @workflow = workflow
  end

  def call
    result = nil

    Workflow.transaction do
      Lineage.lock!(workflow)
      workflow.reload(lock: true)
      recorded = entries(workflow.artifact(StackRebasePlan::STACK_ARTIFACT))
      live_artifacts = StackRebasePlan.artifacts_for(job: workflow.job, artifacts: workflow.artifacts)
      live = entries(live_artifacts[StackRebasePlan::STACK_ARTIFACT])
      incompatibility = incompatibility_for(recorded, live)

      if partially_materialized_epic?
        result = Result.new(
          status: "deferred",
          evidence: record!("deferred", recorded, live, "epic_not_fully_materialized")
        )
      elsif incompatibility
        result = Result.new(status: "rejected", evidence: record!("rejected", recorded, live, incompatibility))
      elsif recorded == live
        result = Result.new(status: "current", evidence: nil)
      else
        lock_error = expand_work_unit_ownership!(live)
        if lock_error
          result = Result.new(status: "rejected", evidence: record!("rejected", recorded, live, lock_error))
        else
          workflow.artifacts = live_artifacts.merge(
            "stack_rebase_plan_reconciliation" => evidence("refreshed", recorded, live, "linear_descendants_added")
          )
          workflow.save!
          workflow.work_unit&.work_intent&.update!(payload_artifacts: workflow.artifacts)
          result = Result.new(status: "refreshed", evidence: workflow.artifact("stack_rebase_plan_reconciliation"))
        end
      end
    end

    result
  end

  private

  attr_reader :workflow

  def entries(value)
    Array(value).map(&:deep_stringify_keys)
  end

  def incompatibility_for(recorded, live)
    return "topology_changed" unless live.length >= recorded.length

    recorded.each_with_index do |entry, index|
      candidate = live[index]
      return "topology_changed" unless candidate && entry.slice(*PLAN_KEYS) == candidate.slice(*PLAN_KEYS)

      recorded_head = entry["head_sha"].presence
      return "branch_head_changed" if recorded_head && candidate["head_sha"].presence != recorded_head
    end
    nil
  end

  def partially_materialized_epic?
    workflow.job.epic.present? && !workflow.job.epic.fully_materialized_for_stack_rebase?
  end

  def expand_work_unit_ownership!(live)
    unit = workflow.work_unit
    return "missing_work_unit" unless unit

    jobs = Job.where(id: live.map { |entry| entry["job_id"] }).index_by(&:id)
    ordered_jobs = live.filter_map { |entry| jobs[entry["job_id"]] }
    return "stack_member_missing" unless ordered_jobs.length == live.length

    lock_keys = unit.definition.lock_keys_for(job: workflow.job, member_jobs: ordered_jobs, artifacts: workflow.artifacts)
    lock_keys.each do |lock_key|
      next if unit.work_unit_locks.active.exists?(lock_key: lock_key)

      owner = WorkUnits::Ownership.active_unit_for_lock_key(lock_key)
      return "lock_owned_by_work_unit_#{owner.id}" if owner && owner.id != unit.id

      unit.work_unit_locks.create!(lock_key: lock_key)
    rescue ActiveRecord::RecordNotUnique
      return "lock_acquisition_race"
    end

    existing_ids = unit.work_unit_members.pluck(:job_id)
    ordered_jobs.each do |member_job|
      next if member_job.id.in?(existing_ids)

      unit.work_unit_members.create!(job: member_job, role: "member")
    end
    nil
  end

  def record!(status, recorded, live, reason)
    value = evidence(status, recorded, live, reason)
    workflow.set_artifact!("stack_rebase_plan_reconciliation", value)
    value
  end

  def evidence(status, recorded, live, reason)
    {
      "status" => status,
      "reason" => reason,
      "recorded_job_ids" => recorded.map { |entry| entry["job_id"] },
      "live_job_ids" => live.map { |entry| entry["job_id"] },
      "recorded_heads" => recorded.to_h { |entry| [ entry["job_id"].to_s, entry["head_sha"] ] },
      "live_heads" => live.to_h { |entry| [ entry["job_id"].to_s, entry["head_sha"] ] },
      "detected_at" => Time.current.iso8601
    }
  end
end
