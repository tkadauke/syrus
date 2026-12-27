module PendingActions
  class AdminCleanupWorkspace < Base
    action_key "admin_cleanup_workspace"

    def execute
      workflow = Workflow.find(payload.fetch("workflow_id"))
      availability = Repairs::Availability.check(workflow.job, :cleanup_workspace, workflow: workflow)
      precondition_moot!(availability.message, reason_code: availability.reason_code) unless availability.available?
      progress!("Cleaning workspace for #{workflow.slug}...")
      unless workflow.cleanup_workspace!
        precondition_moot!("Workflow workspace is still in use by active steps, runs, or spawned processes.", reason_code: :workspace_in_use)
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
  end
end
