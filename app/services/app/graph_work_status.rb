module App
  module GraphWorkStatus
    module_function

    # Keep graph rows narrow, including only the workflow evidence needed by WorkStatus.
    def jobs(scope)
      scope.select(:id, :issue_title, :state, :epic_id, :closure_reason, :manual_paused, :landing_failure_reason,
                   "#{Job.latest_workflow_snapshot_sql('state')} AS latest_workflow_state",
                   "#{Job.latest_workflow_snapshot_sql('trigger_kind')} AS latest_workflow_trigger_kind").to_a
    end

    def landing_ids(jobs, epic_ids)
      jobs.where(epic_id: epic_ids, state: "landing").distinct.pluck(:epic_id).to_set
    end
  end
end
