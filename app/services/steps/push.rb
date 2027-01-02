module Steps
  # Final step of PrFeedback / CiFailure workflows. Non-agentic.
  # Pushes the existing branch to origin (no PR opening — PR
  # already exists from the original Initial workflow).
  class Push < Base
    include PublicationStep

    recovers :publication_target_changed, with: :escalate, automatic: false,
             session: :fresh, target: :self, guidance: :none

    class RemoteBranchAdvancedRebaseConflict < StepFailed
      FAILURE_CODE = "remote_branch_advanced_rebase_conflict".freeze
      problem_code :branch_diverged
    end

    class PublicationTargetChanged < StepFailed
      FAILURE_CODE = "publication_target_changed".freeze
      problem_code :publication_target_changed
    end

    def call
      Generate.require_verified_landing!(workflow)
      workspace.setup
      if Workflows.for(trigger_kind: workflow.trigger_kind).skip_push?(workflow)
        log("push: skipped because publication was disabled or the repair snapshot has no changes")
        verify_manual_break_glass_outcomes!
        return
      end

      verify_publication_target!
      log("push: pushing branch #{workspace.branch_name} (#{workflow.slug})")
      git = streaming_git(env: { "GIT_TERMINAL_PROMPT" => "0" })
      begin
        authenticated_git("git_push", git: git) { |push_url| publish_branch(git, push_url) }
      rescue GithubPushProtection::Rejected => e
        handle_push_protection_rejection!(e) do
          authenticated_git("git_push_protection_repair_push", git: git) do |push_url|
            publish_branch(git, push_url, skip_hooks: true)
          end
        end
      end
      record_accepted_push!
      persist_pushed_all_changes_version!
      verify_publication_target!
      apply_job_metadata_refresh
      update_managed_pr_footers unless refreshed_job_metadata_applied?
      verify_manual_break_glass_outcomes!
    end

    private

    def verify_publication_target!
      return unless workflow.trigger_kind == Workflows::BreakGlassRepair.trigger_kind

      target = workflow.artifact("break_glass_publication_target")
      return if target == ::ManualAgenticRun.publication_target(job) &&
        target == ::ManualAgenticRun.publication_target(Job.find(job.id)) &&
        workspace.branch_name == target.fetch("branch_name")

      mark_failure_code!(PublicationTargetChanged::FAILURE_CODE)
      raise PublicationTargetChanged, I18n.t("repairs.target_changed")
    end

    def break_glass_remote_head
      return unless workflow.trigger_kind == Workflows::BreakGlassRepair.trigger_kind

      BreakGlassEffect.operator_for(run)
      GithubClient.for(repository:, user: job.user).branch_head_sha(repository.slug, workspace.branch_name).presence ||
        raise(BreakGlass::GithubWrite::NoInverse)
    rescue Octokit::NotFound
      "0" * 40
    end

    def publish_branch(git, push_url, skip_hooks: false)
      # Operator-reviewed retries may only fast-forward the reviewed tip.
      # Never enter the normal remote-refresh/rebase path on lease rejection.
      source = workflow.artifact("reviewed_pr_source") if workflow.trigger_kind == Workflows::ManualAgenticRun.trigger_kind
      if source && (source.fetch("ref") != "refs/heads/#{workspace.branch_name}" ||
          source.fetch("target") != ::ManualAgenticRun.publication_target(Job.find(job.id)))
        mark_failure_code!(PublicationTargetChanged::FAILURE_CODE)
        raise PublicationTargetChanged, I18n.t("repairs.target_changed")
      end
      previous = source ? source.fetch("sha") : break_glass_remote_head
      return push_branch(git, push_url) unless previous || skip_hooks

      ref = "refs/heads/#{workspace.branch_name}"
      dir = workspace.path.to_s
      options = skip_hooks ? [ "-c", "core.hooksPath=/dev/null" ] : []
      return git.run(*options, "push", push_url, "HEAD:#{ref}", chdir: dir) unless previous

      # A lease pins the old tip but also permits non-fast-forwards. Verify
      # ancestry first and push the exact object we checked. A diverged repair
      # must be reconsidered before publishing a different history.
      tip = head_sha
      return if !source && previous == tip

      creating = previous == "0" * 40
      git.run("--no-replace-objects", "merge-base", "--is-ancestor", previous, tip, chdir: dir) unless creating
      output = git.run(*options, "push", "--porcelain", "--force-with-lease=#{ref}:#{previous}",
        push_url, "#{tip}:#{ref}", chdir: dir)
      return if source

      # Git reports success even when a concurrent writer already published
      # the same tip. Only a creation (*) or fast-forward (space) is ours.
      status = output.lines.find { |line| line.split("\t", 3)[1] == "#{tip}:#{ref}" }
      return if status&.start_with?("=\t")

      raise BreakGlass::GithubWrite::NoInverse unless status&.start_with?(creating ? "*\t" : " \t")

      journal_push!(ref, previous, tip)
    end

    def journal_push!(ref, previous_head, tip)
      BreakGlassEffect.record!(run:, subject: repository, tool: "git_push", before: { ref => previous_head },
        inverse: { restore_refs: { ref => { sha: previous_head, expected: tip } } }) do
        { ref => tip }
      end
    end

    def verify_manual_break_glass_outcomes!
      return unless ::ManualAgenticRun::REPAIR_KINDS.include?(workflow.trigger_kind)
      return unless workflow.artifact("manual_agentic_run_github_access") == true

      ::ManualAgenticRun::OutcomeVerifier.new(workflow).verify!
      log("push: verified declared break-glass GitHub outcomes through the provider client")
    end

    def apply_job_metadata_refresh
      result = JobMetadataRefreshApplier.new(workflow).call do |pr, fields, updated|
        journal_pr_edit!(pr, fields, updated)
      end
      log("push: #{result}") if result.present?
    end

    def refreshed_job_metadata_applied?
      workflow.reload.artifact("job_metadata_applied").is_a?(Hash) &&
        workflow.artifact("job_metadata_applied")["changed"] == true
    end

    def push_branch(git, push_url)
      git.run("push", push_url, "HEAD:refs/heads/#{workspace.branch_name}",
              chdir: workspace.path.to_s)
    rescue GitRunner::GitError => e
      raise unless push_rejected?(e)

      log("push: remote branch advanced; rebasing #{workspace.branch_name} onto the current remote tip and retrying")
      rebase_onto_remote_branch!(git, push_url)
      push_after_remote_refresh!(git, push_url)
    end

    # The push was rejected, so the remote moved. BranchTruth decides which
    # copy is true:
    # - the remote already holds this workflow's work: adopt it, push nothing;
    # - local holds every remote patch on a base at least as fresh (a repair
    #   that deliberately rebased the branch): replace the observed remote
    #   tip under a lease. Rebasing that correct history back onto the stale
    #   remote would replay every base commit;
    # - otherwise (the remote was rebased under us, or holds other work):
    #   replay the local commits onto it, which drops the patch-equivalent
    #   ones, and push the result as a fast-forward.
    def push_after_remote_refresh!(git, push_url)
      branch = workspace.branch_name
      remote_sha = workflow.artifact("push_rebase_remote_sha")
      truth = BranchTruth.classify(git: git, chdir: workspace.path, local: "HEAD", remote: remote_sha, base: push_base_ref(git, push_url))
      workflow.set_artifact!("push_branch_truth", truth.to_h)
      log("push: #{branch} remote=#{remote_sha.to_s.first(9)} is #{truth.relation} -> #{truth.outcome}")

      if truth.up_to_date? || truth.adopt_remote?
        git.run("reset", "--hard", remote_sha, chdir: workspace.path.to_s)
        workflow.set_artifact!(BranchTruth::ADOPTED_ARTIFACT, truth.to_h.merge("branch" => branch, "context" => "push", "adopted_at" => Time.current.iso8601))
        log("push: the remote branch already holds this workflow's work (#{truth.relation}); adopting it instead of pushing")
      elsif truth.publish?
        log("push: local branch preserves the remote patches on a base at least as fresh; replacing the observed remote tip with force-with-lease")
        git.run(
          "push", "--force-with-lease=refs/heads/#{branch}:#{truth.lease_sha}",
          push_url, "HEAD:refs/heads/#{branch}", chdir: workspace.path.to_s
        )
      else
        run_rebase_onto_remote_branch!(git, branch)
        git.run("push", push_url, "HEAD:refs/heads/#{branch}", chdir: workspace.path.to_s)
      end
    end

    # The branch's intended base, so BranchTruth can tell base commits from
    # the branch's own work and see which side was rebased later. Without it
    # the rule assumes the remote is the fresher copy.
    def push_base_ref(git, push_url)
      base = RebaseTarget.branch_for(job: job, workflow: workflow).presence
      return nil if base.blank? || base == workspace.branch_name

      ref = "refs/remotes/origin/#{base}"
      git.run("fetch", push_url, "+refs/heads/#{base}:#{ref}", chdir: workspace.path.to_s)
      ref
    rescue StandardError => e
      log("push: could not fetch the branch base for classification (#{e.class}); classifying without it", kind: "system")
      nil
    end

    def rebase_onto_remote_branch!(git, push_url)
      branch = workspace.branch_name
      git.run("fetch", push_url, "+refs/heads/#{branch}:refs/remotes/origin/#{branch}",
              chdir: workspace.path.to_s)
      workflow.set_artifact!("push_rebase_remote_ref", "refs/remotes/origin/#{branch}")
      workflow.set_artifact!("push_rebase_remote_sha", git.run("rev-parse", "refs/remotes/origin/#{branch}", chdir: workspace.path.to_s).strip)
      workflow.set_artifact!("push_rebase_branch", branch)
      workflow.set_artifact!("push_rebase_started_at", Time.current.iso8601)
    end

    def run_rebase_onto_remote_branch!(git, branch)
      GitMergeDrivers.register!(git: git, path: workspace.path)
      git.run("rebase", "refs/remotes/origin/#{branch}", chdir: workspace.path.to_s)
    rescue GitRunner::GitError => e
      abort_rebase(git)
      mark_failure_code!(RemoteBranchAdvancedRebaseConflict::FAILURE_CODE)
      raise RemoteBranchAdvancedRebaseConflict,
        "push: remote branch advanced and automatic rebase failed for #{branch}: #{e.message}"
    end

    def abort_rebase(git)
      git.run("rebase", "--abort", chdir: workspace.path.to_s)
    rescue GitRunner::GitError
      nil
    end

    def journal_pr_edit!(pr, fields, updated)
      return unless workflow.trigger_kind == Workflows::BreakGlassRepair.trigger_kind

      repo = job.effective_pr_repository
      before = fields.keys.index_with { |key| pr.public_send(key) }
      expected = updated.to_h.stringify_keys.slice(*fields.keys.map(&:to_s))
      path = "/repos/#{repo.slug}/pulls/#{job.pr_number}"
      BreakGlassEffect.record!(run:, subject: repo, tool: "github", before:,
        inverse: { method: "PATCH", path:, body: before, expected: }) do
        { method: "PATCH", path:, fields: expected }
      end
    end

    def update_managed_pr_footers
      return if job.pr_number.blank?

      pr_repo = job.effective_pr_repository
      client = GithubClient.for(repository: pr_repo, user: job.user)
      pr = client.pull_request(pr_repo.slug, job.pr_number, bypass_cache: true)
      body = PrCostFooter.apply(PrStackFooter.apply(pr.body.to_s, job), job)
      updated = client.update_pull_request_body(pr_repo.slug, job.pr_number, body)
      journal_pr_edit!(pr, { body: }, updated)
      log("push: updated PR ##{job.pr_number} managed footers")
    end
  end
end
