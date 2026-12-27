module PendingActions
  class ForceRebase < Base
    action_key "force_rebase"

    def perform
      job = repair_action_job
      require_repair_available!(job, :rebase)

      progress!("Creating forced rebase workflow for #{job.slug}...")
      workflow = RebaseWorkflowSelector.instantiate(
        job: job,
        requested_by: "chat_agent",
        artifacts: {
          "repair_action" => "force_rebase",
          "repair_reason" => reason,
          "bypass_front_of_queue" => bypass_front_of_queue?
        }
      )
      progress!("Starting #{workflow.slug}...")
      WorkUnits::Launcher.start!(workflow)
      progress!("Recording repair audit...")
      audit!(
        "forced #{workflow.trigger_kind} workflow ##{workflow.id}; bypass_front_of_queue=#{bypass_front_of_queue?}",
        run: job.current_run
      )
      workflow
    end

    def execution_label
      "Starting forced rebase..."
    end

    def validate_payload(errors)
      errors.add(:payload, "job_id is required") unless payload["job_id"].present?
      errors.add(:reason, "is required") if reason.blank?
    end

    def action_detail
      "job_id: #{payload["job_id"]}"
    end

    def presentation_label
      "Force rebase #{presentation_job_slug}"
    end

    repairs_job!

    private

    def bypass_front_of_queue?
      payload.fetch("bypass_front_of_queue", true) != false
    end
  end
end
