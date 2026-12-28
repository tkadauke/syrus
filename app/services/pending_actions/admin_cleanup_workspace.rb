module PendingActions
  class AdminCleanupWorkspace < Base
    action_key "admin_cleanup_workspace"
    availability_operation :recheck_external

    def execute
      workflow = Workflow.find(payload.fetch("workflow_id"))
      progress!("Cleaning workspace for #{workflow.slug}...")
      unless workflow.cleanup_workspace!
        raise PreconditionMoot.new(
          "Workflow workspace is still in use by active steps, runs, or spawned processes.",
          reason_code: "workspace_in_use"
        )
      end

      nil
    end

    def execution_label
      "Cleaning workflow workspace..."
    end

    def validate_payload(errors)
      errors.add(:payload, "workflow_id is required") unless payload["workflow_id"].present?
      errors.add(:reason, "is required") if reason.blank?
    end

    def action_detail
      "workflow_id: #{payload["workflow_id"]}"
    end

    def presentation_label
      "Delete workspace for workflow ##{payload["workflow_id"]}"
    end

    def repair_action?
      true
    end

    def repair_snapshot_targets
      workflow = Workflow.find_by(id: payload["workflow_id"])
      [ workflow&.job ]
    end

    private

    def repair_availability_entry
      workflow = Workflow.find_by(id: payload["workflow_id"])
      return unless workflow
      if workflow.cleanup_blocked_by_active_descendants?
        return Repairs::Availability::Entry.new(
          operation: "recheck_external",
          status: "disabled",
          reason_code: "workspace_in_use",
          message: "Workflow workspace is still in use by active steps, runs, or spawned processes."
        )
      end

      Repairs::Availability.for(workflow.job).fetch("recheck_external")
    end
  end
end
