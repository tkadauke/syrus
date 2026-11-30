module Steps
  # Final step of HotfixSync workflow. Non-agentic. Publishes the assembled
  # (and, if needed, repaired) integration branch per
  # `DeliveryPolicy#hotfix_sync_mode`:
  #
  #   - "auto"      — push straight onto the target branch ref. No PR. The
  #     hotfix-sync equivalent of promotion's "direct" mode — named
  #     differently in `.syrus.yml` because sync-back is expected to be
  #     unattended by default (Story 5A).
  #   - "auto_pr"   — open/update a PR from the integration branch to the
  #     target branch; auto-merge immediately (hotfix sync has no
  #     maintainer-approval gate equivalent to
  #     `requires_operator_approval_for_promotion?` — the release branch
  #     already went through its own stricter landing checks).
  #   - "manual_pr" — open/update the PR but never auto-merge; a human
  #     merges it.
  #
  # Persists the resolved source/target refs as a `JobPrLink` (role:
  # "hotfix_sync") either way — `pr_number: nil`/`pr_state: "merged"` for a
  # direct push, a real PR number and "open"/"merged" for the PR-based
  # modes. Only a direct push or an immediate auto-merge closes the anchor
  # Job (closure_reason: "hotfix_sync_landed"); a PR left open for manual
  # merge leaves the Job open so the operator sees it's still awaiting
  # action.
  class HotfixSyncPublish < Base
    include PublicationStep
    include MergeLockControl
    def call
      workspace.setup
      policy = DeliveryPolicy.for(repository: repository)
      PublishMode.for(policy.hotfix_sync_mode).new(self, policy: policy).publish
    end

    private

    class PublishMode
      MODES = {
        "auto" => "Steps::HotfixSyncPublish::PublishMode::Auto",
        "auto_pr" => "Steps::HotfixSyncPublish::PublishMode::AutoPr",
        "manual_pr" => "Steps::HotfixSyncPublish::PublishMode::ManualPr"
      }.freeze

      def self.for(mode)
        MODES.fetch(mode.to_s).constantize
      end

      def initialize(publisher, policy:)
        @publisher = publisher
        @policy = policy
      end

      private

      attr_reader :publisher, :policy

      def mode
        policy.hotfix_sync_mode
      end
    end

    class PublishMode::Auto < PublishMode
      def publish
        publisher.send(:publish_direct!)
      end
    end

    class PublishMode::AutoPr < PublishMode
      def publish
        publisher.send(:publish_via_pull_request!, mode: mode, auto_merge: true)
      end
    end

    class PublishMode::ManualPr < PublishMode
      def publish
        publisher.send(:publish_via_pull_request!, mode: mode, auto_merge: false)
      end
    end

    def source_branch
      workflow.artifact("hotfix_sync_source_branch")
    end

    def target_branch
      workflow.artifact("hotfix_sync_target_branch")
    end

    # Both writes to the target branch hold that branch's merge lock (NY41),
    # so a landing lane never merges onto a base this publish just moved.
    def publish_direct!
      with_target_merge_lock("publish") { publish_direct_unlocked! }
    end

    def merge_pull_request!(pr_number:, expected_sha:)
      with_target_merge_lock("merge") { merge_pull_request_unlocked!(pr_number:, expected_sha:) }
    end

    def merge_lock_key = WorkDefinitions.merge_lock_key_for_branch(repository, target_branch)

    def with_target_merge_lock(context, &)
      with_merge_lock(context: "hotfix_sync_publish: #{context}", on_timeout: lambda {
        raise StepFailed, "hotfix_sync_publish: #{target_branch} is held by another landing's merge lock; retry after it finishes."
      }, &)
    end

    def publish_direct_unlocked!
      git = streaming_git(env: { "GIT_TERMINAL_PROMPT" => "0" })
      GithubAuthenticatedGit.run(repository: repository, user: job.user, git: git, operation_type: "git_hotfix_sync_direct_push", log: method(:log)) do |push_url|
        git.run("push", push_url, "HEAD:refs/heads/#{target_branch}", chdir: workspace.path.to_s)
      end

      record_hotfix_sync_link!(pr_number: nil, pr_state: "merged")
      log("hotfix_sync_publish: pushed #{source_branch} -> #{target_branch} directly (#{workflow.slug})")
      close_job!("hotfix_sync_landed")
    rescue GitRunner::GitError => e
      raise unless push_rejected?(e)

      raise StepFailed,
            "hotfix_sync_publish: #{target_branch} moved since this hotfix sync started; refusing to overwrite newer remote work. #{e.message}"
    end

    def publish_via_pull_request!(mode:, auto_merge:)
      existing = existing_hotfix_sync_pr
      if existing.state == :merged
        record_hotfix_sync_link!(pr_number: existing.number, pr_state: "merged")
        close_job!("hotfix_sync_landed")
        return
      end

      expected_sha = push_integration_branch!
      pr_number = open_or_update_pr!(existing)
      record_hotfix_sync_link!(pr_number: pr_number, pr_state: "open")

      if auto_merge
        merge_pull_request!(pr_number: pr_number, expected_sha: expected_sha)
      else
        log("hotfix_sync_publish: opened PR ##{pr_number} for #{source_branch} -> #{target_branch}; awaiting manual merge (mode=#{mode})")
      end
    end

    def push_integration_branch!
      git = streaming_git(env: { "GIT_TERMINAL_PROMPT" => "0" })
      GithubAuthenticatedGit.run(repository: repository, user: job.user, git: git, operation_type: "git_hotfix_sync_push", log: method(:log)) do |push_url|
        git.run("push", push_url, "HEAD:refs/heads/#{workspace.branch_name}", chdir: workspace.path.to_s)
      end
      git.run("rev-parse", "HEAD", chdir: workspace.path.to_s).strip
    rescue GitRunner::GitError => e
      raise unless push_rejected?(e)

      raise StepFailed,
            "hotfix_sync_publish: integration branch #{workspace.branch_name} moved since this hotfix sync started; refusing to overwrite newer remote work. #{e.message}"
    end

    def open_or_update_pr!(existing)
      return existing.number if existing.state == :open

      client = GithubClient.for(repository: repository, user: job.user)
      pr_number = PullRequestOpener.new(repository, client: client).open(
        branch: workspace.branch_name,
        title: "Sync #{source_branch} into #{target_branch}",
        body: pr_body,
        base: target_branch
      )
      log("hotfix_sync_publish: opened PR ##{pr_number} (#{source_branch} -> #{target_branch})")
      pr_number
    end

    def pr_body
      "Automated hotfix sync of `#{source_branch}` into `#{target_branch}` via Syrus (#{workflow.slug}).\n\n" \
        "Review carefully — this branch was assembled and, if needed, repaired by an LLM."
    end

    def existing_hotfix_sync_pr
      LinkedPullRequest.new(
        link: job.pr_links.find_by(role: JobPrLink::ROLE_HOTFIX_SYNC),
        repository: repository,
        user: job.user
      ).resolve
    end

    def merge_pull_request_unlocked!(pr_number:, expected_sha:)
      client = GithubClient.for(repository: repository, user: job.user)
      # The merge cannot be undone: stop if the landing was stopped or the Job
      # closed since the gate passed (formal/SyrusModel/MergeFence.lean).
      ensure_run_still_active!("merge")
      merge = client.merge_pull_request(
        repository.slug,
        pr_number,
        commit_title: "Sync #{source_branch} into #{target_branch} via Syrus",
        merge_method: "merge",
        sha: expected_sha
      )
      merged = merge.respond_to?(:merged) ? merge.merged : merge[:merged]
      raise StepFailed, "hotfix_sync_publish: GitHub did not report PR ##{pr_number} as merged" unless merged

      record_hotfix_sync_link!(pr_number: pr_number, pr_state: "merged")
      log("hotfix_sync_publish: auto-merged PR ##{pr_number}")
      close_job!("hotfix_sync_landed")
    rescue Octokit::Error => e
      raise StepFailed, "hotfix_sync_publish: GitHub merge failed: #{e.message}"
    end

    def record_hotfix_sync_link!(pr_number:, pr_state:)
      JobPrLink.record!(
        job: job,
        role: JobPrLink::ROLE_HOTFIX_SYNC,
        source_repository_id: repository.id,
        source_ref: source_branch,
        target_repository_id: repository.id,
        target_ref: target_branch,
        pr_number: pr_number,
        metadata: { "pr_state" => pr_state }
      )
    end

    def close_job!(reason)
      workflow.request_job_closure!(job, reason) if job.may_close?
    end
  end
end
