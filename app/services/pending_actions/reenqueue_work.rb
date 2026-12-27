module PendingActions
  class ReenqueueWork < Base
    action_key "reenqueue_work"

    def perform
      job = repair_action_job
      availability = Repairs::Availability.check(job, :reenqueue_work, workflow_id: payload["workflow_id"], run_id: payload["run_id"])
      precondition_moot!(availability.message, reason_code: availability.reason_code) unless availability.available?
      progress!("Finding queued work for #{job.slug}...")
      record = reenqueue!(job)
      progress!("Recording repair audit...")
      run = record.is_a?(Run) ? record : job.runs.reorder(created_at: :desc, id: :desc).first
      audit!("re-enqueued work via #{record_label(record)}", run: run)
      record
    end

    def execution_label
      "Re-enqueueing work..."
    end

    def validate_payload(errors)
      errors.add(:payload, "job_id is required") unless payload["job_id"].present?
      errors.add(:reason, "is required") if reason.blank?
      errors.add(:payload, "workflow_id must be an integer") if payload["workflow_id"].present? && !Integer(payload["workflow_id"], exception: false)
      errors.add(:payload, "run_id must be an integer") if payload["run_id"].present? && !Integer(payload["run_id"], exception: false)
    end

    def action_detail
      "job_id: #{payload["job_id"]}, workflow_id: #{payload["workflow_id"]}, run_id: #{payload["run_id"]}"
    end

    def presentation_label
      "Re-enqueue work for #{presentation_job_slug}"
    end

    def presentation_detail
      [
        payload["workflow_id"].presence&.then { |id| "Workflow: ##{id}" },
        payload["run_id"].presence&.then { |id| "Run: ##{id}" }
      ].compact.join(", ").presence
    end

    repairs_job!

    private

    def reenqueue!(job)
      run = target_run(job)
      return reenqueue_run!(run) if run

      workflow = target_workflow(job)
      raise ArgumentError, "workflow_id or run_id is required when the Job has no queued Run." unless workflow
      raise ArgumentError, "#{workflow.slug} is #{workflow.state}, not queued or running." unless workflow.queued? || workflow.running?

      queued_run = workflow.runs.where(state: "queued").reorder(created_at: :desc, id: :desc).first
      return reenqueue_run!(queued_run) if queued_run

      raise ArgumentError, "#{workflow.slug} is running but has no queued Run to re-enqueue." if workflow.running?
      first_step = workflow.first_step
      raise ArgumentError, "#{workflow.slug} has no first Step." unless first_step
      # A first Step reopened after its Run failed before starting keeps that
      # Run as history; it is still waiting for one, and starting it is the
      # repair. Any other earlier Run means the Workflow already started.
      unless first_step.awaiting_run? && workflow.runs.where.not(step_id: first_step.id).none?
        raise ArgumentError, "#{workflow.slug} already has Runs."
      end

      WorkUnits::Launcher.start!(workflow).run.tap do |started_run|
        raise ArgumentError, "#{workflow.slug} remained blocked and did not start." unless started_run
      end
    end

    def reenqueue_run!(run)
      raise ArgumentError, "Run not found." unless run
      raise ArgumentError, "#{run.slug} is #{run.state}, not queued." unless run.queued?
      raise ArgumentError, "Workflow is not active for #{run.slug}." unless run.workflow&.queued? || run.workflow&.running?

      progress!("Re-enqueueing #{run.slug}...")
      run.reenqueue!
      run
    end

    def target_run(job)
      if payload["run_id"].present?
        job.runs.find(payload["run_id"])
      else
        job.runs.where(state: "queued").reorder(created_at: :desc, id: :desc).first
      end
    end

    def target_workflow(job)
      active_workflows = job.active_runtime_workflows
      if payload["workflow_id"].present?
        workflow_id = Integer(payload["workflow_id"], exception: false)
        active_workflows.find { |workflow| workflow.id == workflow_id } ||
          raise(ActiveRecord::RecordNotFound, "Couldn't find active Workflow with 'id'=#{payload["workflow_id"]} for #{job.slug}")
      else
        active_workflows.max_by { |workflow| [ workflow.created_at || Time.at(0), workflow.id ] }
      end
    end

    def record_label(record)
      return record.slug if record.respond_to?(:slug)

      "#{record.class.name}##{record.id}"
    end
  end
end
