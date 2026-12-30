module Steps
  # Final step of Rebase workflow. Non-agentic. Force-pushes the
  # rebased branch to origin.
  #
  # Note: for clean auto-rebases this still runs after AgentRebase is
  # skipped, keeping "rebase succeeded" and "branch was pushed" as
  # separate workflow facts.
  class ForcePush < Base
    include PublicationStep
    LS_REMOTE_OBJECT_ID_PATTERN = /\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/.freeze

    def call
      if already_landed_auto_rebase?
        log("force_push: skipped — the branch's work is already on the base; pushing would empty the PR")
        return
      end

      if noop_auto_rebase?
        log("force_push: skipped — deterministic rebase was a no-op")
        finalize_job_detach!
        return
      end

      workspace.setup
      log("force_push: pushing rebased #{workspace.branch_name} (#{workflow.slug})")
      verify_latest_coding_handoff_fix!

      git = streaming_git(env: { "GIT_TERMINAL_PROMPT" => "0" })
      adopted = false
      GithubAuthenticatedGit.run(repository: repository, user: job.user, git: git, operation_type: "git_force_push", log: method(:log)) do |push_url|
        adopted = publish_rebased_branch!(git, push_url) == :adopted_remote
      end

      record_accepted_push!
      persist_rebase_diff_review_version!
      # An adopted head is somebody else's publication, not this clean rebase.
      carry_forward_landing_validation! unless adopted
      finalize_job_detach!
    rescue GithubPushProtection::Rejected => e
      handle_push_protection_rejection!(e) do
        git = streaming_git(env: { "GIT_TERMINAL_PROMPT" => "0" })
        GithubAuthenticatedGit.run(repository: repository, user: job.user, git: git, operation_type: "git_force_push_protection_repair", log: method(:log)) do |push_url|
          lease = publication_lease(git, push_url)
          next if lease == :adopted_remote

          git.run("-c", "core.hooksPath=/dev/null", "push", "--force-with-lease=refs/heads/#{workspace.branch_name}:#{lease}", push_url, "HEAD:refs/heads/#{workspace.branch_name}", chdir: workspace.path.to_s)
        end
      end
      persist_rebase_diff_review_version!
      carry_forward_landing_validation!
      finalize_job_detach!
    rescue GitRunner::GitError => e
      raise unless push_rejected?(e)

      message = "force_push: lease rejected for #{workspace.branch_name}; remote branch moved after Syrus fetched it. " \
                "Refusing to overwrite newer remote work."
      log(message)
      raise StepFailed, message
    end

    private

    def finalize_job_detach!
      detach = workflow.artifact("detach_job")
      return unless detach.is_a?(Hash)

      expected_head = streaming_git.run("rev-parse", "HEAD", chdir: workspace.path.to_s).strip
      evidence = JobDetachRepair.finalize!(
        job: job,
        destination_base: detach.fetch("destination_base"),
        expected_head: expected_head,
        reason: workflow.artifact("repair_reason"),
        former_parent_id: detach["former_parent_id"]
      )
      workflow.set_artifact!("detach_job_postconditions", evidence)
      log("force_push: verified detached branch, PR base, and Syrus topology")
    rescue StandardError => e
      workflow.set_artifact!("detach_job_failure", { "message" => e.message, "at" => Time.current.iso8601 })
      raise StepFailed, "detach_job: publication was partial and postconditions failed: #{e.message}"
    end

    def verify_latest_coding_handoff_fix!
      CodingHandoffRevisionGuard.verify_latest_fix!(
        workflow: workflow,
        job: job,
        git: streaming_git,
        workspace_path: workspace.path,
        base_ref: rebase_base_sha,
        log: method(:log)
      )
    rescue CodingHandoffRevisionGuard::MissingLatestFix => e
      log("force_push: #{e.message}", kind: "system")
      fail_with!(:handoff_fix_missing,
                 "force_push refused to publish a rebased branch missing the latest coding_handoff_fix: #{e.message}",
                 evidence: e.evidence)
    end

    def persist_rebase_diff_review_version!
      base_sha = rebase_base_sha
      current_head_sha = streaming_git.run("rev-parse", "HEAD", chdir: workspace.path.to_s).to_s.strip.presence
      return if base_sha.blank? || current_head_sha.blank?

      diff = diff_against_sha(base_sha)
      persist_diff_review_version!(base_sha: base_sha, head_sha: current_head_sha, diff: diff)
      run.update!(base_sha: base_sha, head_sha: current_head_sha)
    rescue StandardError => e
      log("[#{step.kind}] could not persist rebase diff review version: #{e.class}: #{e.message}", kind: "system")
    end

    def rebase_base_sha
      result = workflow.artifact("auto_rebase_result")
      result["base_sha"].to_s.presence if result.is_a?(Hash)
    end

    # Opt-in (Repository#trust_clean_rebase_grade): when a PR already
    # passed required graders and the only change since is a *clean*
    # (conflict-free, agent-untouched) rebase onto a new base, re-stamp
    # the landing validation for the just-pushed head/base so the next
    # auto_merge preflight skips re-grading. The operator accepts the
    # residual risk that a clean rebase can still produce a logical
    # conflict the graders would have caught. Recording the *exact*
    # post-rebase head/base SHAs keeps the consumer
    # (LandingValidationCache.valid_for?) unchanged and safe: a wrong
    # SHA is merely a cache miss (re-grade), never an unsafe merge.
    def carry_forward_landing_validation!
      return unless repository.trust_clean_rebase_grade?
      return record_agentic_rebase_touched_files! unless clean_auto_rebase?

      grader_fingerprint = current_landing_grader_fingerprint
      changed_files_fingerprint = current_changed_files_fingerprint
      base_ref = job.mergeability_base_ref.presence
      source = LandingValidationCache.carry_forward_source_for(
        job: job,
        base_ref: base_ref,
        # The base this rebase actually landed on, which is what the carried
        # grade would have to have been graded against.
        base_sha: rebase_base_sha.presence || job.mergeability_base_sha.presence,
        grader_fingerprint: grader_fingerprint,
        changed_files_fingerprint: changed_files_fingerprint,
        # The rebase was clean and the repository trusts that: the grade
        # carries onto the moved base.
        allow_base_move: true
      )
      unless source.reusable?
        log("force_push: did not carry green grade across clean rebase - #{source.reason}", kind: "system")
        return
      end

      head_sha = streaming_git.run("rev-parse", "HEAD", chdir: workspace.path.to_s).strip
      tree_sha = streaming_git.run("rev-parse", "HEAD^{tree}", chdir: workspace.path.to_s).to_s.strip.presence
      base_sha = job.mergeability_base_sha.presence
      if head_sha.blank? || base_sha.blank?
        log("force_push: did not carry green grade across clean rebase - current head/base SHA unavailable", kind: "system")
        return
      end

      LandingValidationCache.record!(
        workflow: workflow,
        head_sha: head_sha,
        tree_sha: tree_sha,
        base_sha: base_sha,
        base_ref: base_ref,
        grader_fingerprint: grader_fingerprint,
        changed_files_fingerprint: changed_files_fingerprint,
        validation_source: "clean_rebase"
      )
      LandingValidationManifest.carry_forward_from!(workflow: workflow, source_workflow: source.workflow, head_sha: head_sha, tree_sha: tree_sha, base_sha: base_sha, base_ref: base_ref)
      log("force_push: carried green grade across clean rebase (#{repository.slug}: trust_clean_rebase_grade, #{source.reason}); next landing will skip re-grading head #{head_sha.first(7)}")
    rescue StandardError => e
      Rails.logger.warn("[ForcePush] carry-forward landing validation failed for Workflow ##{workflow.id}: #{e.class}: #{e.message}")
      nil
    end

    # The rebase needed the agent. Record which files its resolution changed
    # compared with the mechanical rebase so the landing grade that follows can
    # re-run only the graders those files reach (LandingAgenticRebase) instead
    # of everything. Best-effort: with nothing recorded, landing re-validates
    # in full, exactly as it does without trust_clean_rebase_grade.
    def record_agentic_rebase_touched_files!
      result = workflow.artifact("auto_rebase_result")
      return unless result.is_a?(Hash) && result["succeeded"] == false && result["reason"] == "conflict"

      pre_head_sha = result["pre_sha"].to_s.presence
      base_sha = result["base_sha"].to_s.presence
      return if pre_head_sha.blank? || base_sha.blank?

      chdir = workspace.path.to_s
      touched = LandingAgenticRebase.touched_files(git: streaming_git, chdir: chdir, base_sha: base_sha, pre_head_sha: pre_head_sha)
      if touched.nil?
        log("force_push: could not determine which files the agent's rebase resolution touched; landing will re-validate in full", kind: "system")
        return
      end

      head_sha = streaming_git.run("rev-parse", "HEAD", chdir: chdir).strip
      LandingAgenticRebase.record!(
        workflow: workflow,
        head_sha: head_sha,
        base_sha: base_sha,
        base_ref: job.mergeability_base_ref.presence,
        pre_head_sha: pre_head_sha,
        touched_files: touched
      )
      log("force_push: agentic rebase touched #{touched.size} file(s) beyond the mechanical rebase; landing will re-run only graders covering them")
    rescue StandardError => e
      Rails.logger.warn("[ForcePush] recording agentic rebase touched files failed for Workflow ##{workflow.id}: #{e.class}: #{e.message}")
      nil
    end

    def current_landing_grader_fingerprint
      plan = RepoGradePlan.for(workspace.path)
      plan = LandingGraderPlan.landing(plan, repository: repository, job: job)
      GraderConclusionCache.fingerprint_for_plan(plan, target_graph: TargetGraph::Compiler.compile(workspace.path))
    rescue StandardError => e
      log("force_push: could not fingerprint current landing graders for carry-forward: #{e.message}", kind: "system")
      nil
    end

    def current_changed_files_fingerprint
      base_sha = job.mergeability_base_sha.presence || default_branch_ref
      files = streaming_git.run("diff", "--name-only", "#{base_sha}...HEAD", chdir: workspace.path.to_s)
        .split("\n").map(&:strip).reject(&:empty?)
      LandingValidationCache.changed_files_fingerprint(files)
    rescue StandardError => e
      log("force_push: could not fingerprint current changed-file selection for carry-forward: #{e.message}", kind: "system")
      nil
    end

    def clean_auto_rebase?
      result = workflow.artifact("auto_rebase_result")
      result.is_a?(Hash) && result["succeeded"] == true
    end

    # A rebase that dropped every commit leaves HEAD at the base tip. Pushing
    # that empties the PR and destroys the record of what the Job did, which is
    # exactly how the already-landed closed-PR regression's PR ended up with zero commits after its work had
    # already landed. `AutoRebase` refuses to push it; so does this step, since
    # a Run resumed from a failed step reaches here on its own.
    def already_landed_auto_rebase?
      result = workflow.artifact("auto_rebase_result")
      result.is_a?(Hash) && result["reason"] == ::AutoRebase::ALREADY_LANDED_REASON
    end

    def noop_auto_rebase?
      result = workflow.artifact("auto_rebase_result")
      result.is_a?(Hash) && result["changed"] == false && result["reason"] == "rebased"
    end

    # Force-pushes only over a remote head that is classified: the protected
    # head this rebase started from (recorded by auto_rebase or agent_rebase),
    # or a live head BranchTruth says this rebase may replace. A lease
    # rejection is classified again, since the writer that moved the branch
    # may have published exactly this rebase.
    def publish_rebased_branch!(git, push_url)
      lease = publication_lease(git, push_url)
      return :adopted_remote if lease == :adopted_remote

      git.run("push", "--force-with-lease=refs/heads/#{workspace.branch_name}:#{lease}", push_url,
              "HEAD:refs/heads/#{workspace.branch_name}", chdir: workspace.path.to_s)
      :pushed
    rescue GitRunner::GitError => e
      raise unless push_rejected?(e)

      truth = classify_live_remote(git, push_url, fetch_remote_branch!(git, push_url))
      return adopt_remote_head!(git, truth) if truth&.adopt_remote? || truth&.up_to_date?

      raise
    end

    def publication_lease(git, push_url)
      protected_head = expected_remote_sha || workflow.artifact(AgentRebase::PRE_SHA_ARTIFACT).presence
      return protected_head if protected_head

      live = current_remote_sha(git, push_url)
      return "" if live.blank?

      fetch_remote_branch!(git, push_url)
      truth = classify_live_remote(git, push_url, live)
      return live if truth.publish?
      return adopt_remote_head!(git, truth) if truth.adopt_remote? || truth.up_to_date?

      workflow.set_artifact!("branch_divergence", truth.to_h.slice("remote_sha", "local_sha", "relation", "outcome", "recommended_recovery").merge(
        "branch" => workspace.branch_name, "detected_at" => Time.current.iso8601, "message" => I18n.t("services.force_push.remote_holds_unrebased_work")
      ))
      fail_with!(:branch_diverged,
                 "force_push: #{workspace.branch_name} moved to #{live.first(9)} (#{truth.relation}); refusing to overwrite work this rebase does not carry",
                 evidence: truth.to_h)
    end

    def classify_live_remote(git, _push_url, live)
      return nil if live.blank?

      truth = BranchTruth.classify(
        git: git, chdir: workspace.path, local: "HEAD", remote: live,
        base: rebase_base_sha, rewritten_from: [ expected_remote_sha ].compact
      )
      log("force_push: #{workspace.branch_name} remote=#{live.first(9)} is #{truth.relation} -> #{truth.outcome}")
      truth
    end

    def adopt_remote_head!(git, truth)
      git.run("reset", "--hard", truth.remote_sha, chdir: workspace.path.to_s)
      workflow.set_artifact!(BranchTruth::ADOPTED_ARTIFACT, truth.to_h.merge(
        "branch" => workspace.branch_name, "context" => "force_push", "adopted_at" => Time.current.iso8601
      ))
      log("force_push: #{workspace.branch_name} already holds this rebase's work at #{truth.remote_sha.first(9)} (#{truth.relation}); adopting it instead of pushing")
      :adopted_remote
    end

    def fetch_remote_branch!(git, push_url)
      branch = workspace.branch_name
      git.run("fetch", push_url, "+refs/heads/#{branch}:refs/remotes/origin/#{branch}", chdir: workspace.path.to_s)
      git.run("rev-parse", "refs/remotes/origin/#{branch}", chdir: workspace.path.to_s).to_s.strip.presence
    rescue GitRunner::GitError
      nil
    end

    def current_remote_sha(git, push_url)
      ref = "refs/heads/#{workspace.branch_name}"
      output = git.run(
        "ls-remote", "--heads", push_url, ref,
        chdir: workspace.path.to_s
      )
      output.to_s.each_line do |line|
        fields = line.strip.split(/\s+/)
        next unless fields.length == 2

        sha, line_ref = fields
        return sha if line_ref == ref && sha&.match?(LS_REMOTE_OBJECT_ID_PATTERN)
      end

      ""
    end

    def expected_remote_sha
      auto_rebase_result = workflow.artifact("auto_rebase_result")
      return unless auto_rebase_result.is_a?(Hash)

      if auto_rebase_result["reason"] == "rebased" && auto_rebase_result["changed"] == true
        auto_rebase_result["post_sha"].presence
      else
        auto_rebase_result["pre_sha"].presence
      end
    end
  end
end
