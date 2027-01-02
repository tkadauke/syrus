module PendingActions
  class ReenqueueWork < Base
    action_key "reenqueue_work"
    availability_operation :reconcile

    def perform
      job = repair_action_job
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
      validate_target(errors) if action.is_a?(PendingActions::ApiInvocation) && errors.empty?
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
      return validate_run!(run).then { reenqueue_run!(run) } if run

      workflow = target_workflow(job)
      raise PreconditionMoot.new("workflow_id or run_id is required when the Job has no queued Run.", reason_code: "no_queued_run") unless workflow
      raise PreconditionMoot.new("#{workflow.slug} is #{workflow.state}, not queued or running.", reason_code: "inactive_workflow") unless workflow.queued? || workflow.running?

      if payload["first_step_id"] && (!workflow.queued? || workflow.first_step&.id != payload["first_step_id"] || workflow.runs.active.exists?)
        raise PreconditionMoot.new(I18n.t("recovery_actions.stale"), reason_code: "workflow_already_started")
      end
      queued_run = workflow.runs.where(state: "queued").reorder(created_at: :desc, id: :desc).first
      return reenqueue_run!(queued_run) if queued_run && !payload["first_step_id"]

      raise PreconditionMoot.new("#{workflow.slug} is running but has no queued Run to re-enqueue.", reason_code: "no_queued_run") if workflow.running?
      first_step = workflow.first_step
      raise PreconditionMoot.new("#{workflow.slug} has no first Step.", reason_code: "missing_first_step") unless first_step
      # A first Step reopened after its Run failed before starting keeps that
      # Run as history; it is still waiting for one, and starting it is the
      # repair. Any other earlier Run means the Workflow already started.
      unless first_step.awaiting_run? && workflow.runs.where.not(step_id: first_step.id).none?
        raise PreconditionMoot.new("#{workflow.slug} already has Runs.", reason_code: "workflow_already_started")
      end

      WorkUnits::Launcher.start!(workflow).run.tap do |started_run|
        raise ArgumentError, "#{workflow.slug} remained blocked and did not start." unless started_run
      end
    end

    def reenqueue_run!(run)
      progress!("Re-enqueueing #{run.slug}...")
      run.reenqueue!
      run
    end

    def target_run(job)
      return if payload["first_step_id"]

      if payload["run_id"].present?
        job.runs.find_by(id: payload["run_id"]) ||
          raise(PreconditionMoot.new("Run not found.", reason_code: "run_not_found"))
      else
        job.runs.where(state: "queued").reorder(created_at: :desc, id: :desc).first
      end
    end

    def target_workflow(job)
      active_workflows = job.active_runtime_workflows
      if payload["workflow_id"].present?
        workflow_id = Integer(payload["workflow_id"], exception: false)
        active_workflows.find { |workflow| workflow.id == workflow_id } ||
          raise(PreconditionMoot.new("Couldn't find active Workflow with 'id'=#{payload["workflow_id"]} for #{job.slug}", reason_code: "inactive_workflow"))
      else
        active_workflows.max_by { |workflow| [ workflow.created_at || Time.at(0), workflow.id ] }
      end
    end

    def record_label(record)
      return record.slug if record.respond_to?(:slug)

      "#{record.class.name}##{record.id}"
    end

    def validate_run!(run)
      raise PreconditionMoot.new("Run not found.", reason_code: "run_not_found") unless run
      raise PreconditionMoot.new("#{run.slug} is #{run.state}, not queued.", reason_code: "run_not_queued") unless run.queued?
      unless run.workflow&.queued? || run.workflow&.running?
        raise PreconditionMoot.new("Workflow is not active for #{run.slug}.", reason_code: "inactive_workflow")
      end

      run
    end

    def validate_target(errors)
      job = repair_action_job_or_nil
      return unless job

      run = target_run(job)
      if run
        validate_run!(run)
        return
      end

      workflow = target_workflow(job)
      raise PreconditionMoot.new("workflow_id or run_id is required when the Job has no queued Run.", reason_code: "no_queued_run") unless workflow
      raise PreconditionMoot.new("#{workflow.slug} is #{workflow.state}, not queued or running.", reason_code: "inactive_workflow") unless workflow.queued? || workflow.running?
      queued_run = workflow.runs.where(state: "queued").reorder(created_at: :desc, id: :desc).first
      return validate_run!(queued_run) if queued_run
      raise PreconditionMoot.new("#{workflow.slug} is running but has no queued Run to re-enqueue.", reason_code: "no_queued_run") if workflow.running?
      first_step = workflow.first_step
      raise PreconditionMoot.new("#{workflow.slug} has no first Step.", reason_code: "missing_first_step") unless first_step
      unless first_step.awaiting_run? && workflow.runs.where.not(step_id: first_step.id).none?
        raise PreconditionMoot.new("#{workflow.slug} already has Runs.", reason_code: "workflow_already_started")
      end
    rescue PreconditionMoot => e
      errors.add(:payload, e.message)
    end
  end
end
