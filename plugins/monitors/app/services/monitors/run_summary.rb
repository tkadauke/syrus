module Monitors
  # The compact JSON shape of a run: a row in the in-flight view, the last run
  # on a monitor's row, and the payload of a live update.
  module RunSummary
    def self.call(run, now: Time.current)
      progress = RunProgress.new(run, now: now)
      current = progress.current
      {
        id: run.id,
        state: run.state,
        trigger: run.trigger,
        monitor: run.monitor && { id: run.monitor_id, name: run.monitor.name },
        target: run.execution_target && { id: run.execution_target.id, name: run.execution_target.name },
        version_number: run.monitor_version&.number,
        worker_hostname: run.worker_hostname,
        queued_at: run.queued_at&.iso8601,
        started_at: run.started_at&.iso8601,
        finished_at: run.finished_at&.iso8601,
        elapsed_ms: progress.elapsed_ms,
        deadline_ms: progress.deadline_ms,
        completed_steps: progress.completed_steps,
        total_steps: progress.total_steps,
        current_step: current && current.to_h
      }
    end

    # The shape on a monitor's row in the list: no progress, only the facts
    # that identify the run and how it ended.
    def self.last_run(run)
      return nil unless run

      {
        id: run.id,
        state: run.state,
        trigger: run.trigger,
        started_at: run.started_at&.iso8601,
        finished_at: run.finished_at&.iso8601,
        duration_ms: run.started_at && run.finished_at ? ((run.finished_at - run.started_at) * 1000).round : nil
      }
    end
  end
end
