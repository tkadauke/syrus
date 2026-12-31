module Steps
  # Non-agentic incremental rebase for an Epic merge-train that failed at
  # merge_train_land because the base branch moved. Tries a mechanical
  # `git rebase FETCH_HEAD` of the integration branch onto the new base tip.
  #
  # Success path: records the new base SHA so the following
  # merge_train_land_after_rebase sees a fresh base match, and updates
  # MergeTrain#integration_sha for grader context.
  #
  # Conflict path: leaves the in-progress rebase intact, records the new base
  # SHA, and lets merge_train_agent_rebase resolve and complete it.
  class MergeTrainRebase < Base
    include MergeTrainStep

    def call
      train = merge_train

      workspace.setup
      chdir = workspace.path.to_s
      git = streaming_git(env: { "GIT_TERMINAL_PROMPT" => "0" })
      checkout_integration_branch!(git, train, chdir: chdir, context: "merge_train_rebase")

      log("merge_train_rebase: fetching #{train.base_branch} to find new base tip")
      GithubAuthenticatedGit.run(repository: repository, user: job.user, git: git, operation_type: "git_merge_train_rebase_fetch", log: method(:log)) do |url|
        git.run("fetch", url, "refs/heads/#{train.base_branch}", chdir: chdir)
      end
      new_base_sha = git.run("rev-parse", "FETCH_HEAD", chdir: chdir).strip

      old_base_sha = workflow.artifact(MergeTrainLand::BASE_SHA_ARTIFACT).to_s
      workflow.set_artifact!("merge_train_rebase_old_base_sha", old_base_sha.presence)
      workflow.set_artifact!("merge_train_rebase_new_base_sha", new_base_sha)
      log("merge_train_rebase: rebasing integration branch #{train.integration_branch} " \
          "onto #{train.base_branch}@#{new_base_sha.first(9)} (was #{old_base_sha.first(9)})")

      # What the agent's resolution is later measured against when the
      # mechanical rebase conflicts (Steps::MergeTrainAgentRebase).
      pre_head_sha = git.run("rev-parse", "HEAD", chdir: chdir).to_s.strip.presence
      workflow.set_artifact!("merge_train_rebase_pre_head_sha", pre_head_sha)

      begin
        GitMergeDrivers.register!(git: git, path: chdir)
        git.run("rebase", "FETCH_HEAD", chdir: chdir)
      rescue GitRunner::GitError => e
        workflow.set_artifact!("merge_train_rebase_reason", e.message.truncate(500))
        log("merge_train_rebase: incremental rebase conflicted; falling through to merge_train_agent_rebase", kind: "system")
        return
      end

      tree_sha = git.run("rev-parse", "HEAD^{tree}", chdir: chdir).to_s.strip.presence
      # Publish before anything downstream depends on this commit existing.
      # The rebase rewrites the integration branch, so until it is pushed the
      # new head lives on one worker's disk and nowhere else -- and the land
      # step that consumes it is not pinned to that worker. A train whose
      # recovery rebase succeeded was lost that way: the land step ran on
      # another node and refused with RequiredBranchUnavailable, because the
      # commit it required "is not available from the branch or a
      # checkpoint". Publishing also stamps the required-branch artifact, so
      # a workspace rebuilt anywhere can restore the branch.
      new_integration_sha = publish_integration_head!(
        git,
        train,
        chdir: chdir,
        context: "merge_train_rebase",
        operation_type: "git_merge_train_rebase_push"
      )
      workflow.set_artifact!(MergeTrainLand::BASE_SHA_ARTIFACT, new_base_sha)
      train.update!(integration_sha: new_integration_sha)
      skip_agent_rebase!(reason: "merge_train_rebase already succeeded; agent rebase not needed")

      log("merge_train_rebase: rebased #{train.integration_branch} to " \
          "#{new_integration_sha.first(9)} (new base #{new_base_sha.first(9)})")
      carry_forward_landing_validation!(chdir, train, head_sha: new_integration_sha, tree_sha: tree_sha, base_sha: new_base_sha, old_base_sha: old_base_sha, pre_head_sha: pre_head_sha)
    end

    # The decision half of the clean-rebase carry-forward, separated from the
    # git reads that produce its inputs so the work-engine simulator drives the
    # same code with simulated SHAs and fingerprints.
    #
    # This step only runs because the base moved, so the rebased integration
    # head is a tree no grader has seen: whatever landed first can break it
    # without a single conflict. A repository that trusts clean rebases
    # (Repository#trust_clean_rebase_grade) accepts that risk, so a clean
    # rebase carries the train's grade onto the moved base as long as the
    # grader configuration and the train's changed files are unchanged.
    # Without the setting this step never runs the carry-forward, and the
    # grade loop after it grades the exact tree that will land.
    #
    # `rebased_selection` is the train's diff before and after this rebase,
    # and the head it replayed (LandingValidationCache::RebasedSelection). A
    # file whose change the new base already carries drops out of the diff,
    # so the train's own green grade of that head was recorded for a larger
    # file set than the rebased diff; with both sides the cache can see that
    # the grade covers the rebased diff.
    # Without them a dropped file declined every such carry as "changed-file
    # selection changed".
    def apply_landing_validation_carry_forward!(train, head_sha:, tree_sha:, base_sha:, old_base_sha:, grader_fingerprint:, changed_files_fingerprint:, rebased_selection: nil)
      return unless repository.trust_clean_rebase_grade?

      # An unknown diff cannot be shown to be the one graded; the cache would
      # otherwise skip the changed-file comparison and carry.
      if changed_files_fingerprint.blank?
        log("merge_train_rebase: did not carry green grade across clean rebase - current changed-file selection could not be determined", kind: "system")
        return
      end

      source = LandingValidationCache.carry_forward_source_for(
        job: job,
        base_ref: train.base_branch,
        base_sha: base_sha,
        grader_fingerprint: grader_fingerprint,
        changed_files_fingerprint: changed_files_fingerprint,
        rebased_selection: rebased_selection,
        allow_base_move: true
      )
      unless source.reusable?
        log("merge_train_rebase: did not carry green grade across clean rebase - #{source.reason}", kind: "system")
        log_carry_forward_decline!(source, grader_fingerprint, changed_files_fingerprint, rebased_selection)
        return
      end

      LandingValidationCache.record!(
        workflow: workflow,
        head_sha: head_sha,
        tree_sha: tree_sha,
        base_sha: base_sha,
        base_ref: train.base_branch,
        grader_fingerprint: grader_fingerprint,
        changed_files_fingerprint: changed_files_fingerprint,
        validation_source: "clean_rebase"
      )
      LandingValidationManifest.carry_forward_from!(workflow: workflow, source_workflow: source.workflow, head_sha: head_sha, tree_sha: tree_sha, base_sha: base_sha, base_ref: train.base_branch)
      LandingThroughputMetrics.record_validation_decision!(
        workflow: workflow,
        decision: LandingValidationCache::Decision.new(
          true,
          source.reason,
          "clean_rebase_carry_forward",
          source.artifact,
          source.workflow
        ),
        context: "merge_train_rebase",
        head_sha: head_sha,
        base_sha: base_sha
      )
      skip_revalidated_grade_steps!(head_sha, source)
    end

    private

    # Both diffs are measured the way Steps::GraderFanout measures the one it
    # records with a merge train's grade: three-dot, from the merge-train base
    # to the head. Before the rebase that is the base the integration branch
    # left and the head it was rebased from -- the selection the train's own
    # grade recorded, when that grade was for this head.
    def carry_forward_landing_validation!(chdir, train, head_sha:, tree_sha:, base_sha:, old_base_sha:, pre_head_sha:)
      return unless repository.trust_clean_rebase_grade?

      after = changed_files_between(chdir, base_sha, "HEAD")
      before = changed_files_between(chdir, old_base_sha, pre_head_sha) if after && old_base_sha.present? && pre_head_sha.present?
      apply_landing_validation_carry_forward!(
        train,
        head_sha: head_sha,
        tree_sha: tree_sha,
        base_sha: base_sha,
        old_base_sha: old_base_sha,
        grader_fingerprint: current_landing_grader_fingerprint,
        changed_files_fingerprint: after && LandingValidationCache.changed_files_fingerprint(after),
        rebased_selection: (LandingValidationCache::RebasedSelection.new(rebased_from: pre_head_sha, before: before, after: after) if before)
      )
    end

    # Must build the plan exactly the way the fingerprint was written, or the
    # comparison can never succeed. Steps::GraderFanout fingerprints
    # TargetGraph::GradePlan -- every project's graders, 116 of them on this
    # repository. Reading it back through RepoGradePlan.for covers only the
    # root .syrus.yml, 14 graders, so the digests differed on every single
    # rebase regardless of what had changed: 79 declines, zero carries, all
    # reported as "required grader configuration changed" when the grader
    # configuration was identical. A clean rebase of an already-green
    # assembly regraded from scratch every time.
    # The decline reason on its own is not diagnosable: "required grader
    # configuration changed" reads identically whether the configuration truly
    # changed or the two fingerprints were simply built different ways. That
    # ambiguity cost four wrong diagnoses here, and a fix that matched the
    # fingerprints by hand and passed its specs still declined in production.
    # Record both sides so one log line settles it next time, with each
    # candidate's own rejection reason beside it.
    def log_carry_forward_decline!(source, grader_fingerprint, changed_files_fingerprint, rebased_selection)
      rejected = source.rejections.to_h { |rejection| [ rejection["workflow_id"], rejection["reason"] ] }
      candidates = LandingValidationCache.carry_forward_candidates(job).map do |candidate|
        candidate.merge("rejected" => rejected[candidate["workflow_id"]]).compact
      end
      log(
        "merge_train_rebase: carry-forward compared grader_fingerprint=#{grader_fingerprint.to_s.first(12).presence || '(none)'} " \
        "changed_files_fingerprint=#{changed_files_fingerprint.to_s.first(12).presence || '(none)'}" \
        "#{rebased_selection_description(rebased_selection)} " \
        "against #{candidates.size} candidate validation(s): #{candidates.to_json}",
        kind: "system"
      )
    rescue StandardError => e
      log("merge_train_rebase: could not describe carry-forward candidates: #{e.class}: #{e.message}", kind: "system")
    end

    def rebased_selection_description(rebased_selection)
      return " (diff before the rebase unknown)" unless rebased_selection

      " (before the rebase #{rebased_selection.before_fingerprint.first(12)}: " \
        "#{rebased_selection.dropped.size} file(s) dropped, #{rebased_selection.gained.size} added)"
    end

    def current_landing_grader_fingerprint
      graph = TargetGraph::Compiler.compile(workspace.path)
      plan = LandingGraderPlan.landing(
        TargetGraph::GradePlan.for(workspace_path: workspace.path, graph: graph),
        repository: repository,
        job: job
      )
      GraderConclusionCache.fingerprint_for_plan(plan, target_graph: graph)
    rescue StandardError => e
      log("merge_train_rebase: could not fingerprint current landing graders for carry-forward: #{e.message}", kind: "system")
      nil
    end

    def changed_files_between(chdir, base, head)
      quiet_git.run("diff", "--name-only", "#{base}...#{head}", chdir: chdir)
        .split("\n").map(&:strip).reject(&:empty?)
    rescue StandardError => e
      log("merge_train_rebase: could not list changed files #{base.to_s.first(9)}...#{head.to_s.first(9)} for carry-forward: #{e.message}", kind: "system")
      nil
    end

    # The file lists are inputs, not progress: streamed, every changed path
    # of a large train became its own job log line.
    def quiet_git
      GitRunner.new(env: { "GIT_TERMINAL_PROMPT" => "0" }, workflow: workflow)
    end

    def skip_revalidated_grade_steps!(sha, source)
      log("merge_train_rebase: carried green grade across clean rebase (#{repository.slug}: trust_clean_rebase_grade, #{source.reason}); next landing will skip re-grading head #{sha.first(7)}", kind: "system")
      Step.suppress_cancel_cascade do
        cursor = step.next_step
        while cursor && cursor.kind != "merge_train_land_after_rebase"
          # A skipped retry_until barrier still gates everything after it:
          # StepDispatcher asks whether the loop's latest barrier succeeded,
          # and a skipped one never did. Carrying the grade forward retires
          # the whole loop, so say so -- otherwise the land step this method
          # deliberately leaves queued is never ready, gets no Run, and the
          # train sits there with no failure to show for it.
          mark_retry_until_barrier_superseded!(cursor) if retry_until_barrier_step?(cursor)
          cursor.skip_with_reason!("landing_validation_cached") if cursor.may_skip?
          cursor = cursor.next_step
        end
      end
    end

    def skip_agent_rebase!(reason:)
      next_step = step.next_step
      return unless next_step&.kind == "merge_train_agent_rebase"
      return unless next_step.may_skip?

      log("[#{step.kind}] skipping downstream step ##{next_step.id} (#{next_step.kind}): #{reason}")
      next_step.skip_with_reason!(reason)
    end
  end
end
