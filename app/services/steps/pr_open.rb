module Steps
  # Final step of Initial / Retry workflows. Non-agentic. Pushes
  # the workflow branch to origin, then opens a PR against
  # default. Reads pr_title / pr_body from workflow.artifacts (set
  # by Steps::Summarize) and falls through to PrSummarizer or a
  # template if those are missing — same degradation hierarchy
  # the legacy RunJob has, just driven from artifacts now.
  #
  # Idempotent: if the Job already has a pr_number (retry on a
  # Job that already opened a PR), skip PR creation and just push
  # the new commits.
  class PrOpen < Base
    include PublicationStep

    recovers :branch_diverged, with: :branch, automatic: true, session: :fresh,
             target: :self, guidance: :none
    recovers :stack_base_rebase_conflict, with: :branch, automatic: false, session: :fresh,
             target: :branch_head, guidance: :none
    recovers :stack_base_validation_failed, with: :branch, automatic: false, session: :fresh,
             target: :branch_head, guidance: :none
    PUBLILIUS_SYRUS_QUOTES = [
      { latin: "Bis dat qui cito dat.", english: "He gives twice who gives quickly." },
      { latin: "Malum est consilium quod mutari non potest.", english: "It is a bad plan that admits of no modification." },
      { latin: "Deliberandum est diu quod statuendum est semel.", english: "What is decided once must be deliberated long." },
      { latin: "Nimium altercando veritas amittitur.", english: "By too much arguing, truth is lost." },
      { latin: "Dum differt vita transcurrit.", english: "While we delay, life passes by." },
      { latin: "Ex vitio alterius sapiens emendat suum.", english: "The wise man corrects his faults by observing those of others." },
      { latin: "Ibi semper est victoria ubi concordia est.", english: "Where there is unity there is always victory." },
      { latin: "Nemo scit quid possit nisi qui tentavit.", english: "No one knows what they can do until they try." },
      { latin: "Iniuriam qui facturus est iam facit.", english: "One who is about to do an injustice already does it." },
      { latin: "Bona opinio hominum tutior pecunia est.", english: "The good opinion of men is safer than money." },
      { latin: "Furor fit laesa saepius patientia.", english: "Patience when too often injured turns to rage." },
      { latin: "Dum aliquid superest, nihil perisse putandum est.", english: "While something remains, nothing should be thought lost." }
    ].freeze

    class BranchDiverged < StepFailed
      problem_code :branch_diverged
    end

    # The stack parent never held still (or the rebased work could not be
    # proven current): the completed work is retained, nothing stale is
    # published, and dependents stay blocked.
    class AwaitingStableBase < StepFailed
      problem_code :awaiting_stable_base
    end

    # Replaying the finished work onto the live parent conflicted. The
    # conflict-resolution branch (stack_base_agent_rebase) matches on
    # FAILURE_CODE; outside that branch the failure is final.
    class StackBaseRebaseConflict < StepFailed
      FAILURE_CODE = "stack_base_rebase_conflict".freeze
      ARTIFACT = "stack_base_rebase_conflict".freeze
      problem_code :stack_base_rebase_conflict
    end

    # The replay onto the live parent applied cleanly, but the combined tree
    # failed post-rebase validation. The parent is not moving: the child's
    # work is incompatible with the parent's new commits, so a retry fails
    # the same way. The repair branch (stack_base_agent_rebase replays the
    # work again, the landing_fix grade loop repairs the combined tree, then
    # one plain pr_open) matches on FAILURE_CODE.
    class StackBaseValidationFailed < StepFailed
      FAILURE_CODE = "stack_base_validation_failed".freeze
      ARTIFACT = "stack_base_validation_failed".freeze
      problem_code :stack_base_validation_failed
    end

    def call
      workspace.setup
      verify_coding_handoff_snapshot!
      restore_validated_implementation_if_missing!
      verify_latest_coding_handoff_fix!
      workflow.set_artifact!("publication_branch", workspace.branch_name)
      log("pr_open: checking PR open preconditions (#{workflow.slug})")
      restore_stack_base_repair_head!
      ensure_stack_base_fresh!
      recover_validated_head_dropped_from_publication!

      log("pr_open: pushing branch and opening PR (#{workflow.slug})")
      return if push_branch == :superseded

      confirm_published_stack_base!

      if job.pr_number.present?  # idempotent: upstream PR already open (non-fork or post-approval)
        log("pr_open: branch pushed for existing PR ##{job.pr_number}")
        transition_job_to_implemented!
        refresh_stack_footer
        post_dependency_audit_comment_if_present
        return
      end

      if job.fork_review_pr_number.present?  # idempotent: fork staging review PR already open
        log("pr_open: branch pushed for existing fork review PR ##{job.fork_review_pr_number}")
        transition_job_to_implemented!
        return
      end

      return if close_empty_new_publication_branch!

      if cross_fork?
        open_fork_review_pr
      elsif fork_to_upstream?
        open_upstream_pr
        post_dependency_audit_comment_if_present
      else
        open_pr
        post_dependency_audit_comment_if_present
      end
    end

    private

    # Finalization barrier for stacked Jobs: the parent may have been rebased
    # while this Job ran. Prove the completed branch descends from the live
    # parent head before anything is published, rebasing (and re-validating)
    # when it does not.
    def ensure_stack_base_fresh!
      @stack_base_rebased = false
      base = pr_base_branch
      return unless StackBaseFreshness.applicable?(job, base)

      git = streaming_git(env: { "GIT_TERMINAL_PROMPT" => "0" })
      result = stack_base_freshness(git, base).ensure_fresh!
      @stack_base_rebased = result.rebased?
      workflow.set_artifact!("stack_base_freshness", {
        "status" => result.status.to_s, "parent_ref" => result.parent_ref,
        "prepared_sha" => result.prepared_sha, "live_sha" => result.live_sha,
        "rebases" => result.rebases, "checked_at" => Time.current.iso8601
      }.compact)
      log("pr_open: stack base #{base} confirmed at #{result.live_sha} (#{result.status})")
    rescue StackBaseFreshness::RebaseConflict => e
      raise_stack_base_rebase_conflict!(e)
    rescue StackBaseFreshness::ValidationFailed => e
      raise_stack_base_validation_failed!(e)
    rescue StackBaseFreshness::Error => e
      raise_awaiting_stable_base!(e)
    end

    # The steps of the stack-base repair branch that leave the head the
    # trailing pr_open must publish: the replay onto the live parent, and
    # landing_fix's repairs on top of it.
    STACK_BASE_REPAIR_STEP_KINDS = %w[stack_base_agent_rebase landing_fix].freeze

    # The trailing pr_open of a stack-base repair branch publishes the head
    # that branch produced, which already descends from the parent head it
    # was replayed onto. A pr_open placed on a worker without that head used
    # to rebuild the branch from older work and replay it onto the parent
    # again: the replay that had been resolved conflicted once more and the
    # Job failed with its repaired work unpublished. Bring the repaired head
    # back (from the branch, its checkpoint, or the workflow's source
    # snapshot) before the freshness barrier decides whether a replay is
    # still needed. That then replays only if the parent moved since, from the
    # parent head the repair recorded.
    def restore_stack_base_repair_head!
      return unless StackBaseFreshness.applicable?(job, pr_base_branch)

      repaired = self.class.stack_base_repair_run(workflow)
      restore_run_checkpoint_if_needed!(repaired, context: "pr_open") if repaired
    end

    # The Run whose head the trailing pr_open of a stack-base repair branch
    # publishes: the newest stack_base_agent_rebase, or a landing_fix that
    # repaired the tree after it. nil outside a repair branch. (The simulator
    # asks the same question.)
    def self.stack_base_repair_run(workflow)
      succeeded = ->(kinds) { workflow.steps.where(kind: kinds).flat_map { |step| step.runs.select { |run| run.succeeded? && run.head_sha.present? } } }
      replay = succeeded.call(%w[stack_base_agent_rebase]).max_by { |run| [ run.created_at, run.id ] }
      return nil unless replay

      succeeded.call(STACK_BASE_REPAIR_STEP_KINDS)
        .select { |run| run.created_at >= replay.created_at }
        .max_by { |run| [ run.created_at, run.id ] }
    end

    VALIDATED_HEAD_RESTORED_ARTIFACT = "validated_head_restored".freeze
    # The steps whose latest successful Run head is the validated
    # implementation head every review and grader judged.
    VALIDATED_IMPLEMENTATION_STEP_KINDS = %w[implement run_skill coding_handoff_fix].freeze

    # Publishing starts from the validated implementation head. A new
    # publication branch with nothing against its base is a real "no changes"
    # outcome only when the validated changes are already in the base -- git
    # drops them from a stack-base replay as "patch contents already
    # upstream", and close_empty_new_publication_branch! files the Job as
    # no_changes. When they are not, the publication lost them: a replay that
    # started from the wrong commit, or a checkout rebuilt without them. That
    # used to fail the Job with "workspace HEAD does not contain the validated
    # implementation head" after a fully validated run. Instead, check the
    # validated head out again and replay it onto the live parent from its own
    # base, in this Run. If even that replay cannot carry the changes, the
    # agent resolves it like any other stack-base rebase conflict.
    def recover_validated_head_dropped_from_publication!
      return if workflow.trigger_kind == "coding_handoff" || published_review_branch?

      validated = expected_publication_head_sha
      return if validated.blank?

      git = streaming_git(env: { "GIT_TERMINAL_PROMPT" => "0" })
      return if current_head_sha(git) == validated

      verdict = validated_publication_verdict(git, validated)
      @validated_publication_verdict = verdict
      if verdict.status == :already_in_base
        log("pr_open: every change of the validated implementation head #{validated.first(12)} is already in #{verdict.base_ref}; nothing is left to publish")
      end
      return unless verdict.status == :lost

      restore_validated_head!(git, verdict)
      return unless StackBaseFreshness.applicable?(job, pr_base_branch)

      # Replay exactly the validated head's own commits: from the base it was
      # built on, not from whatever the lost publication was last rebased to.
      recorded = workflow.artifact(StackBaseFreshness::PREPARED_ARTIFACT)
      workflow.set_artifact!(StackBaseFreshness::PREPARED_ARTIFACT, (recorded.is_a?(Hash) ? recorded : {}).merge(
        "ref" => pr_base_branch, "sha" => verdict.own_base, "recorded_at" => Time.current.iso8601
      ).compact)
      ensure_stack_base_fresh!
      replayed = validated_publication_verdict(git, validated)
      @validated_publication_verdict = replayed
      return unless replayed.status == :lost

      checkout_workflow_branch_at!(validated)
      raise_stack_base_rebase_conflict!(StackBaseFreshness::RebaseConflict.new(
        "replaying the validated head #{validated.first(12)} onto #{pr_base_branch} did not preserve its changes",
        evidence: replayed.to_h.merge(
          "parent_ref" => pr_base_branch, "prepared_sha" => verdict.own_base,
          "live_sha" => git.run("rev-parse", replayed.base_ref, chdir: workspace.path.to_s).strip
        ).compact
      ))
    end

    def validated_publication_verdict(git, validated)
      base = pr_base_branch
      base_ref = fetch_pr_base_ref!(git, base)
      workspace.ensure_commits_present!([ validated ]) if workspace.respond_to?(:ensure_commits_present!)
      own_base = stack_base_freshness(git, base).own_base_of(validated) if StackBaseFreshness.applicable?(job, base)
      ValidatedPublication.classify(git: git, path: workspace.path, validated_head: validated, base_ref: base_ref, own_base: own_base)
    end

    def restore_validated_head!(git, verdict)
      lost_head = current_head_sha(git)
      checkout_workflow_branch_at!(verdict.validated_head)
      workflow.set_artifact!(VALIDATED_HEAD_RESTORED_ARTIFACT, verdict.to_h.merge(
        "branch" => workspace.branch_name, "lost_publication_head" => lost_head, "restored_at" => Time.current.iso8601
      ))
      log("pr_open: #{workspace.branch_name} at #{lost_head.first(12)} dropped the validated implementation head " \
          "#{verdict.validated_head.first(12)}, whose changes are not in #{verdict.base_ref}; restored it to publish from there")
    end

    def raise_stack_base_rebase_conflict!(error)
      workflow.set_artifact!(StackBaseRebaseConflict::ARTIFACT, error.evidence.merge(
        "message" => error.message,
        "detected_at" => Time.current.iso8601
      ))
      mark_failure_code!(StackBaseRebaseConflict::FAILURE_CODE)
      log("pr_open: replaying #{job.slug} onto its restacked parent conflicted; handing the conflict to the agent: #{error.message}")
      raise StackBaseRebaseConflict.new(error.message, evidence: error.evidence)
    end

    # Reported as awaiting_stable_base, a failed post-rebase validation was
    # retried with backoff: the same clean replay onto the same parent head
    # failed the same grader every time until the retry budget ran out, and
    # the Job sat failed with no PR and nothing left to re-drive it.
    #
    # The record names the graders the combined tree did not pass
    # (`unverified_graders`: the one that failed, and the ones the failure
    # stopped before they ran). The repair branch's grade loop judges exactly
    # those again (StackBaseValidationRegrade), whatever its changed-file
    # selection says, so it cannot pass a tree that failed here on graders it
    # never ran.
    def raise_stack_base_validation_failed!(error)
      workflow.set_artifact!(StackBaseValidationFailed::ARTIFACT,
                             self.class.stack_base_validation_record(error, Array(@post_rebase_validation_results)))
      mark_failure_code!(StackBaseValidationFailed::FAILURE_CODE)
      log("pr_open: #{job.slug} replayed cleanly onto its restacked parent but the combined tree failed validation; " \
          "handing it to the repair branch: #{error.message}")
      raise StackBaseValidationFailed.new(error.message, evidence: error.evidence)
    end

    # `results`: one { "name", "outcome" } per review grader, outcome
    # passed, failed, or not_run. (The simulator records the same shape.)
    def self.stack_base_validation_record(error, results)
      error.evidence.merge(
        "message" => error.message,
        "post_rebase_graders" => results.presence,
        "unverified_graders" => results.reject { |result| result["outcome"] == "passed" }.map { |result| result["name"] }.presence,
        "detected_at" => Time.current.iso8601
      ).compact
    end

    def stack_base_freshness(git, base)
      StackBaseFreshness.new(
        workflow: workflow, git: git, path: workspace.path, parent_ref: base,
        fetch_live: -> { live_stack_parent_sha(git, base) },
        validator: -> { post_rebase_validation_passed? },
        log: method(:log)
      )
    end

    def live_stack_parent_sha(git, base)
      ref = fetch_pr_base_ref!(git, base)
      git.run("rev-parse", ref, chdir: workspace.path.to_s).strip
    end

    # After the push and before the Job becomes dependency-satisfying: the
    # published head must still descend from the current parent head.
    def confirm_published_stack_base!
      base = pr_base_branch
      return unless StackBaseFreshness.applicable?(job, base)

      git = streaming_git(env: { "GIT_TERMINAL_PROMPT" => "0" })
      live = live_stack_parent_sha(git, base)
      return if ancestor?(git, live, "HEAD")

      # Git cannot make one push conditional on a *different* ref, so the
      # parent can still move between the final check and the push. Repair
      # the stale publication (before any PR is opened or the Job becomes
      # implemented) so obsolete ancestry is not left on the remote.
      rollback_stale_publication!(git)
      raise_awaiting_stable_base!(
        StackBaseFreshness::AwaitingStableBase.new(
          "#{base} moved to #{live} after publication; published head does not descend from it, so dependents were not released",
          evidence: { "parent_ref" => base, "live_sha" => live, "published_sha" => current_head_sha(git), "phase" => "post_publish" }
        )
      )
    end

    # Restores the remote branch to what it was before this publication
    # (deleting it if it did not exist), leased on the head we pushed so a
    # concurrent update is never clobbered.
    def rollback_stale_publication!(git)
      branch = workspace.branch_name
      # An adopted head is another writer's publication; this workflow pushed
      # nothing, so there is nothing of its own to take back. Restoring the
      # tip it saw before a rejected push would erase that writer's work
      # (F151).
      if @adopted_remote_publication
        log("pr_open: parent moved after #{branch} adopted the remote head; nothing of this workflow's to roll back")
        return
      end
      pushed = current_head_sha(git)
      previous = @pre_push_remote_sha
      refspec = previous.present? ? "#{previous}:refs/heads/#{branch}" : ":refs/heads/#{branch}"
      authenticated_git("git_pr_open_stale_rollback", git: git) do |push_url|
        git.run("push", "--force-with-lease=refs/heads/#{branch}:#{pushed}", push_url, refspec,
                chdir: workspace.path.to_s)
      end
      workflow.set_artifact!("stale_publication_rolled_back", {
        "branch" => branch, "pushed_sha" => pushed, "restored_sha" => previous, "at" => Time.current.iso8601
      }.compact)
      log("pr_open: parent moved during publication; rolled #{branch} back to #{previous.presence || 'absent'}")
    rescue GitRunner::GitError => e
      log("pr_open: could not roll back stale publication of #{branch}: #{e.message}", kind: "system")
    end

    def raise_awaiting_stable_base!(error)
      workflow.set_artifact!(StackBaseFreshness::AWAITING_ARTIFACT, error.evidence.merge(
        "reason" => error.class.name.demodulize.underscore,
        "message" => error.message,
        "detected_at" => Time.current.iso8601
      ))
      log("pr_open: awaiting stable base for #{job.slug}: #{error.message}")
      raise AwaitingStableBase.new(error.message, evidence: error.evidence)
    end

    POST_REBASE_VALIDATION_PHASE = "review".freeze

    # Runs the repository's required review-phase graders against the rebased
    # tree -- the bar this branch already met before review. It used to run
    # every required grader of every phase, one after another inside this
    # step: the full landing suite included, about 35 minutes per attempt,
    # repeated on every retry while a stacked parent kept moving. Landing
    # validation still grades the final tree with the landing set.
    # No configured graders means nothing to run.
    #
    # Each grader's outcome is kept (passed, failed, or not_run once an
    # earlier one failed) for the validation-failure record.
    def post_rebase_validation_passed?
      graders = post_rebase_graders
      @post_rebase_validation_results = []
      return true if graders.empty?

      passed = prepare_for_post_rebase_validation
      graders.each do |grader|
        outcome = if passed
          log("pr_open: post-rebase validation $ #{grader.command}")
          passed = post_rebase_command_passed?(grader.command, timeout: grader.timeout_minutes.minutes, kind: "grader", network: "grader")
          passed ? "passed" : "failed"
        else
          "not_run"
        end
        @post_rebase_validation_results << { "name" => grader.name, "outcome" => outcome }
      end
      passed
    end

    # The graders that need this checkout's dependencies normally run in
    # immutable checkouts of their own, so the rebased workspace may never
    # have installed them: `npm run lint` died on "eslint: not found" and the
    # stacked PR could not open. Run the repository's prepare plan first --
    # the same commands the prepare step runs, all idempotent.
    def prepare_for_post_rebase_validation
      plan = RepoPrepPlan.for(workspace.path)
      return true if plan.error? || plan.commands.empty?

      plan.commands.all? do |command|
        log("pr_open: post-rebase prepare $ #{command}")
        post_rebase_command_passed?(command, timeout: Prepare::PER_COMMAND_TIMEOUT, kind: "prepare", network: "prepare")
      end
    end

    def post_rebase_command_passed?(command, timeout:, kind:, network:)
      result = ProcessRunner.new(
        env: post_rebase_env,
        command: [ "bash", "-c", command ],
        mounts: ProcessRunner.mounts(workspace.path),
        network: network,
        timeout: timeout,
        kind: kind,
        run: run,
        workflow: workflow,
        on_output_chunk: ->(chunk) { log(chunk, kind: "grade_log") }
      ).run
      !result.timed_out && result.exit_status.to_i.zero?
    end

    # The environment Steps::Grader gives the same commands: the forwarded
    # worker env, the workspace's dependencies, the plugins' step environment,
    # and the base the workflow diffs against. Without SYRUS_BASE_REF a
    # focused grader guessed its base from the checkout's refs and selected a
    # different set of tests here than the grade loop that judges the repair.
    def post_rebase_env
      extra = workspace_dependency_env
        .merge(Prepare.prep_extra_env(scope: PrepareScope.for_workflow(workflow), workspace_path: workspace.path))
      base_ref = WorkflowWorkspace.base_ref_for(job, workflow: workflow)
      extra = extra.merge("SYRUS_BASE_REF" => base_ref) if base_ref.present?
      ProcessRunner.forwarded_env(Prepare.prep_env_forward, extra: extra)
    end

    def post_rebase_graders
      RepoGradePlan.for(workspace.path).graders.select do |grader|
        grader.required && Array(grader.phases).map(&:to_s).include?(POST_REBASE_VALIDATION_PHASE)
      end
    end

    # Publishes work that was just rebased onto a moved parent. The branch's
    # history was rewritten, so a plain push cannot work for an already
    # published branch; the lease pins the remote tip we observed so anything
    # pushed in between is rejected instead of overwritten.
    def push_stack_rebased_branch(git, push_url)
      branch = workspace.branch_name
      remote_sha = fetch_remote_branch!(git, push_url)
      @pre_push_remote_sha = remote_sha
      truth = classify_publication(git, remote_sha)
      return if truth.up_to_date?
      return adopt_remote_publication!(git, truth, context: "stack rebase publication") if truth.adopt_remote?

      unless truth.publish?
        record_branch_divergence!(git, "remote branch holds work the stack rebase did not preserve", remote_sha: remote_sha)
        raise BranchDiverged, branch_divergence_message
      end

      git.run("push", "--force-with-lease=refs/heads/#{branch}:#{truth.lease_sha}", push_url,
              "HEAD:refs/heads/#{branch}", chdir: workspace.path.to_s)
    rescue GitRunner::GitError => e
      raise unless push_rejected?(e)

      reclassify_rejected_publication!(git, push_url, "push lease rejected: remote branch moved during stack rebase publication")
    end

    # The one decision rule for "which copy of this branch is true" (see
    # BranchTruth). The base is the effective PR base as last fetched, so a
    # stack rebase's recreated parent commits never count as this branch's
    # work on either side.
    def classify_publication(git, remote_sha)
      @branch_truth = BranchTruth.classify(
        git: git, chdir: workspace.path, local: "HEAD", remote: remote_sha, base: publication_base_ref(git)
      )
      log("pr_open: #{workspace.branch_name} remote=#{remote_sha.to_s.first(9).presence || 'absent'} is #{@branch_truth.relation} -> #{@branch_truth.outcome}")
      @branch_truth
    end

    def publication_base_ref(git)
      @publication_base_ref ||= fetch_pr_base_ref!(git, pr_base_branch)
    rescue GitRunner::GitError => e
      log("pr_open: could not fetch the PR base for branch classification (#{e.message.to_s.lines.first.to_s.strip}); classifying without it", kind: "system")
      nil
    end

    # The remote already holds this workflow's work (it descends from local,
    # or carries the same patches on a base at least as fresh). Publishing
    # would only rewrite it back, so take it as the published head instead.
    def adopt_remote_publication!(git, truth, context:)
      git.run("reset", "--hard", truth.remote_sha, chdir: workspace.path.to_s)
      @adopted_remote_publication = true
      @pre_push_remote_sha = truth.remote_sha
      workflow.set_artifact!(BranchTruth::ADOPTED_ARTIFACT, truth.to_h.merge(
        "branch" => workspace.branch_name, "context" => context, "adopted_at" => Time.current.iso8601
      ))
      log("pr_open: #{workspace.branch_name} already holds this workflow's work at #{truth.remote_sha.first(9)} (#{truth.relation}); adopting it instead of pushing")
      :adopted_remote
    end

    # A push was rejected because the remote moved after Syrus looked at it.
    # Look again: the writer may have published exactly this work (a parallel
    # stack rebase), which is not a conflict.
    def reclassify_rejected_publication!(git, push_url, message)
      remote_sha = fetch_remote_branch!(git, push_url)
      truth = classify_publication(git, remote_sha)
      return adopt_remote_publication!(git, truth, context: "rejected publication") if truth.adopt_remote? || truth.up_to_date?

      record_branch_divergence!(git, message, remote_sha: remote_sha)
      raise BranchDiverged, branch_divergence_message
    end

    def verify_coding_handoff_snapshot!
      return unless workflow.trigger_kind == "coding_handoff"

      snapshot = workflow.artifact("coding_handoff")
      raise StepFailed, "coding handoff metadata is missing" unless snapshot.is_a?(Hash)

      expected_branch = snapshot["handoff_branch"].to_s
      expected_sha = snapshot["head_sha"].to_s
      raise StepFailed, "coding handoff branch is missing from metadata" if expected_branch.blank?
      raise StepFailed, "coding handoff head SHA is missing from metadata" if expected_sha.blank?
      raise StepFailed, "coding handoff branch mismatch: workflow has #{workspace.branch_name}, expected #{expected_branch}" unless workspace.branch_name == expected_branch

      git = streaming_git(env: { "GIT_TERMINAL_PROMPT" => "0" })
      actual_sha = current_head_sha(git)
      unless actual_sha == expected_sha || ancestor?(git, expected_sha, "HEAD")
        raise StepFailed, "coding handoff checkout is stale: HEAD is #{actual_sha}, expected descendant of #{expected_sha}"
      end

      diff = git.run("diff", "--name-only", "#{workspace.base_ref}...HEAD", chdir: workspace.path.to_s).strip
      raise StepFailed, "coding handoff branch has no changes against #{workspace.base_ref}" if diff.blank?
    end

    # Fork → in-instance upstream: open a single PR directly on the upstream
    # (head = fork branch, base = upstream default). The work branch was based
    # off the upstream's default tip (see Job#base_on_upstream_default?), so the
    # diff and PR line up. No staging PR on the fork.
    def open_upstream_pr
      title, body = pr_title_and_body
      upstream = job.base_repository
      upstream_client = GithubClient.for(repository: upstream, user: job.user)
      pr_number = PullRequestOpener.new(
        upstream,
        client: upstream_client,
        head_repository: repository
      ).open(
        branch: workspace.branch_name,
        title: title,
        body: body,
        job: job,
        base: pr_base_branch,
        require_commits: true
      )
      log("pr_open: opened upstream PR #{upstream.slug}##{pr_number} from #{repository.slug} (#{title.inspect})")
      job.update!(
        pr_number: pr_number,
        pr_repository_id: upstream.id,
        branch_name: workspace.branch_name
      )
      record_local_pr_link!(pr_number: pr_number, target_repository: upstream)
      transition_job_to_implemented!
      refresh_stack_footer
    rescue PullRequestOpener::NoCommitsBetween => e
      raise_pr_open_no_commits!(e)
    end

    # Opens a staging review PR on the fork (feature branch → fork default branch).
    # The operator (or any reviewer) approves this PR; PollForkReviewPrJob detects
    # the approval and calls ForkReviewApprover, which closes this PR and opens
    # the real upstream PR. The fork review PR is a review artifact only — never
    # intended to be merged as a landing step.
    def open_fork_review_pr
      if job.fork_review_pr_number.present?  # idempotent for retry
        log("pr_open: branch pushed for existing fork review PR ##{job.fork_review_pr_number}")
        transition_job_to_implemented!
        return
      end

      title, body = pr_title_and_body
      fork_client = GithubClient.for(repository: repository, user: job.user)
      pr_number = PullRequestOpener.new(repository, client: fork_client).open(
        branch: workspace.branch_name,
        title: fork_review_pr_title(title),
        body: fork_review_pr_body(body),
        job: job,
        base: pr_base_branch,
        require_commits: true
      )
      log("pr_open: opened fork review PR ##{pr_number} on #{repository.slug} (#{fork_review_pr_title(title).inspect})")
      job.update!(
        fork_review_pr_number: pr_number,
        branch_name: workspace.branch_name
      )
      transition_job_to_implemented!
    rescue PullRequestOpener::NoCommitsBetween => e
      raise_pr_open_no_commits!(e)
    end

    # Opens a PR on the job's effective target repository (non-fork path).
    def open_pr
      title, body = pr_title_and_body
      target_repo = job.effective_target_repository
      pr_number = open_pull_request_as_author(target_repo, title: title, body: body)
      log("pr_open: opened PR ##{pr_number} (#{title.inspect})")
      job.update!(
        pr_number: pr_number,
        pr_repository_id: target_repo.id,
        branch_name: workspace.branch_name
      )
      record_local_pr_link!(pr_number: pr_number, target_repository: target_repo)
      transition_job_to_implemented!
      refresh_stack_footer
    rescue PullRequestOpener::NoCommitsBetween => e
      raise_pr_open_no_commits!(e)
    end

    # A PR is authored by the Job's creator where they have a token. GitHub
    # refuses a pull request from someone who is not a collaborator on the
    # target repository -- a Job proposed by such a user, or claimed from one,
    # could otherwise never open its PR however often it was retried. Where the
    # repository has an active App credential, the App opens it instead, as it
    # already does for a creator with no token.
    def open_pull_request_as_author(target_repo, title:, body:)
      open_with = lambda do |client|
        PullRequestOpener.new(target_repo, client: client).open(
          branch: workspace.branch_name,
          title: title,
          body: body,
          job: job,
          base: pr_base_branch,
          require_commits: true
        )
      end

      author_client = GithubClient.for_authorship(repository: target_repo, job: job)
      if author_lacks_push_access?(target_repo, author_client)
        log("pr_open: the Job creator is not a collaborator on #{target_repo.slug}; opening the PR as the GitHub App")
        return open_with.call(GithubClient.for(repository: target_repo, user: job.user))
      end

      open_with.call(author_client)
    end

    # Reads the creator's permission on the target repository before opening
    # the PR, rather than waiting for GitHub to refuse it and reading its
    # message. Only relevant when there is an App credential to fall back to.
    # A failed read makes no claim: the PR is then opened as the creator and
    # any refusal surfaces as itself.
    def author_lacks_push_access?(target_repo, author_client)
      return false if job.credential_mode == "app" || job.bot_authored_pull_request?
      return false unless target_repo.app_credential_active?

      login = author_client.authenticated_login
      !%w[admin write].include?(author_client.collaborator_permission_level(target_repo.slug, login))
    rescue Octokit::Error
      false
    end

    # Additive write alongside the legacy pr_number/pr_repository_id columns
    # above — see config/syrus_docs/delivery_tracks.md's JobPrLink section.
    # Both existing pr_number call sites (in-repo PR, fork -> upstream PR)
    # resolve to role: "local": each is the one PR that actually lands this
    # Job's work, as opposed to a fork staging review PR (fork_review_pr_number,
    # left untouched here — see ForkReviewApprover) or a future promotion/
    # upstream-export/external-ingest link.
    def record_local_pr_link!(pr_number:, target_repository:)
      JobPrLink.record!(
        job: job,
        role: JobPrLink::ROLE_LOCAL,
        source_repository_id: repository.id,
        source_ref: workspace.branch_name,
        target_repository_id: target_repository.id,
        target_ref: pr_base_branch,
        pr_number: pr_number
      )
    end

    def raise_pr_open_no_commits!(error)
      fail_with!(
        :pr_open_no_commits_between,
        "pr_open: the publication branch has no commits against base",
        evidence: {
          branch: workspace.branch_name,
          base: pr_base_branch,
          detail: error.message.to_s.truncate(500)
        }
      )
    end

    def fork_review_pr_title(base_title)
      target_slug = job.target_repository&.slug || "upstream"
      "[Review] #{base_title} — approve to send to #{target_slug}"
    end

    def fork_review_pr_body(base_body)
      target_slug = job.target_repository&.slug || "upstream"
      header = <<~HEADER.strip
        > **Staging review** — approve or merge this PR to create a pull request on #{target_slug}.
        > This PR is a review artifact and will not be merged into this repository as a landing step.
      HEADER
      "#{header}\n\n#{base_body}"
    end

    # AASM events on Job mutate in-memory state via the after-callback but
    # don't persist; the save! is required for the transition to land in
    # the DB. Without it, the in-memory mutation also pre-empts
    # Workflow#propagate_succeed_to_job!'s `return unless job.running?`
    # guard, so the workflow-level catch-all never saves either.
    def transition_job_to_implemented!
      return unless job.may_mark_implemented?

      job.notify_job_implemented_on_transition = true
      job.mark_implemented!
      job.save!
    ensure
      job.notify_job_implemented_on_transition = false if job
    end

    def push_branch
      git = streaming_git(env: { "GIT_TERMINAL_PROMPT" => "0" })
      authenticated_git("git_pr_open_push", git: git) do |push_url|
        next push_stack_rebased_branch(git, push_url) if @stack_base_rebased

        if StackBaseFreshness.applicable?(job, pr_base_branch)
          @pre_push_remote_sha = fetch_remote_branch!(git, push_url)
          @pre_push_observed = true
        end

        if published_review_branch?
          outcome = verify_existing_pr_branch_not_diverged!(git, push_url)
          return :superseded if outcome == :superseded
          next if outcome.in?(%i[replaced_own_publication adopted_remote published_over_remote])
        end
        push_branch_to_remote(git, push_url)
      end
      record_accepted_push!
      persist_pushed_all_changes_version!
      :pushed
    rescue GithubPushProtection::Rejected => e
      handle_push_protection_rejection!(e) do
        authenticated_git("git_pr_open_push_protection_repair_push", git: git) do |push_url|
          git.run("-c", "core.hooksPath=/dev/null", "push", push_url, "HEAD:refs/heads/#{workspace.branch_name}", chdir: workspace.path.to_s)
        end
      end
      record_accepted_push!
      persist_pushed_all_changes_version!
      :pushed
    rescue GitRunner::GitError => e
      raise unless published_review_branch? && push_rejected?(e)

      return supersede_stale_publication!("push rejected after a newer workflow updated the PR branch") if stale_publication_workflow?

      record_branch_divergence!(git, e.message)
      raise BranchDiverged, branch_divergence_message
    end


    def push_branch_to_remote(git, push_url)
      args = publication_push_args(git, push_url)
      git.run(*args, chdir: workspace.path.to_s)
    rescue GitRunner::GitError => e
      raise unless push_rejected?(e)
      raise if published_review_branch?

      if args&.any? { |arg| arg.start_with?("--force-with-lease") }
        # The branch moved after we observed it; replacing it would silently
        # discard that writer's update. Adopt it when it already holds this
        # work, surface the divergence otherwise.
        return reclassify_rejected_publication!(git, push_url, "push lease rejected: remote branch moved during stacked publication")
      end

      force_push_unopened_publication_branch!(git, push_url, e)
    end

    # A stacked publication is conditional on the remote tip observed just
    # before it (or on the branch still being absent). Otherwise a concurrent
    # fast-forward could be accepted by a plain push and then silently erased
    # by the stale-publication rollback, which restores that observed tip.
    # Only fast-forward-equivalent pushes are leased; anything else keeps the
    # ordinary divergence handling.
    def publication_push_args(git, push_url)
      refspec = "HEAD:refs/heads/#{workspace.branch_name}"
      if @pre_push_observed && (@pre_push_remote_sha.blank? || ancestor?(git, @pre_push_remote_sha, "HEAD"))
        return [ "push", "--force-with-lease=refs/heads/#{workspace.branch_name}:#{@pre_push_remote_sha}", push_url, refspec ]
      end

      [ "push", push_url, refspec ]
    end

    def force_push_unopened_publication_branch!(git, push_url, error)
      remote_sha = fetch_remote_branch!(git, push_url)
      raise error if remote_sha.blank?

      branch = workspace.branch_name
      local_sha = current_head_sha(git)
      workflow.set_artifact!("pr_open_force_pushed_unopened_branch", {
        "branch" => branch,
        "remote_sha" => remote_sha,
        "local_sha" => local_sha,
        "detected_at" => Time.current.iso8601,
        "message" => "first PR publication found an existing remote branch"
      })
      log("pr_open: remote branch #{branch} already existed before PR creation; replacing it with force-with-lease")
      git.run(
        "push",
        "--force-with-lease=refs/heads/#{branch}:#{remote_sha}",
        push_url,
        "HEAD:refs/heads/#{branch}",
        chdir: workspace.path.to_s
      )
    end

    def published_review_branch?
      job.pr_number.present? || job.fork_review_pr_number.present?
    end

    def pr_base_branch
      RebaseTarget.branch_for(job: job, workflow: workflow)
    end

    def close_empty_new_publication_branch!
      return false if workflow.trigger_kind == "coding_handoff"

      git = streaming_git(env: { "GIT_TERMINAL_PROMPT" => "0" })
      base_branch = pr_base_branch
      base_ref = fetch_pr_base_ref!(git, base_branch)
      publication_head = current_head_sha(git)
      expected_head = expected_publication_head_sha

      diff = git.run("diff", "--name-only", "#{base_ref}...HEAD", chdir: workspace.path.to_s).strip
      return false if diff.present?

      already_in_base = @validated_publication_verdict&.status == :already_in_base
      # Reached only when recover_validated_head_dropped_from_publication!
      # could not even read the validated head: no checkpoint, branch or
      # snapshot still holds it. Every recoverable case was repaired before the
      # push.
      if expected_head.present? && publication_head != expected_head && !already_in_base && !ancestor?(git, expected_head, "HEAD")
        raise StepFailed,
          "pr_open: publication branch #{workspace.branch_name} has no changes against #{base_branch}, " \
          "and the validated implementation head is not available to publish from; " \
          "validated_head=#{expected_head}, publication_head=#{publication_head}"
      end

      reason = {
        "reason" => "empty_publication_branch",
        "message" => "publication branch has no unique changes against the effective PR base",
        "base_branch" => base_branch,
        "base_ref" => base_ref,
        "branch" => workspace.branch_name,
        "publication_head" => publication_head,
        "validated_head" => expected_head,
        "validated_changes" => (already_in_base ? "already_in_base" : nil),
        "validated_own_base" => (already_in_base ? @validated_publication_verdict.own_base : nil),
        "validated_paths" => (already_in_base ? @validated_publication_verdict.paths : nil),
        "detected_at" => Time.current.iso8601
      }.compact
      workflow.set_artifact!("no_pr_reason", reason)
      log("pr_open: closing #{job.slug} as not_needed; #{workspace.branch_name} has no changes against #{base_branch} (#{base_ref})")
      StateTransition.with_source("system") do
        workflow.request_job_closure!(job, "not_needed") if job.may_close?
      end
      true
    end

    def fetch_pr_base_ref!(git, base_branch)
      ref = "refs/remotes/origin/#{base_branch}"
      authenticated_git("git_pr_open_base_fetch", git: git, repository: pr_base_repository) do |fetch_url|
        begin
          git.run(
            "fetch",
            fetch_url,
            "+refs/heads/#{base_branch}:#{ref}",
            chdir: workspace.path.to_s
          )
        rescue GitRunner::GitError => e
          fallback_branch = job.effective_base_branch
          raise unless missing_remote_ref?(e) && base_branch != fallback_branch

          log("pr_open: derived base branch #{base_branch} no longer exists; falling back to #{fallback_branch}")
          workflow.set_artifact!(RebaseTarget::BASE_BRANCH_ARTIFACT, fallback_branch)
          ref = "refs/remotes/origin/#{fallback_branch}"
          git.run(
            "fetch",
            fetch_url,
            "+refs/heads/#{fallback_branch}:#{ref}",
            chdir: workspace.path.to_s
          )
        end
      end
      ref
    end

    def missing_remote_ref?(error)
      error.respond_to?(:kind) && error.kind == :ref_missing
    end

    def pr_base_repository
      if cross_fork?
        repository
      elsif fork_to_upstream?
        job.base_repository
      else
        job.effective_target_repository
      end
    end

    def expected_publication_head_sha
      latest_succeeded_run_for(validated_implementation_step_kinds)&.head_sha.to_s.presence
    end

    # A Job's work branch lives only in the workspace until this step pushes
    # it, and workspaces sit on node-local disk while each Run is claimed by
    # whichever worker is free. A Workflow that hops workers between
    # `implement` and here gets a fresh clone, finds no such branch on the
    # remote, and checks out a new one off the base -- so HEAD is the base tip
    # and the implementation is simply not present.
    #
    # `RunCheckpointPublisher` already pushes every mutation step's commit to a
    # durable remote ref for exactly this reason, and
    # `restore_run_checkpoint_if_needed!` already knows how to pull it back.
    # Only `summarize`/`summarize_amend` ever called it, so the step that
    # actually publishes the branch was the one step that could not recover --
    # several empty-workspace PR-open regressions all reached here with an empty workspace
    # and were caught by close_empty_new_publication_branch! only after the
    # empty branch had been pushed.
    #
    # Restoring is safe and cheap: it no-ops when the workspace already
    # contains the validated head, which is the overwhelmingly common case.
    def restore_validated_implementation_if_missing!
      source_run = latest_succeeded_run_for(validated_implementation_step_kinds)
      return if source_run.nil?
      # The validated SHA being absent does NOT mean the work is gone -- and
      # unlike summarize/summarize_amend, this step runs *after* the steps that
      # rewrite it. `summarize` amends the implement commit to the agent-authored
      # message, and format/generate commit on top, so by now the implement SHA
      # has normally been replaced by an equivalent commit. Restoring on that
      # signal alone reset the branch to the pre-amend commit and threw the amend
      # away: every PR got the templated "Implement: JOB-N" subject instead of
      # the agent's, and main went red on it. Only a branch with nothing of its
      # own is actually missing the work -- the worker-hop case this exists for.
      return if workflow_branch_has_commits_ahead_of_base?

      restore_run_checkpoint_if_needed!(source_run, context: "pr_open")
    rescue StandardError => e
      # Opportunistic recovery: if it cannot run, the step proceeds exactly as
      # it did before and close_empty_new_publication_branch! still refuses to
      # publish or to file the Job as "not_needed". A failed rescue attempt
      # must not become a worse failure than the one it was trying to repair.
      log("pr_open: could not restore the validated implementation checkpoint: #{e.class}: #{e.message}", kind: "system")
    end

    def validated_implementation_step_kinds
      VALIDATED_IMPLEMENTATION_STEP_KINDS
    end

    def verify_latest_coding_handoff_fix!
      return unless Workflows::CodingHandoff.revision_guard_applies?(workflow)

      CodingHandoffRevisionGuard.verify_latest_fix!(
        workflow: workflow,
        job: job,
        git: streaming_git,
        workspace_path: workspace.path,
        base_ref: workspace.base_ref,
        log: method(:log)
      )
    rescue CodingHandoffRevisionGuard::MissingLatestFix => e
      log("pr_open: #{e.message}", kind: "system")
      fail_with!(:handoff_fix_missing,
                 "pr_open refused to publish a branch missing the latest coding_handoff_fix: #{e.message}",
                 evidence: e.evidence)
    end

    def verify_existing_pr_branch_not_diverged!(git, push_url)
      remote_sha = fetch_remote_branch!(git, push_url)
      return if remote_sha.blank?

      truth = classify_publication(git, remote_sha)
      # Identical or a fast-forward: the ordinary push publishes it.
      return if truth.up_to_date? || (truth.publish? && !truth.rewrites_remote?)

      local_sha = truth.local_sha.presence || current_head_sha(git)
      return supersede_stale_publication!("remote PR branch moved because a newer workflow updated it", remote_sha: remote_sha, local_sha: local_sha) if stale_publication_workflow?
      return adopt_remote_publication!(git, truth, context: "existing PR branch") if truth.adopt_remote?
      return publish_over_remote!(git, push_url, truth) if truth.publish?
      return replace_own_publication!(git, push_url, remote_sha: remote_sha, local_sha: local_sha) if replaceable_own_publication?(remote_sha)

      record_branch_divergence!(git, "remote PR branch moved before push", remote_sha: remote_sha, local_sha: local_sha)
      raise BranchDiverged, branch_divergence_message
    end

    # Every remote-only patch is already in local, and local sits on a base
    # at least as fresh: replacing the remote loses nothing. Leased on the
    # classified head, so a writer that moves it in between is not erased.
    def publish_over_remote!(git, push_url, truth)
      branch = workspace.branch_name
      log("pr_open: #{branch} remote #{truth.remote_sha.first(9)} holds no work this workflow lacks (#{truth.relation}); replacing it")
      git.run("push", "--force-with-lease=refs/heads/#{branch}:#{truth.lease_sha}", push_url, "HEAD:refs/heads/#{branch}", chdir: workspace.path.to_s)
      workflow.set_artifact!("pr_open_published_over_remote", truth.to_h.merge("branch" => branch, "published_at" => Time.current.iso8601))
      :published_over_remote
    rescue GitRunner::GitError => e
      raise unless push_rejected?(e)

      reclassify_rejected_publication!(git, push_url, "push lease rejected: remote PR branch moved during publication")
    end

    # An implementation retry rebuilds the work from the base on purpose, so
    # the branch it publishes to never contains its new commits. When the
    # branch head is one Syrus itself pushed -- the attempt being retried, or
    # that attempt after a stack rebase rewrote it -- replacing it is the
    # point of the retry, not a conflict with someone else's work. Asking the
    # operator to choose left a Job "implemented" with a failed publication and
    # its approval tucked behind a "retry failed step" action. A head Syrus
    # never pushed (a human's commit) still stops and asks.
    def replaceable_own_publication?(remote_sha)
      workflow.artifact("implementation_retry") == true &&
        BranchPublication.published?(branch_name: workspace.branch_name, sha: remote_sha)
    end

    def replace_own_publication!(git, push_url, remote_sha:, local_sha:)
      branch = workspace.branch_name
      workflow.set_artifact!("pr_open_replaced_own_publication", {
        "branch" => branch, "remote_sha" => remote_sha, "local_sha" => local_sha, "replaced_at" => Time.current.iso8601
      })
      log("pr_open: #{branch} held Syrus's own earlier publication #{remote_sha.first(9)}; replacing it with this implementation retry")
      git.run("push", "--force-with-lease=refs/heads/#{branch}:#{remote_sha}", push_url, "HEAD:refs/heads/#{branch}", chdir: workspace.path.to_s)
      :replaced_own_publication
    end

    def fetch_remote_branch!(git, push_url)
      branch = workspace.branch_name
      git.run(
        "fetch", push_url, "+refs/heads/#{branch}:refs/remotes/origin/#{branch}",
        chdir: workspace.path.to_s
      )
      git.run("rev-parse", "refs/remotes/origin/#{branch}", chdir: workspace.path.to_s).strip
    rescue GitRunner::GitError => e
      return nil if missing_remote_ref?(e)

      raise
    end

    def ancestor?(git, ancestor, descendant)
      git.run("merge-base", "--is-ancestor", ancestor, descendant, chdir: workspace.path.to_s)
      true
    rescue GitRunner::GitError
      false
    end

    DIVERGENCE_COMMIT_LIMIT = 10

    def record_branch_divergence!(git, message, remote_sha: nil, local_sha: nil)
      resolved_remote = remote_sha.presence || remote_branch_sha(git)
      resolved_local = local_sha.presence || current_head_sha(git)
      publish_diverged_head_checkpoint!(resolved_local)

      workflow.set_artifact!("branch_divergence", {
        "branch" => workspace.branch_name,
        "remote_sha" => resolved_remote,
        "local_sha" => resolved_local,
        "detected_at" => Time.current.iso8601,
        "message" => message.to_s,
        # Captured here, while the workspace still exists, because this is the
        # only moment both sides are cheaply readable. The operator who has to
        # choose between these branches may see this hours later on a different
        # worker, where neither side can be recomputed.
        "comparison" => divergence_comparison(git, resolved_remote, resolved_local),
        # Why this is the genuinely ambiguous case, and the named recovery
        # (retry from the current PR branch) the reconciler performs for it.
        "branch_truth" => (@branch_truth.to_h if @branch_truth&.remote_sha == resolved_remote),
        "recommended_recovery" => BranchTruth::AMBIGUOUS_RECOVERY
      }.compact)
      artifact = workflow.artifact("branch_divergence")
      log("pr_open: branch diverged for #{workspace.branch_name}; remote=#{artifact['remote_sha']} local=#{artifact['local_sha']}")
    end

    def publish_diverged_head_checkpoint!(sha)
      return if sha.blank?

      run.update!(head_sha: sha)
      publish_run_checkpoint!
    rescue StandardError => e
      log("pr_open: could not publish branch divergence checkpoint: #{e.class}: #{e.message}", kind: "system")
    end

    # What each side has that the other does not. `discarded` is the answer to
    # the only question that actually matters when choosing "Replace PR
    # branch": what does replacing destroy?
    def divergence_comparison(git, remote_sha, local_sha)
      return nil if remote_sha.blank? || local_sha.blank?

      {
        "discarded" => divergence_commits(git, "#{local_sha}..#{remote_sha}"),
        "published" => divergence_commits(git, published_divergence_range(remote_sha, local_sha)),
        "published_base_ref" => divergence_published_base_ref,
        "discarded_files" => divergence_files(git, local_sha, remote_sha)
      }.compact.presence
    rescue StandardError => e
      log("pr_open: could not summarize branch divergence: #{e.class}: #{e.message}")
      nil
    end

    def published_divergence_range(remote_sha, local_sha)
      base_ref = divergence_published_base_ref
      return "#{base_ref}..#{local_sha}" if base_ref.present?

      "#{remote_sha}..#{local_sha}"
    end

    def divergence_published_base_ref
      workspace.base_ref.to_s.presence
    rescue StandardError
      nil
    end

    def divergence_commits(git, range)
      output = git.run(
        "log", "--no-merges", "--format=%h\x1f%an\x1f%aI\x1f%s",
        "-n", (DIVERGENCE_COMMIT_LIMIT + 1).to_s, range,
        chdir: workspace.path.to_s
      ).to_s
      rows = output.lines.map(&:chomp).reject(&:blank?).map do |line|
        sha, author, date, subject = line.split("\x1f", 4)
        { "sha" => sha, "author" => author, "date" => date, "subject" => subject }
      end
      {
        "commits" => rows.first(DIVERGENCE_COMMIT_LIMIT),
        "truncated" => rows.length > DIVERGENCE_COMMIT_LIMIT
      }
    rescue GitRunner::GitError
      nil
    end

    def divergence_files(git, local_sha, remote_sha)
      files = git.run("diff", "--name-only", "#{local_sha}...#{remote_sha}", chdir: workspace.path.to_s)
                 .to_s.lines.map(&:strip).reject(&:blank?)
      return nil if files.empty?

      { "files" => files.first(50), "truncated" => files.length > 50 }
    rescue GitRunner::GitError
      nil
    end

    def stale_publication_workflow?
      workflow.reload.superseded_by_newer_successful_publication?
    end

    def supersede_stale_publication!(message, remote_sha: nil, local_sha: nil)
      workflow.set_artifact!("retry_cancelled_reason", "superseded")
      workflow.set_artifact!("retry_cancelled_at", Time.current.iso8601)
      workflow.set_artifact!("superseded_publication", {
        "branch" => workspace.branch_name,
        "remote_sha" => remote_sha.presence,
        "local_sha" => local_sha.presence,
        "detected_at" => Time.current.iso8601,
        "message" => message
      }.compact)
      log("pr_open: #{workflow.slug} superseded; #{message}")
      WorkUnits::WorkflowCancellation.cancel!(
        workflow,
        reason: Workflow::SUPERSEDED_BY_NEWER_WORKFLOW_REASON,
        artifacts: workflow.artifacts
      )
      :superseded
    end

    def remote_branch_sha(git)
      git.run("rev-parse", "refs/remotes/origin/#{workspace.branch_name}", chdir: workspace.path.to_s).strip
    rescue GitRunner::GitError
      nil
    end

    def current_head_sha(git)
      git.run("rev-parse", "HEAD", chdir: workspace.path.to_s).strip
    end


    def branch_divergence_message
      "PR branch changed before Syrus could push #{workflow.slug}; choose whether to retry from the current PR branch or replace it with this workflow's output."
    end

    # Three-tier degradation, same shape as legacy
    # RunJob#open_pull_request_if_missing:
    #
    #   1. workflow.artifacts (preferred — agent-authored via
    #      submit_summary in the summarize step)
    #   2. PrSummarizer second-shot through the Workflow's agent
    #      provider (safety net if summarize didn't produce artifacts)
    #   3. templated default (last resort)
    def pr_title_and_body
      title, body = pr_title_and_body_from_artifacts
      title, body = pr_title_and_body_from_summarizer if title.blank? || body.blank?
      [ (title.presence || template_title), (body.presence || template_body) ].tap { |t, b|
        return [ t, compose_body(b) ]
      }
    end

    def pr_title_and_body_from_artifacts
      title = workflow.artifact("pr_title")
      body  = workflow.artifact("pr_body")
      return [ nil, nil ] if title.blank? || body.blank?
      log("[pr_open] using artifacts.pr_title: #{title.inspect}")
      [ title, body ]
    end

    def pr_title_and_body_from_summarizer
      issue = pr_summarizer_context
      log("[pr_open] no artifacts; falling back to PrSummarizer second-shot")
      summary = PrSummarizer.new(
        issue: issue,
        diff: run.agent_diff || workflow.steps.where(kind: "implement").last&.latest_run&.agent_diff,
        agent: agent_adapter,
        log_sink: ->(chunk, kind: nil) { log("[summarizer] #{chunk}", kind: kind) }
      ).call
      return [ nil, nil ] unless summary.success?
      log("[pr_open] using summarizer-authored title: #{summary.title.inspect}")
      [ summary.title, summary.body ]
    rescue StandardError => e
      log("[pr_open] summarizer failed: #{e.class}: #{e.message} — falling through to template")
      [ nil, nil ]
    end

    def pr_summarizer_context
      job.cron? ? job.synthetic_issue : GithubClient.for(repository: repository, user: job.user).fetch_issue(repository.slug, job.issue_number)
    end

    def compose_body(body)
      parts = []
      parts << "Closes ##{job.issue_number}" if job.issue?
      parts << "" if job.issue?
      parts << body
      if (testing = testing_section).present?
        parts << ""
        parts << testing
      end
      if job.direct? && (handle = BotIdentity.github_handle(job.user))
        parts << ""
        parts << "Triggered by @#{handle}"
      end
      parts << ""
      parts << latin_quote_footer
      parts << ""
      parts << "---"
      implement_run = workflow.steps.where(kind: "implement").last&.latest_run
      parts << attribution_footer(implement_run)
      PrCostFooter.apply(PrStackFooter.apply(parts.join("\n"), job), job)
    end

    def cross_fork?
      job.in_fork_review_mode?
    end

    def fork_to_upstream?
      job.base_on_upstream_default?
    end

    def refresh_stack_footer
      return unless job.parent_job.present? || job.stack_children.exists?

      [ job.parent_job, job ].compact.uniq.each do |stack_job|
        next if stack_job.pr_number.blank?

        pr_repo = stack_job.effective_pr_repository
        client = GithubClient.for(repository: pr_repo, user: job.user)
        pr = client.pull_request(pr_repo.slug, stack_job.pr_number, bypass_cache: true)
        body = PrCostFooter.apply(PrStackFooter.apply(pr.body.to_s, stack_job), stack_job)
        client.update_pull_request_body(pr_repo.slug, stack_job.pr_number, body)
      rescue Octokit::Error => e
        raise unless transient_github_error?(e)

        workflow.set_artifact!("stack_footer_refresh_warning", {
          "job_id" => stack_job.id,
          "pr_number" => stack_job.pr_number,
          "repository" => pr_repo.slug,
          "error_class" => e.class.name,
          "message" => e.message.to_s,
          "detected_at" => Time.current.iso8601
        })
        log(
          "pr_open: transient GitHub error refreshing stack footer for " \
          "#{pr_repo.slug}##{stack_job.pr_number}: #{e.class}: #{e.message}"
        )
      end
    rescue Octokit::TooManyRequests, Octokit::ServerError => e
      log("[pr_open] failed to refresh stack footer: #{e.class}: #{e.message}")
    end

    def transient_github_error?(error)
      error.respond_to?(:response_status) && error.response_status.to_i >= 500
    end

    def post_dependency_audit_comment_if_present
      pr_comment_body = workflow.artifact("dependency_audit")&.[]("pr_comment_body")
      return unless pr_comment_body.present?

      pr_number = job.pr_number
      return unless pr_number.present?

      pr_repo   = job.effective_pr_repository
      client    = GithubClient.for_authorship(repository: pr_repo, job: job)
      repo_slug = pr_repo.slug

      existing = client.pr_issue_comments(repo_slug, pr_number).find do |comment|
        BotIdentity.for(job).authored_github_comment?(comment) &&
          comment.body.to_s.include?(DependencyAuditReport::PrCommentFormatter::MARKER)
      end

      if existing
        begin
          client.update_issue_comment(repo_slug, existing.id, pr_comment_body)
          log("[pr_open] updated dependency audit comment ##{existing.id} on PR ##{pr_number}")
        rescue => e
          log("[pr_open] failed to update dependency audit comment ##{existing.id}: #{e.class}: #{e.message} — posting new comment")
          client.add_issue_comment(repo_slug, pr_number, pr_comment_body)
        end
      else
        client.add_issue_comment(repo_slug, pr_number, pr_comment_body)
        log("[pr_open] posted dependency audit comment on PR ##{pr_number}")
      end
    rescue => e
      log("[pr_open] failed to post dependency audit comment: #{e.class}: #{e.message}")
    end

    def attribution_footer(implement_run)
      provider = implement_run&.agent_provider.presence || workflow.agent_provider.presence
      author = provider.present? ? provider.titleize : "an LLM"

      details = []
      details << "Run took #{implement_run&.agent_turns || '?'} turn(s)" unless provider == "codex"
      details << "trigger=#{workflow.trigger_kind}"

      "*Authored by #{author} (#{details.join(', ')}). Review carefully.*"
    end

    def testing_section
      test_plan = workflow.artifact("test_plan")
      return if test_plan.blank?

      steps = Array(test_plan["steps"] || test_plan[:steps]).map(&:to_s).map(&:strip).reject(&:empty?)
      notes = (test_plan["notes"] || test_plan[:notes]).to_s.strip
      return if steps.empty? && notes.blank?

      lines = [
        "## Test Plan",
        "",
        "```sh",
        "syrus checkout #{job.slug}",
        "```",
        ""
      ]
      steps.each { |step| lines << "- #{step}" }
      if notes.present?
        lines << ""
        lines << notes
      end
      lines.join("\n")
    end

    def latin_quote_footer
      q = PUBLILIUS_SYRUS_QUOTES.sample
      "> *\"#{q[:latin]}\"* — [Publilius Syrus](https://en.wikipedia.org/wiki/Publilius_Syrus)"
    end

    def template_title
      if job.cron?
        "[syrus] scheduled: #{origin_label}"
      else
        "[syrus] #{repository.slug}##{job.issue_number}"
      end
    end

    # The origin names itself; core does not know what a schedule is called.
    # Falls back to the raw identifier when the owning plugin is gone.
    def origin_label
      Job::Origin.label(job).presence || "task ##{job.origin_id}"
    end

    def template_body
      if job.cron?
        "Opened by a Syrus scheduled task (`#{origin_label}`).\n\nReview the diff carefully — this PR was authored by an LLM."
      else
        "Closes ##{job.issue_number}\n\nOpened by Syrus from issue ##{job.issue_number}.\n\nReview the diff carefully — this PR was authored by an LLM."
      end
    end
  end
end
