module Steps
  class ManualAgenticRun < Base
    include AgenticAuthor

    recovers :break_glass_invalid_state, with: :escalate, automatic: false,
             session: :fresh, target: :self, guidance: :none

    def call
      workspace.setup
      persist_prompt_if_needed

      log("invoking agent for #{step.kind} step (#{workflow.slug}, step ##{step.id})")
      base_sha = head_sha
      snapshot = workflow.artifact("break_glass_workspace")&.fetch("mode") == "snapshot"
      if snapshot && !workflow.artifact("repair_initial_head")
        workflow.set_artifact!("repair_initial_head", base_sha)
      end
      run_agent(prompt: run.prompt)
      if workflow.trigger_kind == Workflows::BreakGlassRepair.trigger_kind
        violations = BreakGlass::Validator.new(job.reload).violations
        if violations.any?
          workflow.set_artifact!("break_glass_violations", violations)
          fail_with!(:break_glass_invalid_state, I18n.t("repairs.invalid_state", violations: violations.join(", ")),
            evidence: { violations: })
        end
      end

      # The inherited index may already contain an unrelated change. Only
      # explicit commits belong to a snapshot repair, even on a grader retry.
      if snapshot
        unchanged = head_sha == workflow.artifact("repair_initial_head")
        workflow.set_artifact!("manual_agentic_run_no_changes", unchanged)
        if unchanged
          run.update!(head_sha: head_sha, base_sha: base_sha, step_agent_diff: "")
          return
        end
      else
        commit_agent_changes(job_commit_subject("Manual update"))
      end
      assert_branch_history_intact!

      diff = diff_against_default
      # Snapshot publication was decided against the inherited HEAD above.
      # A committed revert can leave the PR diff empty and still need a push.
      if !snapshot && diff.blank?
        workflow.set_artifact!("manual_agentic_run_no_changes", true)
        run.update!(head_sha: head_sha, base_sha: base_sha, step_agent_diff: "")
        return if workflow.artifact("manual_agentic_run_github_access") == true

        cancel_downstream!(reason: "manual agentic run produced no changes")
        return
      end

      step_diff = diff_against_sha(base_sha)
      current_head_sha = head_sha
      if workflow.artifact("manual_agentic_run_github_access") == true && workflow.artifact("manual_agentic_run_push") == false
        raise StepFailed, "break-glass run produced local committed output but publication was disabled"
      end
      run.update!(agent_diff: diff, head_sha: current_head_sha, base_sha: base_sha, step_agent_diff: step_diff)
      persist_diff_review_version!(base_sha: base_sha, head_sha: current_head_sha, diff: step_diff)
    end

    private

    def persist_prompt_if_needed
      return if run.prompt.present?

      run.update!(prompt: compose_prompt)
    end

    def compose_prompt
      <<~PROMPT
        You are running an operator-confirmed manual repair workflow for #{job.slug} in #{repository.slug}.

        Operator reason:
        #{workflow.artifact("manual_agentic_run_reason")}

        Selected base:
        #{workflow.artifact("manual_agentic_run_base")}

        #{workspace_warning}
        Operator instructions:
        #{workflow.artifact("manual_agentic_run_instructions")}

        Follow the operator instructions exactly. Keep changes tightly scoped. If the instructions ask for diagnostics or no code changes are needed, do not edit files; explain the diagnostic result in your final response. If you do change files, commit-ready edits are required. Syrus will run configured graders after this step and will #{workflow.artifact("manual_agentic_run_push") ? "push successful changes to the existing PR branch" : "not push changes from this workflow"}.

        #{github_access_guidance}
      PROMPT
    end

    def workspace_warning
      source = workflow.artifact("break_glass_workspace")
      return unless source
      if source["mode"] == "snapshot"
        return "This snapshot may contain unrelated staged, unstaged and untracked files. Inspect the index first. " \
          "Commit only intended repairs explicitly. Syrus will not stage files or push an unchanged snapshot."
      end
      return unless source["mode"] == "retry_from_source"

      "The failed workspace was unavailable. Restored #{source.fetch('source')} at #{source.fetch('sha')}. " \
        "Uncommitted and unpublished local changes were lost. Inspect the restored tree before repairing it."
    end

    def github_access_guidance
      return "Authenticated GitHub access is unavailable. Do not attempt remote mutations." unless workflow.artifact("manual_agentic_run_github_access") == true

      destructive = workflow.artifact("manual_agentic_run_github_destructive") == true
      <<~TEXT
        BREAK-GLASS GITHUB ACCESS: authenticated gh api and Git transport are available only for #{repository.slug} during this step. High-level gh commands (including gh pr and gh issue) are unavailable because their GraphQL requests cannot be safely repository-bound; use repository-scoped gh api calls instead. Commands are audited and Syrus will verify the declared remote outcomes through its own provider client; your summary is not evidence. Other repositories and organizations are blocked. #{destructive ? "The operator separately confirmed destructive GitHub operations, including direct Git pushes." : "Destructive GitHub operations and direct Git pushes are unavailable and require a separate confirmed action; use Syrus's normal publication step for ordinary committed output."} Pending-action, permission, repository-policy, and secret-redaction boundaries still apply. Never print credentials, authentication environment, or credential-bearing URLs.
      TEXT
    end
  end
end
