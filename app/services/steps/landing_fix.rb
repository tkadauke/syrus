module Steps
  # Agentic final pass before auto-merge. Runs on the approved PR
  # branch immediately before graders and the merge API call, so
  # post-rebase or post-review integration failures can be fixed on
  # the exact tree Syrus is about to land.
  class LandingFix < Base
    include AgenticAuthor
    include MergeTrainStep

    MERGE_TRAIN_LAND_KINDS = %w[merge_train_land merge_train_land_after_rebase].freeze

    def call
      begin
        perform_agentic_change_step(
          log_message: "invoking agent for landing_fix step (#{workflow.slug}, auto_merge)",
          commit_message: "Syrus pre-merge fix",
          require_step_diff: true
        ) do
          run.update!(prompt: compose_prompt) if run.prompt.blank?
        end
      rescue NoChangesProduced
        record_no_change_outcome!
        log("landing_fix produced no repository changes; treating as a successful no-op so graders can recheck the current tree",
            kind: "system")
        retire_grade_loop_if_merge_train_base_moved!
        return
      end

      run.reload
      if run.step_agent_diff.present?
        record_outcome!("committed_repair", head_sha: run.head_sha, diff_present: true)
      else
        record_no_change_outcome!
      end
      preserve_merge_train_repair_head!
      retire_grade_loop_if_merge_train_base_moved!
    end

    private

    def record_outcome!(outcome, evidence = {})
      LandingRepairOutcome.record!(step: step, outcome: outcome, evidence: evidence)
    end

    def record_no_change_outcome!
      reports = main_concern_reports_for_repair_lineage
      record_outcome!(
        "inconclusive_no_op",
        reason: reports.exists? ? "reported_main_concern_pending_equivalent_rerun" : "clean_tree_without_structured_resolution",
        repair_head_sha: head_sha,
        grade_plan_fingerprint: workflow.artifact(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY),
        grade_plan_base_sha: workflow.artifact(GraderConclusionCache::ARTIFACT_BASE_SHA_KEY),
        failing_context: failing_grader_context,
        report_ids: reports.pluck(:id).presence
      )
    end

    def failing_grader_context
      workflow.steps
        .where(kind: "grader", loop_id: step.loop_id, iteration: step.iteration - 1)
        .where(state: %w[ failed blocked ])
        .order(:position)
        .map do |grader|
          {
            "grader" => grader.details.to_h["name"],
            "command" => grader.details.to_h["command"],
            "failure_code" => grader.details.to_h["failure_code"],
            "step_id" => grader.id,
            "run_id" => grader.runs.order(:created_at).last&.id
          }.compact
        end
    end

    # landing_fix repairs the failing required graders diagnosed just before
    # it in the retry_until loop. If it investigates and finds the failure
    # was not a code defect -- confirmed by filing report_main_concern in
    # this repair lineage, not merely by the agent saying so in prose -- it
    # is correct for it to make no commit. Treat that as the step's normal
    # (no-op) outcome instead of a failure: the loop's next iteration will
    # regrade the same commit rather than hard-failing the whole landing
    # attempt on what report_main_concern already flagged as a transient or
    # pre-existing failure.
    def no_changes_confirmed_not_broken?
      return false unless main_concern_reported_for_repair_lineage?

      log(
        "[landing_fix] no changes were needed -- report_main_concern was filed for this repair lineage, " \
        "so the failing graders are treated as pre-existing/infrastructure rather than a workflow failure",
        kind: "system"
      )
      true
    end

    def main_concern_reported_for_repair_lineage?
      main_concern_reports_for_repair_lineage.exists?
    end

    def main_concern_reports_for_repair_lineage
      direct = BaseBranchHealth.concern_reports.where(run: run)
      return direct if direct.exists?
      return BaseBranchHealth.concern_reports.none if step.loop_id.blank?

      repair_steps = workflow.steps
        .where(kind: step.kind, loop_id: step.loop_id)
        .where("steps.iteration <= ?", step.iteration)
      run_ids = repair_steps.joins(:runs).pluck("runs.id")
      return BaseBranchHealth.concern_reports.none if run_ids.empty?

      BaseBranchHealth.concern_reports.where(workflow: workflow, run_id: run_ids)
    end

    def preserve_merge_train_repair_head!
      return unless workflow.trigger_kind == "merge_train"
      return if workflow.artifact("merge_train_id").blank?

      train = merge_train
      chdir = workspace.path.to_s
      git = streaming_git(env: { "GIT_TERMINAL_PROMPT" => "0" })
      sha = publish_integration_head!(
        git,
        train,
        chdir: chdir,
        context: "landing_fix",
        operation_type: "git_merge_train_landing_fix_publish"
      )
      train.update!(integration_sha: sha)
      log("landing_fix: published repaired merge-train integration branch #{train.integration_branch} at #{sha.first(9)}",
          kind: "system")
    end

    # Landing lanes grade in parallel and serialize only the merge, so another
    # unit can land while this train is repairing. Once the base has moved, the
    # integration tree can never merge as graded: the land step will detect the
    # move, rebase, and grade the rebased tree with a fresh loop anyway. Grading
    # the stale tree first only spends a whole pass of grader capacity on a
    # verdict nobody can use, so retire the loop and go straight to land.
    #
    # Nothing is carried forward: the land step still checks the base before it
    # merges and still requires SHA-bound validation evidence, so a retired loop
    # can only route the train into the base-moved recovery, never land it.
    def retire_grade_loop_if_merge_train_base_moved!
      return unless workflow.trigger_kind == "merge_train"
      return if workflow.artifact("merge_train_id").blank? || step.loop_id.blank?

      built_base_sha = workflow.artifact(MergeTrainLand::BASE_SHA_ARTIFACT).to_s.presence
      return unless built_base_sha

      land_step = merge_train_land_step_after_loop
      return unless land_step

      current_base_sha = current_merge_train_base_sha
      return if current_base_sha.blank? || current_base_sha == built_base_sha

      log("landing_fix: #{merge_train.base_branch} moved from #{built_base_sha.first(9)} to #{current_base_sha.first(9)} " \
          "while the train was repairing; skipping the regrade of the stale tree so #{land_step.kind} rebases and grades the new base",
          kind: "system")
      retire_grade_loop_before!(land_step)
    end

    def merge_train_land_step_after_loop
      cursor = step.next_step
      while cursor
        return cursor if MERGE_TRAIN_LAND_KINDS.include?(cursor.kind)
        return nil unless cursor.loop_id == step.loop_id

        cursor = cursor.next_step
      end
      nil
    end

    def current_merge_train_base_sha
      workspace.setup
      chdir = workspace.path.to_s
      git = streaming_git(env: { "GIT_TERMINAL_PROMPT" => "0" })
      GithubAuthenticatedGit.run(repository: repository, user: job.user, git: git, operation_type: "git_merge_train_base_fetch", log: method(:log)) do |url|
        git.run("fetch", url, "refs/heads/#{merge_train.base_branch}", chdir: chdir)
      end
      git.run("rev-parse", "FETCH_HEAD", chdir: chdir).to_s.strip.presence
    rescue GitRunner::GitError, Base::StepFailed => e
      log("landing_fix: could not read #{merge_train.base_branch} to check for a moved base (#{e.message.to_s.lines.first.to_s.strip}); regrading as usual",
          kind: "system")
      nil
    end

    # Every barrier of the loop is retired, not only this iteration's: the
    # dispatcher gates the step after a loop on the latest barrier that is not
    # superseded, and an earlier iteration's failed collect would otherwise
    # keep the land step waiting forever.
    def retire_grade_loop_before!(land_step)
      Step.suppress_cancel_cascade do
        cursor = step.next_step
        while cursor && cursor.id != land_step.id
          cursor.skip_with_reason!("merge_train_base_moved_during_repair") if cursor.may_skip?
          cursor = cursor.next_step
        end

        # After the skips, on fresh rows: a skip saves its own copy of details.
        workflow.steps.where(loop_id: step.loop_id).find_each do |loop_step|
          next unless retry_until_barrier_step?(loop_step)
          next if loop_step.retry_until_barrier_superseded?

          loop_step.update!(details: loop_step.details.to_h.merge(Step::RETRY_UNTIL_BARRIER_SUPERSEDED_DETAIL_KEY => true))
        end
      end
    end

    def compose_prompt
      issue = job.issue? ? fetch_issue : job.synthetic_issue
      prompt = Prompts::LandingFix.new(
        issue: issue,
        pr_number: job.pr_number || job.external_pr_number,
        repo_slug: repository.slug,
        branch_name: job.branch_name || workflow.artifact("external_pr_head_ref"),
        recent_commits: recent_branch_commits,
        epic: job.epic,
        job: job,
        spill: prompt_spill
      ).to_s

      append_grade_failure_feedback(prompt)
    end
  end
end
