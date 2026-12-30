module Steps
  # Second step of PrFeedback / CiFailure workflows. Same shape
  # as Steps::Summarize: short claude call --resumed against the
  # upstream agentic step's session, calls submit_summary, we
  # promote the result onto Workflow.artifacts and rewrite the
  # placeholder commit message.
  #
  # Distinct from Summarize because the prompt framing is "this
  # is a follow-up commit, not a fresh PR" — produces a commit
  # message, not a PR title.
  class SummarizeAmend < Base
    # The prompt is short, but Claude may spend turns waiting for the MCP
    # sidecar/tool list to become available before it can call submit_summary.
    SUMMARIZE_TURN_BUDGET = 25

    def call
      workspace.setup

      if (upstream_run = upstream_run_with_summary)
        log("upstream step already called submit_summary — skipping agent call")
        restore_run_checkpoint_if_needed!(upstream_run, context: "summarize_amend")
        assert_workspace_matches_upstream_head!
        promote_artifacts!(from: upstream_run)
        rewrite_amend_commit_message!
        return
      end

      restore_run_checkpoint_if_needed!(upstream_agentic_run, context: "summarize_amend")
      run.update!(prompt: Prompts::SummarizeAmend.new.to_s) if run.prompt.blank?

      with_metadata_only_workspace_guard(context: "summarize_amend") do |warning|
        log("invoking agent for summarize_amend step (#{workflow.slug}, --resume)")
        begin
          run_agent(
            prompt: [ run.prompt, warning.presence ].compact.join("\n\n"),
            max_turns: SUMMARIZE_TURN_BUDGET,
            required_mcp_tools: %w[submit_summary],
            disallowed_tools: METADATA_ONLY_DISALLOWED_TOOLS
          )
        rescue StepFailed => e
          raise unless agent_resume_unavailable_failure?(e)

          log("summarize_amend Codex resume state was unavailable; retrying without --resume")
          run_agent(
            prompt: [ fallback_prompt, warning.presence ].compact.join("\n\n"),
            max_turns: SUMMARIZE_TURN_BUDGET,
            resume_session_id: nil,
            required_mcp_tools: %w[submit_summary],
            disallowed_tools: METADATA_ONLY_DISALLOWED_TOOLS
          )
        end
      end
      assert_workspace_matches_upstream_head!
      promote_artifacts!
      rewrite_amend_commit_message!
    end

    private

    def upstream_run_with_summary
      upstream_agentic_run.then { |r| r if r&.agent_pr_title.present? }
    end

    def upstream_agentic_run
      latest_succeeded_run_for(%w[respond analyze_and_fix] + ::ManualAgenticRun::REPAIR_KINDS)
    end

    def fallback_prompt
      Prompts::SummarizeAmendFallback.new(
        issue: fallback_issue,
        summary: existing_pr_context,
        diff: fallback_diff,
        tool_name: required_mcp_tool_name("submit_summary")
      ).to_s
    end

    def fallback_issue
      job.synthetic_issue || Struct.new(:title, :body).new(job.title, job.issue_body.to_s)
    end

    def existing_pr_context
      [
        workflow.artifact("summary"),
        workflow.artifact("pr_title"),
        workflow.artifact("pr_body")
      ].compact_blank.join("\n\n")
    end

    def fallback_diff
      upstream_agentic_run&.step_agent_diff.presence ||
        upstream_agentic_run&.agent_diff.presence ||
        diff_against_default
    end

    def promote_artifacts!(from: nil)
      unless from
        run.reload
      end
      source = from || run
      if source.agent_pr_title.blank?
        capture_mcp_sidecar_stderr
        fail_with!(:missing_required_tool_call, "agent didn't call submit_summary",
                   evidence: { tool: "submit_summary" })
      end

      # Each round overwrites — the artifact represents the most
      # recent commit message / body for THIS workflow.
      workflow.set_artifact!("amend_commit_subject", source.agent_pr_title)
      workflow.set_artifact!("amend_commit_body",    source.agent_pr_body)  if source.agent_pr_body.present?
      workflow.set_artifact!("summary",              source.agent_summary)  if source.agent_summary.present?
    end

    def rewrite_amend_commit_message!
      # A snapshot has no placeholder commit. Amending its explicit repair
      # would also commit unrelated entries from the failed workspace's index.
      return if workflow.artifact("repair_initial_head").present?

      subject = workflow.artifact("amend_commit_subject")
      return if subject.blank?

      body    = workflow.artifact("amend_commit_body")
      message = body.present? ? [ subject, "", body ].join("\n") : subject
      message = BotIdentity.for(job).append_co_authored_by(message)
      # --allow-empty: the upstream agentic step may legitimately leave an
      # empty commit at HEAD — e.g. a transient CI failure where the fix is a
      # no-op and the agent creates an empty "re-trigger CI" commit. Relabeling
      # that commit is a safe, intended operation; without --allow-empty git
      # refuses ("amending would make it empty") and fails the whole workflow.
      # For the normal non-empty case --allow-empty is a no-op.
      streaming_git.run(
        "commit", "--amend", "--allow-empty", "-m", message,
        chdir: workspace.path.to_s
      )
    end

    def assert_workspace_matches_upstream_head!
      expected_sha = upstream_agentic_run&.head_sha.to_s.strip
      return if expected_sha.blank?

      actual_sha = head_sha
      return if actual_sha == expected_sha
      return if upstream_head_ancestor_of?(actual_sha, expected_sha)

      raise StepFailed,
            "summarize_amend refused to rewrite commit message because workspace HEAD #{actual_sha} " \
            "does not contain upstream run HEAD #{expected_sha}"
    end

    def upstream_head_ancestor_of?(actual_sha, expected_sha)
      GitRunner.new.run("merge-base", "--is-ancestor", expected_sha, actual_sha, chdir: workspace.path.to_s)
      true
    rescue GitRunner::GitError
      false
    end
  end
end
