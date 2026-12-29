module Steps
  # Builds the integration branch: start at the base tip, then integrate
  # each member's branch in topological order by REBASING the member's
  # commits onto the growing integration tip.
  #
  # The mechanical `git rebase` runs first — a member that only needs to
  # move forward (or whose changes don't overlap) replays cleanly with no
  # agent. On a conflict (any rebase error), Syrus leaves that rebase
  # (already targeting the integration branch) in progress and hands it to
  # the agent in a single call to resolve AND complete. Syrus then
  # verifies the outcome deterministically and fast-forwards.
  #
  # Verification is by observable end-state, NOT by rebase-internal refs:
  # `REBASE_HEAD` persists even after a rebase completes, so it can't tell
  # "still rebasing" from "done". Instead we (a) check out the scratch
  # branch — which fails if a rebase is genuinely mid-flight — then (b)
  # require a clean worktree and (c) that the integration branch is an
  # ancestor of the result (so a wrong-base rebase is caught).
  class MergeTrainBuild < Base
    include MergeTrainStep

    # A changed member head invalidates the operator's confirmation.
    recovers :branch_diverged, with: :escalate, automatic: false,
             session: :fresh, target: :self, guidance: :none

    # This step owns the integration workspace. Retrying a run-scoped
    # transient in place would reuse a partially built train, so the merge
    # train policy rebuilds the whole unit instead.
    Problem::Kind.entries.select { |problem| problem.scope == :run && problem.retryable }.each do |problem|
      recovers problem.code, with: :rebuild_unit, automatic: true,
               session: :fresh, target: :self, guidance: :none
    end

    def call
      train = merge_train
      members = train.members.preload(:job).to_a
      raise StepFailed, "merge_train: no members to build" if members.empty?

      workspace.setup
      @chdir = workspace.path.to_s
      @git = streaming_git(env: { "GIT_TERMINAL_PROMPT" => "0", "GIT_EDITOR" => "true" })
      @integration = train.integration_branch.presence || train.default_integration_branch

      fetch_branch!(train.base_branch)
      base_sha = @git.run("rev-parse", "FETCH_HEAD", chdir: @chdir).strip
      workflow.set_artifact!("merge_train_base_sha", base_sha)
      discard_unfinished_integration!
      @git.run("checkout", "-B", @integration, "FETCH_HEAD", chdir: @chdir)
      log("merge_train: integration branch #{@integration} started at #{train.base_branch}@#{base_sha.first(9)}")

      members.each do |row|
        member = row.job
        branch = member.branch_name
        raise StepFailed, "merge_train: member #{member.slug} has no branch" if branch.blank?

        fetch_branch!(branch)
        record_head!(row)
        integrate!(member, branch)
      end

      MergeTrainFixReplay.new(
        workflow: workflow,
        train: train,
        git: @git,
        chdir: @chdir,
        fetch_branch: method(:fetch_branch!),
        log: method(:log)
      ).call

      @git.run("checkout", @integration, chdir: @chdir)
      sha = @git.run("rev-parse", "HEAD", chdir: @chdir).strip
      tree_sha = @git.run("rev-parse", "HEAD^{tree}", chdir: @chdir).strip
      train.update!(integration_branch: @integration, integration_sha: sha, state: "grading")
      log("merge_train: built #{@integration} at #{sha.first(9)} (#{members.size} member(s) integrated)")
      publish_integration_branch!(sha)
      decision = LandingValidationCache.reusable_for?(
        job: job,
        head_sha: sha,
        tree_sha: tree_sha,
        base_sha: base_sha,
        base_ref: train.base_branch,
        grader_fingerprint: current_grader_fingerprint,
        changed_files_fingerprint: current_changed_files_fingerprint(base_sha)
      )
      if decision.reusable? && decision.match_type == "exact_head"
        LandingThroughputMetrics.record_validation_decision!(
          workflow: workflow,
          decision: decision,
          context: "merge_train",
          head_sha: sha,
          base_sha: base_sha
        )
        log_cached_validation_reuse(sha, decision)
      elsif decision.reusable?
        log("merge_train: cached grading validation matched #{sha.first(7)} before reconciliation (#{decision.match_type}) - deferring skip decision until merge_train_reconcile", kind: "system")
      else
        LandingThroughputMetrics.record_validation_decision!(
          workflow: workflow,
          decision: decision,
          context: "merge_train",
          head_sha: sha,
          base_sha: base_sha
        )
        log("merge_train: landing graders will run - #{decision.reason}", kind: "system")
      end
    end

    private

    # Publish the integration branch as soon as it exists, and record it as
    # the workspace's required branch.
    #
    # Everything above this line happened in one workspace on one worker, and
    # workspaces sit on node-local disk while each Run is claimed by whichever
    # worker is free. A Workflow therefore resumes on a different machine
    # routinely -- this train hopped three times in two hours -- and finds no
    # workspace to reuse. Before this, the re-clone had nothing to check out
    # (the integration branch was local-only) and fell back to the Job's own
    # branch, so the grade loop, its repairs, and finally `merge_train_land`'s
    # `push HEAD:` all pointed at a single member branch.
    #
    # Pushing here makes the branch reproducible anywhere; the artifact makes
    # WorkflowWorkspace demand it rather than substitute something plausible.
    # Together they turn a silent wrong-tree run into either a correct
    # workspace or a loud failure. Publishing early is safe: the name is
    # unique per train, CI only builds `main` and pull requests, and
    # `merge_train_land` force-pushes this same ref moments later anyway.
    def publish_integration_branch!(sha)
      GithubAuthenticatedGit.run(repository: repository, user: job.user, git: @git, operation_type: "git_merge_train_publish", log: method(:log)) do |url|
        lease_args = integration_push_lease_args(
          @git, @chdir, @integration, url, train: merge_train, context: "merge_train_build"
        )
        @git.run("push", *lease_args, url, "#{@integration}:refs/heads/#{@integration}", chdir: @chdir)
      end
      # Give later `--force-with-lease` pushes a baseline to compare against;
      # pushing to a URL rather than a named remote leaves no tracking ref.
      @git.run("update-ref", "refs/remotes/origin/#{@integration}", sha, chdir: @chdir)
      workflow.set_artifact!(WorkflowWorkspace::REQUIRED_BRANCH_ARTIFACT, @integration)
      log("merge_train: published #{@integration} so the rest of the chain is worker-independent")
    end

    def fetch_branch!(branch)
      GithubAuthenticatedGit.run(repository: repository, user: job.user, git: @git, operation_type: "git_merge_train_fetch", log: method(:log)) do |url|
        @git.run("fetch", url, "refs/heads/#{branch}", chdir: @chdir)
      end
    end

    # The fetched commit is authoritative even if polling lagged dispatch.
    # A repair must never silently substitute a new commit for the one confirmed.
    def record_head!(member)
      sha = @git.run("rev-parse", "FETCH_HEAD", chdir: @chdir).strip
      if workflow.artifact("rebuilt_from_train_id") && member.head_sha != sha
        fail_with!(:branch_diverged, "Merge train member head changed",
          evidence: { member_job_id: member.job_id, expected_sha: member.head_sha, fetched_sha: sha })
      end
      member.update!(head_sha: sha) unless member.head_sha == sha
    end

    # Replay the member's commits onto the integration tip on a scratch
    # branch, then fast-forward the integration branch to the result.
    def integrate!(member, branch)
      GitMergeDrivers.register!(git: @git, path: @chdir)
      temp = "__mt_member_#{member.id}"
      previous_tip = @git.run("rev-parse", @integration, chdir: @chdir).strip
      @git.run("checkout", "-B", temp, "FETCH_HEAD", chdir: @chdir)

      begin
        @git.run("rebase", @integration, chdir: @chdir) # mechanical, clean path
      rescue GitRunner::GitError
        resolve_with_agent!(member, branch)
      end

      verify_rebased!(branch, temp, member)
      @git.run("checkout", @integration, chdir: @chdir)
      @git.run("merge", "--ff-only", temp, chdir: @chdir)
      new_tip = @git.run("rev-parse", @integration, chdir: @chdir).strip
      record_member_commits!(member, previous_tip, new_tip)
      @git.run("branch", "-D", temp, chdir: @chdir)
    end

    # `git rev-list --reverse previous..new` enumerates exactly this
    # member's rebased commits (including any agent conflict-resolution
    # commit from resolve_with_agent!), oldest first. Additive bookkeeping
    # alongside the member's PR/branch state; any failure here must not
    # fail the build.
    def record_member_commits!(member, previous_tip, new_tip)
      return if previous_tip == new_tip

      shas = @git.run("rev-list", "--reverse", "#{previous_tip}..#{new_tip}", chdir: @chdir)
        .to_s.split("\n").map(&:strip).reject(&:empty?)

      shas.each_with_index do |sha, position|
        LandedCommit.create!(landable: member, sha: sha, kind: "implementation", position: position)
      end
    rescue StandardError => e
      log("merge_train: could not record landed commits for #{member.branch_name}: #{e.class}: #{e.message}", kind: "system")
    end

    # Hand the in-progress (correctly-targeted) rebase to the agent to
    # resolve and complete. Single agent call; outcome is checked by
    # verify_rebased!.
    def resolve_with_agent!(member, branch)
      log("merge_train: conflict integrating #{branch}; agent resolving the in-progress rebase", kind: "system")
      run.update!(prompt: conflict_prompt(member, branch))
      run_agent(prompt: run.prompt)
    end

    # Deterministic verification of a correct integration:
    #   1. The scratch branch can be checked out — fails if a rebase is
    #      still mid-flight (git refuses checkout during a rebase).
    #   2. Clean worktree (no leftover conflict markers / edits).
    #   3. The integration branch is an ancestor of the result, i.e. the
    #      member was rebased onto the integration tip (not master, etc.).
    def verify_rebased!(branch, temp, member)
      begin
        @git.run("checkout", temp, chdir: @chdir)
      rescue GitRunner::GitError
        abort_rebase!
        fail_with!(:merge_train_rebase_conflict, "merge_train: rebase for #{branch} was not completed",
                   evidence: { branch: branch, member_job_id: member.id })
      end

      status = @git.run("status", "--porcelain", chdir: @chdir).to_s.strip
      unless status.empty?
        fail_with!(:merge_train_rebase_conflict, "merge_train: integrating #{branch} left a dirty worktree",
                   evidence: { branch: branch, member_job_id: member.id })
      end

      begin
        @git.run("merge-base", "--is-ancestor", @integration, temp, chdir: @chdir)
      rescue GitRunner::GitError
        fail_with!(:merge_train_rebase_conflict, "merge_train: #{branch} was not rebased onto the integration branch",
                   evidence: { branch: branch, member_job_id: member.id })
      end
    end

    def abort_rebase!
      @git.run("rebase", "--abort", chdir: @chdir)
    rescue GitRunner::GitError
      nil
    end

    # `integrate!` deliberately leaves a conflicted rebase in progress when it
    # hands a member to the agent to resolve. An attempt that dies before that
    # rebase is finished -- a cancelled run, a replaced pod, a failed agent --
    # leaves the index unmerged in a workspace that later attempts reuse. From
    # then on the build's very first `git checkout -B` exits 1 with "you need
    # to resolve your current index first", naming whichever file is still
    # unmerged: db/schema.rb, most often, since nearly every migration touches
    # it. The workspace cannot recover on its own, so the train fails
    # identically on every retry -- and because the checkout dies before any
    # member is touched, the failure is still attributed to the members' code
    # rather than to the stuck checkout that actually caused it.
    #
    # Discarding is safe *here* even though `git_state_corrupt` is deliberately
    # non-retryable elsewhere (Problem::Kind) on the grounds that a corrupt
    # workspace may hold unpushed agent work worth an operator's review. This
    # build reconstructs the integration branch from FETCH_HEAD and re-integrates
    # every member from its pushed branch on each run, and `reset --hard` leaves
    # committed work reachable, so the only thing given up is a half-finished
    # conflict resolution that the retry redoes from scratch anyway -- and whose
    # presence is the very thing stopping the retry from starting.
    #
    # This build recreates the integration branch from FETCH_HEAD, so nothing
    # in the worktree is worth preserving. Abandon whatever was in flight and
    # reset to a state that can be checked out. Untracked files do not block
    # `checkout -B` and are deliberately left alone: `git clean -x` here would
    # discard vendor/bundle and node_modules and make every attempt pay for a
    # full dependency install.
    def discard_unfinished_integration!
      unmerged = unmerged_index_paths
      return if unmerged.empty?

      log("merge_train: workspace index was left unmerged by an earlier attempt " \
          "(#{unmerged.first(5).join(', ')}#{unmerged.size > 5 ? ", +#{unmerged.size - 5} more" : ''}); " \
          "discarding it before rebuilding the integration branch")

      %w[rebase merge cherry-pick].each do |operation|
        begin
          @git.run(operation, "--abort", chdir: @chdir)
        rescue GitRunner::GitError
          nil # No such operation in progress, which is the normal case.
        end
      end

      begin
        @git.run("reset", "--hard", chdir: @chdir)
      rescue GitRunner::GitError
        nil
      end
    end

    # The precise condition that makes `git checkout -B` refuse: entries left
    # in the index at a stage other than 0. Checking this rather than aborting
    # unconditionally keeps the happy path untouched -- and keeps this out of
    # the way of the step's own, deliberate `abort_rebase!` calls.
    def unmerged_index_paths
      @git.run("ls-files", "--unmerged", chdir: @chdir)
          .to_s.split("\n").filter_map { |line| line.split("\t").last&.strip }.uniq
    rescue GitRunner::GitError
      []
    end

    def conflict_prompt(member, branch)
      Prompts::MergeTrainConflict.new(
        repo_slug: repository.slug,
        member_branch: branch,
        integration_branch: @integration,
        pr_number: member.pr_number
      ).to_s
    end

    def current_grader_fingerprint
      plan = RepoGradePlan.for(workspace.path)
      plan = fast_grader_plan(plan)
      GraderConclusionCache.fingerprint_for_plan(plan, target_graph: TargetGraph::Compiler.compile(workspace.path))
    rescue StandardError => e
      log("merge_train: could not fingerprint current landing graders: #{e.message}", kind: "system")
      nil
    end

    def current_changed_files_fingerprint(base_sha)
      files = @git.run("diff", "--name-only", "#{base_sha}...HEAD", chdir: @chdir)
        .split("\n").map(&:strip).reject(&:empty?)
      LandingValidationCache.changed_files_fingerprint(files)
    rescue StandardError => e
      log("merge_train: could not fingerprint current changed-file selection: #{e.message}", kind: "system")
      nil
    end

    def fast_grader_plan(plan)
      LandingGraderPlan.landing(plan, repository: repository, job: job)
    end

    def log_cached_validation_reuse(sha, decision)
      log("merge_train: reusing cached grading validation (#{decision.match_type}) for #{sha.first(7)} - #{decision.reason}", kind: "system")
    end
  end
end
