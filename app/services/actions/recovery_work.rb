module Actions
  # Select identities before applying the picker limit. A queued Workflow
  # may still be waiting for its first Run, including after a failed start.
  class RecoveryWork
    def self.queued_runs
      Run.joins(step: :workflow).where(state: "queued", workflows: { state: %w[queued running] })
    end

    def self.waiting_workflows
      owners = WorkUnit.where(state: WorkUnits::Ownership::ACTIVE_STATES, kind: WorkDefinitions.first_class_work_unit_kinds)
      occupied = Run.joins(:step).where.not(steps: { position: 0 }).select("steps.workflow_id")
      retrying = AutoRetryAttempt.pending.where.not(run_id: nil).select(:run_id)
      busy = Run.active.or(Run.where(id: retrying)).select(:step_id)
      Workflow.where(state: "queued", id: owners.select(:workflow_id)).where.not(id: occupied)
        .joins(:steps).where(steps: { position: 0, state: "queued" }).where.not(steps: { id: busy })
    end

    def self.jobs
      Job.where(id: queued_runs.select(:job_id)).or(Job.where(id: waiting_workflows.select(:job_id)))
    end

    def self.dead_queues(job)
      runs = queued_runs.where(job_id: job.id).preload(:job, step: :workflow).index_by(&:id)
      return [] if runs.empty?

      DeadWorkerQueueDetector.call(run_ids: runs.keys).select do |row|
        run = runs[row.run_id]
        run && row.claim_state == "ready" && !RunQueueResolver.resolve(run:).sticky_resume
      end
    end
  end
end
