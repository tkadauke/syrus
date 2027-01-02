module ManualAgenticRun
  class CurrentPrBranch < BaseSelection
    def resolve
      return error("missing_pr_branch", "current_pr_branch requires the Job to have a branch_name.") if job.branch_name.blank?

      artifacts = { "manual_agentic_run_base" => "current_pr_branch" }
      if (source = payload["reviewed_source"])
        # The workspace consumes this pin only after the fetched commit matches.
        pin = { "ref" => "refs/heads/#{source.fetch("branch")}", "sha" => source.fetch("remote_sha") }
        artifacts["pending_source_retry"] = pin
        artifacts["reviewed_pr_source"] = pin.merge("target" => ManualAgenticRun.publication_target(job))
        artifacts[WorkflowWorkspace::REQUIRED_BRANCH_ARTIFACT] = source.fetch("branch")
      end
      Result.new(
        artifacts:,
        valid_bases: valid_bases,
        error: nil,
        message: "current PR branch #{job.branch_name}"
      )
    end
  end
end
