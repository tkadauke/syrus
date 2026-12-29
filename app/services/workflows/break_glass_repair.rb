module Workflows
  class BreakGlassRepair < ManualAgenticRun
    def self.trigger_kind = "break_glass_repair"
    def self.required_toolchain = "gh_broker"

    def self.skip_push?(workflow)
      super || (workflow.artifact("repair_initial_head").present? && workflow.artifact("manual_agentic_run_no_changes"))
    end

    # Older failed workspaces recorded only a hostname.
    def self.host_affinity_queue(workflow)
      return if workflow.worker_storage_key.present? || workflow.worker_hostname.blank?

      WorkerStorageIdentity.dispatch_queue_name(hostname: workflow.worker_hostname)
    end

    def self.workspace_initializer(workflow, path)
      BreakGlass::Workspace.new(workflow, path) if workflow.artifact("manual_agentic_run_base") == "failed_workflow_workspace"
    end
  end
end
