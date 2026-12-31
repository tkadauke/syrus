module PendingActions
  class ManualAgenticRun < Base
    action_key "manual_agentic_run"
    admin_only!

    def execute
      progress!("Creating manual agentic workflow...")
      result = ::ManualAgenticRun::Enqueuer.call(
        user: user,
        job: repair_action_job,
        base: payload.fetch("base"),
        instructions: payload.fetch("instructions"),
        reason: reason,
        push: payload.fetch("push", true),
        failed_workflow_id: payload["failed_workflow_id"],
        state_mutations: payload.fetch("state_mutations", false),
        publication_target: payload["publication_target"],
        github_access: payload.fetch("github_access", false),
        destructive_github_operations: payload.fetch("destructive_github_operations", false),
        expected_outcomes: payload["expected_outcomes"]
      )
      result.workflow
    end

    def execution_label
      "Starting manual agentic run..."
    end

    def validate_payload(errors)
      errors.add(:payload, "job_id is required") unless payload["job_id"].present?
      errors.add(:payload, "base is invalid") unless ::ManualAgenticRun::BaseSelection::VALUES.include?(payload["base"].to_s)
      errors.add(:payload, "instructions are required") if payload["instructions"].to_s.strip.blank?
      errors.add(:reason, "is required") if reason.blank?
      errors.add(:payload, "expected_outcomes are required for GitHub access") if payload["github_access"] == true && payload["expected_outcomes"].to_h.blank?
      errors.add(:payload, "destructive operations require GitHub access") if payload["destructive_github_operations"] == true && payload["github_access"] != true
    end

    def action_detail
      detail = "job_id: #{payload["job_id"]}, base: #{payload["base"]}, push: #{payload.fetch("push", true)}, github_access: #{payload.fetch("github_access", false)}"
      if (target = payload["publication_target"])
        detail += " " + I18n.t("repairs.publish_to", branch: target["branch_name"], repo: target["pr_repository"],
          number: target["pr_number"] || target["external_pr_number"])
      end
      detail += " " + I18n.t("repairs.state_authority") if payload["state_mutations"] == true
      detail
    end

    alias_method :presentation_detail, :action_detail

    def presentation_label
      "Manual agentic run for #{presentation_job_slug}"
    end

    def repair_action? = true
    def repair_snapshot_targets = [ repair_action_job_or_nil ]
  end
end
