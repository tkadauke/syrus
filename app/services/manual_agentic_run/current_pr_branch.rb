module ManualAgenticRun
  class CurrentPrBranch < BaseSelection
    def resolve
      return error("missing_pr_branch", "current_pr_branch requires the Job to have a branch_name.") if job.branch_name.blank?

      Result.new(
        artifacts: {
          "manual_agentic_run_base" => "current_pr_branch"
        },
        valid_bases: valid_bases,
        error: nil,
        message: "current PR branch #{job.branch_name}"
      )
    end
  end
end
