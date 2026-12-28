module PendingActions
  class ForceRebase < Base
    action_key "force_rebase"
    availability_operation :rebase

    def perform
      job = repair_action_job
      raise ArgumentError, "No PR on this Job to rebase." unless job.pr_number.present? || job.external_pr_number.present?
      raise ArgumentError, "No branch on this Job to rebase." if job.branch_name.blank?
      raise ArgumentError, "Terminal Jobs cannot be rebased." if job.closed? || job.no_change_needed?
      if RebaseWorkflowSelector.active_for_stack?(job)
        raise ArgumentError, "A rebase is already in progress — wait for it to finish."
      end
      if RebaseWorkflowSelector.active_merge_train_for_stack?(job)
        raise ArgumentError, "A merge train is already active for this stack — wait for it to finish."
      end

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

    def repair_availability_entry
      job = repair_action_job_or_nil
      return unless job

      entry = Repairs::Availability.for(job).fetch("rebase")
      return entry unless entry.available? && job.branch_name.blank?

      Repairs::Availability::Entry.new(
        operation: "rebase",
        status: "disabled",
        reason_code: "missing_branch",
        message: I18n.t("repairs.availability.missing_branch")
      )
    end

    def bypass_front_of_queue?
      payload.fetch("bypass_front_of_queue", true) != false
    end
  end
end
