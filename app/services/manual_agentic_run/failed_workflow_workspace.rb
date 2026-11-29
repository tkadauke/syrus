module ManualAgenticRun
  class FailedWorkflowWorkspace < BaseSelection
    def resolve
      workflow = selected_workflow
      return unavailable unless workflow

      path = WorkflowWorkspace.path_for(workflow)
      return unavailable unless path.directory? && workflow.cleaned_up_at.nil?

      Result.new(
        artifacts: {
          "manual_agentic_run_base" => "failed_workflow_workspace",
          "failed_workflow_id" => workflow.id,
          "local_source_path" => path.to_s,
          "local_source_branch" => job.branch_name.presence || current_branch(path)
        }.compact,
        valid_bases: valid_bases,
        error: nil,
        message: "failed workflow workspace #{workflow.slug}"
      )
    end

    private

    def selected_workflow
      if payload["failed_workflow_id"].present?
        job.workflows.failed.find_by(id: payload["failed_workflow_id"])
      else
        job.workflows.failed.where(cleaned_up_at: nil).reorder(created_at: :desc, id: :desc).first
      end
    end

    def unavailable
      error(
        "failed_workflow_workspace_unavailable",
        "Selected failed workflow workspace is unavailable. Use current_pr_branch or fresh_checkout, or select a failed workflow whose workspace is still retained.",
        bases: %w[current_pr_branch fresh_checkout]
      )
    end

    def current_branch(path)
      GitRunner.new.run("rev-parse", "--abbrev-ref", "HEAD", chdir: path.to_s).strip
    rescue StandardError
      nil
    end
  end
end
