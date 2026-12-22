module Steps
  class AutoMerge < Base
    include PublicationStep
    include AutoMergeControl
    include MergeLockControl

    TRANSIENT_MERGE_ERRORS = [
      Octokit::Conflict,
      Octokit::ServiceUnavailable,
      Octokit::InternalServerError
    ].freeze

    # GitHub computes PR mergeability asynchronously: for a few
    # seconds after a push the API returns mergeable_state="unknown"
    # while it recomputes. The push step immediately precedes this
    # step, so a naive check almost always sees "unknown" right after
    # our own push. Deferring on that first "unknown" cancels the
    # whole workflow and throws away a completed, green grader run —
    # the next landing attempt then re-grades from scratch. Instead,
    # poll a few times for the state to settle before giving up; it
    # usually resolves to "clean" within a few seconds and merges.
    MERGEABILITY_SETTLE_ATTEMPTS = 5
    MERGEABILITY_SETTLE_DELAY = 3.seconds

    class << self
      # Test seam: specs set this to 0 so the settle loop never sleeps.
      attr_writer :mergeability_settle_delay

      def mergeability_settle_delay
        @mergeability_settle_delay || MERGEABILITY_SETTLE_DELAY
      end
    end

    def call
      client = GithubClient.for(repository: repository, user: job.user)

      if waiting_for_parent_merge?
        queue_until_parent_merges!
        return
      end

      gate = settle_transient_mergeability(client)

      # Only the final sequence -- base check, merge, record -- is serialized;
      # waiting for a verdict on mergeability happens outside the lock.
      with_merge_lock(
        context: "auto_merge",
        on_timeout: -> { defer_landing_for_retry!(context: "auto_merge", reason: "merge lock busy") }
      ) { land(client, gate) }
    end

    private

    def land(client, gate)
      return if gate.merge_ready? && defer_if_base_moved_since_validation!(client, gate.pr, context: "auto_merge")

      persist_github_mergeability(gate.pr)

      # Every early-exit path here must transition the Job out of
      # :landing before cancelling the workflow — otherwise
      # LandingQueueProcessor keeps treating that repository as
      # occupied. defer_landing preserves the approval and sends the
      # Job back to :approved so it re-enters the landing queue after
      # the blocker clears; the :closed case closes the Job to match
      # the PR.
      case gate.outcome
      when :closed
        log("auto_merge: PR ##{job.pr_number} is already closed; cancelling workflow", kind: "system")
        close_job_for_closed_pull_request!(gate.pr, client)
        cancel_workflow!
        return
      when :transient
        log("auto_merge: deferred - mergeable_state=#{deferred_mergeable_state(gate)}", kind: "system")
        defer_landing_if_possible!
        cancel_workflow!
        return
      when :needs_rebase
        handle_needs_rebase!(gate, client: client)
        return
      end

      raise StepFailed, "auto_merge: #{gate.reason}" unless gate.merge_ready?

      mirror_durable_approval_to_github!(client, gate.pr)

      enforce_validation_parity!(gate)

      previous_base_sha = capture_previous_base_sha(client, gate)

      merge = merge_pull_request(client, gate)
      return unless merge

      raise StepFailed, "auto_merge: GitHub did not report the PR as merged" unless merge.respond_to?(:merged) ? merge.merged : merge[:merged]

      sha = merge.respond_to?(:sha) ? merge.sha : merge[:sha]
      job.update_column(:landed_sha, sha) if sha.present?
      record_landed_commits(previous_base_sha, sha) if sha.present?

      comment = "Merged automatically by Syrus after approval and green checks. #{job.slug}: #{job_url}"
      add_merge_comment(client, comment)
      workflow.request_job_closure!(job, "pr_merged") if job.may_close?
      if job.branch_name.present?
        StackChildPullRequestRetargeter.call(
          client: client, parent: job, base: job.effective_base_branch, log: ->(message) { log("auto_merge: #{message}") }
        )
        job.update_column(:branch_deleted_at, Time.current) if client.delete_branch(repository.slug, job.branch_name)
      end
      log("auto_merge: merged PR ##{job.pr_number}")
    end

    # The head about to be merged must be backed by a SHA-bound validation
    # manifest with conclusive required results (LandingValidationManifest).
    # That is the head merge_pull_request sends, which a final clean rebase
    # advances; reading it from the PR fetched before the rebase checked the
    # stale head, so every landing whose base moved after validation was
    # refused ("evidence is for <new>, not <old>") and deferred for a retry.
    def enforce_validation_parity!(gate)
      sha = merge_head_sha(gate)
      verdict = LandingValidationManifest.gate(job: job, sha: sha, workflow: workflow)
      return if verdict.ok?

      raise StepFailed.new(
        "auto_merge: refusing to merge #{sha.to_s.first(9)}: #{verdict.reason}",
        problem_code: :landing_validation_unproven,
        evidence: { blockers: verdict.blockers.map(&:to_h) }
      )
    end

    # Evaluate the merge gate, but if GitHub reports a transient
    # mergeable_state (it's still recomputing after our push), poll a
    # bounded number of times for it to resolve before returning.
    # Returns the first non-transient gate, or the last transient gate
    # if the budget is exhausted (the caller's :transient branch then
    # defers as before).
    def settle_transient_mergeability(client)
      gate = evaluate_gate(client)
      return gate unless gate.transient?

      MERGEABILITY_SETTLE_ATTEMPTS.times do |attempt|
        log(
          "auto_merge: mergeable_state=#{deferred_mergeable_state(gate)} (GitHub still computing after push); waiting for it to settle (attempt #{attempt + 1}/#{MERGEABILITY_SETTLE_ATTEMPTS})",
          kind: "system"
        )
        settle_sleep
        gate = evaluate_gate(client)
        break unless gate.transient?
      end

      gate
    end

    def evaluate_gate(client)
      AutoMergeGate.new(job: job, client: client, bypass_cache: true).evaluate
    end

    # Snapshot the base branch's tip SHA immediately before the merge
    # call so we can later ask GitHub which commits `compare_commits`
    # says landed between that snapshot and the new tip.
    def capture_previous_base_sha(client, gate)
      base_branch = gate.pr&.base&.ref.presence || repository.default_branch
      client.branch_head_sha(repository.slug, base_branch)
    rescue StandardError => e
      log("auto_merge: could not capture pre-merge base SHA: #{e.class}: #{e.message}", kind: "system")
      nil
    end

    # RepositoryContent#history returns commits newest-first (see the git_mirror
    # and github_host content_provider specs asserting that order). Landing
    # order is chronological (oldest/base-adjacent commit first), so reverse
    # it again before assigning `position`. This is additive bookkeeping
    # alongside `landed_sha`; any failure here must not fail the landing.
    def record_landed_commits(previous_base_sha, sha)
      return if previous_base_sha.blank?

      commits = landed_commits_between(previous_base_sha, sha)
      return if commits.blank?

      commits.reverse_each.with_index do |commit, position|
        LandedCommit.create!(landable: job, sha: commit.sha, kind: "implementation", position: position)
      end
    rescue StandardError => e
      log("auto_merge: could not record landed commits: #{e.class}: #{e.message}", kind: "system")
    end

    def landed_commits_between(previous_base_sha, sha)
      content = RepositoryContent.for(repository, user: job.user)
      content.history(base: content.revision(previous_base_sha), head: content.revision(sha)).commits
    end

    def close_job_for_closed_pull_request!(pr, client)
      return unless job.may_close?

      workflow.request_job_closure!(job, ClosedPullRequestResolution.reason(job: job, pr: pr, client: client))
    end

    def mirror_durable_approval_to_github!(client, pr)
      return unless AutoMergeGate.syrus_side_approval?(job)
      return unless repository.approval_propagates_to_github
      return if current_head_github_approved?(client, pr)

      result = Job::ApprovalPropagator.approve(job, user: approval_user)
      if result.success?
        log("auto_merge: mirrored Syrus approval to GitHub before merge", kind: "system")
      elsif result.failure?
        log("auto_merge: could not mirror Syrus approval to GitHub: #{result.message}", kind: "system")
      else
        log("auto_merge: skipped GitHub approval mirror before merge", kind: "system")
      end
    end

    def current_head_github_approved?(client, pr)
      head_sha = pr&.head&.sha.to_s
      client.pr_reviews(repository.slug, job.pr_number).any? do |review|
        review.state == "APPROVED" && review_head_sha(review, head_sha)
      end
    end

    def review_head_sha(review, head_sha)
      return true if head_sha.blank?

      review_sha = review.respond_to?(:commit_id) ? review.commit_id : review[:commit_id]
      review_sha.present? && review_sha == head_sha
    end

    def approval_user
      job.approved_by_user || job.user
    end

    def settle_sleep
      delay = self.class.mergeability_settle_delay.to_f
      sleep(delay) if delay.positive?
    end

    def merge_pull_request(client, gate)
      # The merge cannot be undone: stop if the landing was stopped or the Job
      # closed since the gate passed (formal/SyrusModel/MergeFence.lean).
      ensure_run_still_active!("merge")
      PullRequestMerger.new(repository, client: client).merge(
        pr_number: job.pr_number,
        commit_title: "Merge #{repository.slug}##{job.pr_number} via Syrus",
        expected_sha: merge_head_sha(gate)
      )
    rescue Octokit::MethodNotAllowed, Octokit::UnprocessableEntity => e
      handle_refused_merge!(client, gate, e)
    rescue *TRANSIENT_MERGE_ERRORS => e
      defer_after_transient_merge_error!(e)
      nil
    rescue Octokit::Error => e
      raise StepFailed, "auto_merge: GitHub merge failed: #{e.message}"
    end

    # A 405/422 body is free text, so the outcome comes from the PR's state
    # after the refusal: a moved base or head, or mergeability still being
    # computed, defers; rebaseable=false switches to the rebase workflow; any
    # other refusal is final.
    def handle_refused_merge!(client, gate, error)
      expected_sha = merge_head_sha(gate)
      return nil if defer_if_base_moved_since_validation!(client, gate.pr, context: "auto_merge")

      verdict, pr = merge_refusal_verdict(client, job.pr_number, expected_sha)
      if verdict == :needs_rebase
        handle_rebase_merge_rejection!(gate, error, client: client, pr: pr)
      elsif retryable_merge_refusal?(verdict)
        defer_after_transient_merge_error!(error)
      else
        raise StepFailed, "auto_merge: GitHub merge failed: #{error.message}"
      end
      nil
    end

    def defer_after_transient_merge_error!(error)
      defer_landing_for_retry!(context: "auto_merge", reason: transient_error_message(error))
    end

    def handle_rebase_merge_rejection!(gate, error, client:, pr: nil)
      reason = "GitHub rejected rebase merge: #{transient_error_message(error)}"
      rebase_gate = AutoMergeGate::Result.new(
        outcome: :needs_rebase,
        approved: gate.approved?,
        reason: reason,
        pr: pr || gate.pr
      )
      handle_needs_rebase!(rebase_gate, defer_reason: reason, client: client)
    end

    def transient_error_message(error)
      error.message.to_s[0, 121]
    end

    def merge_head_sha(gate)
      rebase_sha = clean_base_move_rebase_head_sha
      return rebase_sha if rebase_sha.present?

      sha = gate.pr&.head&.sha.to_s.presence
      return sha if sha.present?

      raise StepFailed, "auto_merge: missing validated PR head SHA"
    end

    def clean_base_move_rebase_head_sha
      rebase = workflow.artifact("landing_base_moved_rebase")
      return unless rebase.is_a?(Hash)
      return unless rebase["succeeded"] == true

      rebase["post_sha"].to_s.presence
    end

    def add_merge_comment(client, comment)
      client.add_issue_comment(repository.slug, job.pr_number, comment)
    rescue Octokit::TooManyRequests, Octokit::Error => e
      log("auto_merge: cleanup could not comment on PR ##{job.pr_number}: #{e.class}: #{e.message}", kind: "system")
    end

    def waiting_for_parent_merge?
      parent = job.parent_job
      return false unless parent

      !(parent.closed? && parent.closure_reason == "pr_merged")
    end

    def queue_until_parent_merges!
      parent = job.parent_job
      workflow.set_artifact!("pending_auto_merge", "waiting_for_parent")
      log("auto_merge: waiting for parent #{parent.slug} to merge; queued auto-merge will re-evaluate after stack rebase", kind: "system")
      cancel_workflow!
    end

    def job_url
      Rails.application.routes.url_helpers.job_url(
        job,
        host: ENV.fetch("SYRUS_APP_HOST", "localhost")
      )
    rescue StandardError
      job.slug
    end
  end
end
