module App
  # Only the collection adapter loads evidence. Single records and grouped
  # state/reason tuples are classified without querying associations.
  module WorkStatus
    module_function

    def jobs_by_id(records, workflows: {}, snapshot: nil)
      snapshot ||= begin
        ids = records.filter_map { |record| record.id unless record.state.in?(%w[closed restricted]) }
        WorkUnits::Ownership.snapshot_for_job_ids(ids)
      end
      failed_dependencies = snapshot.blocked_job_ids(reasons: [ "dependency_failed" ], include_landing: true)
      paused = snapshot.blocked_job_ids(reasons: WorkUnit::PAUSE_BLOCKED_REASONS, include_landing: true)
      repairs = snapshot.active_repair_work_by_job_id
      landings = snapshot.active_landing_work_by_job_id
      lanes = snapshot.active_landing_lane_job_ids
      running = snapshot.running_job_ids

      records.to_h do |record|
        id = record.id
        status = job(
          record, workflow: workflows[id],
          blocked_reason: ("dependency_failed" if failed_dependencies.include?(id)),
          paused: paused.include?(id), repairing: repairs.key?(id),
          landing: (lanes.include?(id) if landings.key?(id)), running: running.include?(id)
        )
        [ id, status ]
      end
    end

    def job(record, workflow: nil, blocked_reason: nil, repairing: false, landing: nil, running: false, paused: false)
      return classify(record.state, record.closure_reason) if record.state.in?(%w[closed restricted])

      workflow_state = workflow&.state || record[:latest_workflow_state]
      trigger = workflow&.trigger_kind || record[:latest_workflow_trigger_kind]
      if workflow_state.in?(%w[queued running])
        repairing ||= WorkDefinitions.active_repair_work_kinds.include?(trigger)
        # An explicit false means the landing work is still waiting for its lane.
        landing = WorkDefinitions.landing_workflow_kinds.include?(trigger) if landing.nil?
        running ||= workflow_state == "running"
      end
      blocker = if blocked_reason == "dependency_failed"
        "dependency_failed"
      elsif record.landing_failure_reason.present?
        "landing_failed"
      elsif paused || record.manual_paused? || WorkUnits::StartBlock.pause_reason?(blocked_reason)
        "paused"
      end
      classify(record.state, record.closure_reason, blocker:, repairing:, landing:, running:)
    end

    def classify(state, reason = nil, blocker: nil, repairing: false, landing: false, running: false)
      state = state.to_s.presence || "unknown"
      return { state:, effective_state: state, outcome: nil } if state == "restricted"
      return closed(reason) if state == "closed"

      blocker ||= "failed" if state == "failed" && !repairing
      blocker ||= state if state.in?(%w[blocked_by_epic paused landing_failed dependency_failed])
      active = if repairing || state == "repairing"
        "repairing"
      elsif landing || state == "landing"
        "landing"
      elsif running && !state.in?(%w[coding triaging failed])
        "running"
      end
      { state:, effective_state: blocker || active || state, outcome: nil, blocker:, active_work: active }
    end

    def closed(reason)
      entry = Job::ClosureReason.find(Job::ClosureReason.normalize(reason))
      outcome, display = if entry&.success
        if Epic::MERGED_JOB_CLOSURE_REASONS.include?(entry.reason)
          %w[merged merged]
        else
          [ "success", entry.reason == "not_needed" ? "no_change_needed" : "completed" ]
        end
      elsif entry&.category == "gave_up"
        %w[gave_up gave_up]
      elsif entry&.category == "cancelled"
        %w[neutral cancelled]
      else
        [ "neutral", reason.to_s == "preempted" ? "preempted" : "closed" ]
      end
      { state: "closed", effective_state: display, outcome: }
    end

    def epic(state, landing:)
      active = landing && !state.in?(%w[done archived restricted])
      { state:, effective_state: active ? "landing" : state, outcome: state == "done" ? "success" : nil }
    end
  end
end
