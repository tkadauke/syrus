class MaintenanceTaskRunJob < ApplicationJob
  queue_as :low_priority_maintenance

  limits_concurrency to: 1,
    key: ->(task_id, _chain_token = nil) { MaintenanceTask.find_by(id: task_id)&.concurrency_key || "maintenance_task:#{task_id}" },
    duration: 10.minutes,
    on_conflict: :discard

  def perform(task_id, chain_token = nil)
    task = MaintenanceTask.find_by(id: task_id)
    return unless task

    # Jobs enqueued before chain tokens were added have one argument. They
    # belong to the initial token and become stale after the first restart.
    MaintenanceTasks::Runner.new(task, chain_token: chain_token || 0, claim_owner: job_id).call
  end

  def operational_log_context
    { maintenance_task_id: arguments.first }
  end
end
