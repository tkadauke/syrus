module Steps
  # First step of CiFailure workflow. Agent gets the failing-checks
  # payload (via Prompts::CiFailure), reads the test output,
  # diagnoses the cause, fixes the code or test, commits.
  #
  # Cross-workflow boundary: NO --resume from prior workflows.
  class AnalyzeAndFix < Base
    include AgenticAuthor
    def call
      workspace.setup
      run.update!(prompt: compose_prompt) if run.prompt.blank?

      log("invoking agent for analyze_and_fix step (#{workflow.slug}, ci_failure)")
      base_sha = head_sha
      run_agent(prompt: run.prompt)

      commit_agent_changes(job_commit_subject("Fix CI"))
      assert_branch_history_intact!

      diff = diff_against_default
      step_diff = diff_against_sha(base_sha)
      current_head_sha = head_sha

      if step_diff.blank? && (diagnosis = CiRepair::NonActionableDiagnosis.detect(workflow: workflow, run: run))
        workflow.set_artifact!(CiRepair::NonActionableDiagnosis::ARTIFACT_KEY, diagnosis)
        log(
          "[analyze_and_fix] repeated non-actionable main-branch diagnosis; " \
          "ending CI repair loop as #{diagnosis.fetch('outcome')}"
        )
      elsif step_diff.blank? && !committed_fix_waiting_to_push?(current_head_sha)
        raise_no_changes_produced!
      elsif step_diff.blank?
        log("[analyze_and_fix] no new diff, but the branch still contains a committed CI fix; preserving it for grading and push")
      end

      run.update!(agent_diff: diff, head_sha: current_head_sha, base_sha: base_sha, step_agent_diff: step_diff)
      persist_diff_review_version!(base_sha: base_sha, head_sha: current_head_sha, diff: step_diff)
      publish_run_checkpoint!
    end

    private

    def committed_fix_waiting_to_push?(current_head_sha)
      original_head_sha = workflow.artifact("head_sha").to_s
      return false if original_head_sha.blank? || current_head_sha.blank? || original_head_sha == current_head_sha

      GitRunner.new.run(
        "merge-base", "--is-ancestor", original_head_sha, current_head_sha,
        chdir: workspace.path.to_s
      )
      true
    rescue GitRunner::GitError
      false
    end

    def compose_prompt
      # Every artifact this prompt depends on is written by *other* steps:
      # `iterations` by grader_collect at the end of the previous round,
      # `failed_checks` and `head_sha` by the workflow's setup. This handler's
      # Workflow instance was loaded before those writes, and `#artifact`
      # reads the in-memory copy, so a stale object yields an empty
      # `iterations` and the grader-feedback section silently renders as
      # nothing.
      #
      # That is not hypothetical: across every ci_failure repair in
      # production, iteration 2+ prompts were byte-identical to iteration 1
      # and carried no grader results at all, while the rollup sat in the
      # database with a failed required grader recorded for each round. The
      # agent was asked to fix CI five times without ever being told which
      # grader was blocking it.
      workflow.reload
      issue = job.issue? ? GithubClient.for(repository: repository, user: job.user).fetch_issue(repository.slug, job.issue_number) : job.synthetic_issue
      failed = workflow.artifact("failed_checks") || []
      head_sha = workflow.artifact("head_sha")
      Prompts::CiFailure.new(
        issue: issue,
        pr_number: job.pr_number || job.external_pr_number,
        repo_slug: repository.slug,
        branch_name: job.branch_name,
        head_sha: head_sha,
        failed_checks: failed,
        instructions: workflow.artifact("manual_ci_repair").to_h["instructions"],
        epic: job.epic,
        job: job,
        injected_context: collect_injected_context,
        grader_iterations: workflow.artifact("iterations"),
        repair_attempts: previous_repair_attempts,
        spill: prompt_spill
      ).to_s
    end

    def previous_repair_attempts
      return [] if step.loop_id.blank?

      workflow.steps
        .where(kind: step.kind, loop_id: step.loop_id)
        .where("steps.iteration < ?", step.iteration)
        .order(:iteration)
        .filter_map { |prior_step| repair_attempt_for(prior_step) }
    end

    def repair_attempt_for(prior_step)
      prior_run = prior_step.runs.reorder(created_at: :desc, id: :desc).first
      return nil unless prior_run

      {
        "iteration" => prior_step.iteration,
        "status" => prior_run.agent_outcome.presence || prior_run.state,
        "diff" => repair_attempt_diff(prior_run)
      }
    end

    def repair_attempt_diff(prior_run)
      return prior_run.step_agent_diff.to_s unless prior_run.step_agent_diff.nil?

      prior_run.agent_diff.to_s
    end
  end
end
