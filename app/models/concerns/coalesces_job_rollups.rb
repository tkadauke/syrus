# A state transition saves its record, and its callbacks and commit hooks
# save others: triaging a Job launches it, creating its Workflow, its Steps
# and its first Run, and every one of those saves sent the Job's rollup at
# once -- a launch sent eleven job.updated events, each dozens of queries.
# Background work has no request to coalesce them (App::JobRollupBroadcasts),
# so the event does: every rollup it causes, its commit hooks included, goes
# out once per Job, from the Job's final state, when the event returns.
module CoalescesJobRollups
  def aasm_fire_event(...)
    App::JobRollupBroadcasts.coalescing { super }
  end
end
