module App
  module GraphWorkStatus
    module_function

    # Keep graph rows narrow, including only the workflow evidence needed by WorkStatus.
    def jobs(scope)
      scope.select(:id, :issue_title, :state, :epic_id, :closure_reason, :manual_paused, :landing_failure_reason,
                   "#{Job.latest_workflow_snapshot_sql('state')} AS latest_workflow_state",
                   "#{Job.latest_workflow_snapshot_sql('trigger_kind')} AS latest_workflow_trigger_kind").to_a
    end

    def landing_ids(scope, epic_ids)
      members = jobs(scope.where(epic_id: epic_ids).where.not(state: "closed"))
      statuses = WorkStatus.jobs_by_id(members)
      members.filter_map { |job| job.epic_id if statuses.fetch(job.id)[:effective_state] == "landing" }.to_set
    end
  end
end
