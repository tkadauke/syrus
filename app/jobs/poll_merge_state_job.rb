class PollMergeStateJob < ApplicationJob
  include SkipIfPending
  include GithubPollingRateLimitGuard
  include GithubPrPollHelpers

  queue_as :polling
  REBASE_MERGEABLE_STATES = %w[behind dirty].freeze
  TRANSIENT_GITHUB_ERROR_CLASSES = [
    Octokit::ServerError,
    Faraday::TimeoutError,
    Faraday::ConnectionFailed
  ].freeze

  limits_concurrency to: 1, key: ->(job_id) { "merge_state_poll:#{job_id}" }

  LOCK_RETRY_ERRORS = [
    ActiveRecord::Deadlocked,
    ActiveRecord::LockWaitTimeout
  ].freeze
  # Match RunJob's lifecycle persistence window. A poll attempt only repeats
  # idempotent reads and state-guarded persistence; it never repeats a Run or
  # an agent/provider invocation.
  LOCK_RETRY_ATTEMPTS = 8

  # Bounded retry on MySQL lock contention. When it persists, skip this
  # poll: PollAllMergeStatesJob re-selects the Job on its next tick, so a
  # contended poll is deferred rather than raised as a job failure.
  def perform(job_id)
    attempts = 0
    begin
      poll_merge_state(job_id)
    rescue *LOCK_RETRY_ERRORS => e
      attempts += 1
      if attempts <= LOCK_RETRY_ATTEMPTS
        Rails.logger.warn("[PollMergeStateJob] job #{job_id} lock conflict (#{e.class}); retrying #{attempts}/#{LOCK_RETRY_ATTEMPTS}")
        sleep(0.05 * attempts) unless Rails.env.test?
        retry
      end

      # The exception is swallowed, so BackendExceptionLogging never sees it;
      # keep the call site and the transactions holding locks in the log.
      lock_holders = MysqlLockDiagnostics.snapshot
      redacted_backtrace = redact_backtrace(e.backtrace)
      Rails.logger.warn({
        event: "poll_merge_state_persistence_contention",
        transaction_boundary: "PollMergeStateJob#poll_merge_state",
        queue: queue_name.to_s,
        job_id: job_id,
        attempt: attempts,
        max_attempts: LOCK_RETRY_ATTEMPTS + 1,
        exhausted: true,
        error_class: e.class.name,
        error_message: CommandRedactor.redact(e.message),
        error_backtrace: redacted_backtrace.first(8),
        lock_holders: redact_lock_holders(lock_holders)
      }.to_json)
      record_contention_event(redacted_exception(e, backtrace: redacted_backtrace), job_id:, lock_holders:)
      nil
    end
  end

  private

  # The skip returns normally, so the perform.active_job notification carries
  # no exception; record the exhausted contention in the backend exception
  # event view (backtrace + lock holders) directly.
  def record_contention_event(error, job_id:, lock_holders:)
    BackendExceptionEvent.record_job!({
      exception_object: error,
      job: self,
      domain_job_id: job_id,
      metadata: {
        "transaction_boundary" => "PollMergeStateJob#poll_merge_state",
        "lock_holders" => redact_lock_holders(lock_holders)
      }
    }, 0)
  rescue StandardError => e
    Rails.logger.error("[PollMergeStateJob] contention event dropped: #{e.class}: #{CommandRedactor.redact(e.message)}")
  end

  def redacted_exception(error, backtrace: redact_backtrace(error.backtrace))
    error.exception(CommandRedactor.redact(error.message)).tap { |copy| copy.set_backtrace(backtrace) }
  end

  def redact_backtrace(backtrace)
    Array(backtrace).map { |line| CommandRedactor.redact(line) }
  end

  def redact_lock_holders(lock_holders)
    Array(lock_holders).map do |holder|
      holder.to_h.transform_values { |value| CommandRedactor.redact(value.to_s) }
    end
  end

  def poll_merge_state(job_id)
    return if AppSetting.polling_paused?

    @job = Job.find_by(id: job_id)
    return unless @job

    # Cover both Syrus-authored PRs and external PRs owned by the
    # current user (the preempted-Job ingest path) — same scope as
    # the per-Job rebase worker uses.
    pr_number = @job.pr_number || @job.external_pr_number
    return unless pr_number
    return if @job.repository.archived?
    return if WorkUnits::Ownership.active_for_job?(@job)
    return if RebaseWorkflowSelector.active_for_stack?(@job)

    pr_repo = @job.effective_pr_repository
    return if github_polling_rate_limited?(pr_repo, user: @job.user, retry_args: [ job_id ])

    with_github_polling_rate_limit_backoff(pr_repo, user: @job.user, retry_args: [ job_id ]) do
      @client = GithubClient.for(repository: pr_repo, user: @job.user)
      @pr = @client.pull_request(pr_repo.slug, pr_number, bypass_cache: false)
      @pr = @client.pull_request(pr_repo.slug, pr_number, bypass_cache: true) if mergeability_undetermined?(@pr)
      @client.clear_api_blocked!

      # A superseded Job tracks an external PR only to keep it rebased while
      # that PR is open. Once the external PR reaches a terminal state,
      # finalize the Job so PollAllMergeStatesJob stops re-selecting it —
      # otherwise it re-fetches the PR and bumps the Job (via
      # persist_mergeability) every poll forever, surfacing long-closed
      # work as "recent activity". (PollExternalPrJob does this for *open*
      # Jobs; closed superseded Jobs only flow through here.)
      return if finalize_terminal_external_pr(@pr)

      # Cheap refreshes first: mergeability comes straight off the PR
      # payload we already fetched. Once we know a merged/closed PR, a
      # fork head we don't control, or an already-closed Job makes this
      # poll non-actionable, bail before paying for a local git fetch --
      # `compute_commits_behind` below is the one part of this Step that
      # shells out (`RepositoryBareClone#sync!`), so it should only run
      # once we know the answer can still change what Syrus does next.
      previous_head_sha = @job.mergeability_head_sha
      previous_base_sha = @job.mergeability_base_sha
      persist_mergeability(@pr)

      if @pr.merged
        Rails.logger.info("[PollMergeStateJob] closing #{@job.slug}: pr_merged")
        PullRequestMergeCloser.call(job: @job, landed_sha: @pr.merge_commit_sha)
        return
      end
      return if @pr.state == "closed"
      return unless we_control_head?(@pr)
      return if job_closed?

      # The two endpoints of the ancestry comparison haven't moved since
      # the last time we fetched -- the distance between two fixed commits
      # can't have changed, so skip the redundant git fetch.
      compute_commits_behind(@pr) if commits_behind_stale?(previous_head_sha, previous_base_sha, live_base_sha(@pr))

      gate = AutoMergeGate.new(job: @job, client: @client, bypass_cache: true, pr: @pr).evaluate
      if gate.merge_ready?
        approve_for_landing
      elsif rebaseable_mergeable_state?
        dispatch_rebase
      elsif proactive_rebase_threshold_exceeded?
        dispatch_rebase
      end
    end
  rescue *TRANSIENT_GITHUB_ERROR_CLASSES => e
    Rails.logger.warn("[PollMergeStateJob] #{@job&.slug || job_id}: transient GitHub polling failure — #{e.class}: #{e.message}")
  end

  # GitHub computes mergeability lazily and answers "unknown" until it has.
  # Its ETag does not change when that computation finishes -- nor when the
  # base branch moves and the answer becomes "dirty" -- so a cached
  # "unknown" revalidates as 304 Not Modified indefinitely, and the landing
  # queue waited for a mergeability answer it was never shown instead of
  # rebasing a conflicted PR. An undetermined answer is always re-read live.
  def mergeability_undetermined?(pr)
    return false unless pr.respond_to?(:mergeable_state)
    return false if pr.respond_to?(:state) && pr.state == "closed"

    pr.mergeable_state.blank? || pr.mergeable_state == "unknown"
  end

  def persist_mergeability(pr)
    MergeabilityRecorder.record_github!(job: @job, pr: pr)
  end

  # False once we already know the distance for this exact head/base
  # pair -- true on the first check for a Job, or the moment either
  # endpoint moves (a new push, or the base branch advancing).
  def commits_behind_stale?(previous_head_sha, previous_base_sha, live_base_sha = nil)
    return true if @job.commits_behind_base.nil?
    return true if previous_head_sha != @job.mergeability_head_sha
    return true if previous_base_sha != @job.mergeability_base_sha
    return true if live_base_sha.present? && live_base_sha != @job.commits_behind_base_sha

    false
  end

  # GitHub's pull-request base.sha is the base branch as of the PR's last
  # sync, not the branch now: it does not move when the base branch
  # advances. Counted against it, a PR nobody had pushed to read "0 behind"
  # while 169 commits behind main, so neither a proactive rebase nor an
  # operator ever saw it was stale. Count against the live branch tip.
  def live_base_sha(pr)
    return @live_base_sha if defined?(@live_base_sha)

    ref = pr&.base&.ref.to_s.presence
    @live_base_sha = ref && RepositoryContent.for(@job.repository, user: @job.user).resolve(ref).id.to_s.presence
  rescue RepositoryContent::Error => e
    Rails.logger.info("[PollMergeStateJob] #{@job.slug} live base #{ref} unavailable, using the PR's base.sha: #{e.class}: #{e.message}")
    @live_base_sha = nil
  end

  def compute_commits_behind(pr)
    head_sha = pr&.head&.sha.to_s.presence
    base_sha = live_base_sha(pr) || pr&.base&.sha.to_s.presence
    return unless head_sha && base_sha

    pr_repo = @job.effective_pr_repository
    distance = CommitsBehindCalculator.call(repository: pr_repo, user: @job.user, head_sha: head_sha, base_sha: base_sha)
    if @job.commits_behind_base == distance && @job.commits_behind_base_sha == base_sha
      return
    end

    @job.update_columns(commits_behind_base: distance, commits_behind_base_sha: base_sha)
  rescue StandardError => e
    Rails.logger.warn("[PollMergeStateJob] #{@job.slug} commits_behind_base skipped: #{e.class}: #{e.message}")
  end

  # Finalize a superseded external-PR Job whose tracked PR has merged or
  # closed, retiring it from the polling scope. Returns true when it acted.
  def finalize_terminal_external_pr(pr)
    return false unless @job.closed? && externally_superseded?(@job)
    return false if @job.external_pr_number.blank?

    reason = pr.merged ? "external_pr_merged" : ("external_pr_closed" if pr.state == "closed")
    return false unless reason

    Job.transaction do
      @job.lock!
      return false unless @job.closed? && externally_superseded?(@job)

      @job.update!(closure_reason: reason)
      StateTransition.create!(
        subject: @job, from_state: "closed", to_state: "closed", source: "system",
        event_name: "external_pr_terminal", metadata: {
          "actor_type" => "system", "via" => "GitHub event", "closure_reason" => reason,
          "closure_references" => [ { "type" => "pr", "id" => @job.external_pr_number } ]
        }
      )
    end

    Rails.logger.info("[PollMergeStateJob] finalized superseded #{@job.slug}: external PR ##{@job.external_pr_number} -> #{@job.closure_reason}")
    true
  end

  def externally_superseded?(job)
    job.closure_reason == "preempted" ||
      Job::ClosureReason.external_pr_tracker_values.include?(job.closure_reason)
  end

  # The only closed Jobs `PollAllMergeStatesJob` fans out to are
  # superseded external-PR trackers (see its `pollable_jobs` scope) whose
  # tracked PR is still open — `finalize_terminal_external_pr` above
  # already resolved the terminal case. A closed Job must never be
  # approved for landing or reach `RebaseWorkflowSelector.instantiate`:
  # `Workflow#job_must_be_open_on_create` rejects a Workflow for a closed
  # Job outright (`ActiveRecord::RecordInvalid`), so this exits before we
  # ever attempt it.
  def job_closed?
    return false unless @job.closed?

    Rails.logger.info("[PollMergeStateJob] #{@job.slug} is closed (#{@job.closure_reason}); skipping approval/rebase dispatch")
    true
  end

  def mergeable_state
    @pr.respond_to?(:mergeable_state) ? @pr.mergeable_state : nil
  end

  def rebaseable_mergeable_state?
    REBASE_MERGEABLE_STATES.include?(mergeable_state)
  end

  def proactive_rebase_threshold_exceeded?
    distance = @job.commits_behind_base
    distance.present? && distance > AppSetting.proactive_rebase_commit_threshold
  end

  def approve_for_landing
    if @job.approved?
      LandingQueueProcessor.try_land!(@job)
      return
    end

    return unless @job.may_approve?

    sync_github_review_approvals
    @job.approve_for_landing!
    audit("landing_queue: approved PR ##{@job.pr_number}; queued for landing")
    Rails.logger.info("[PollMergeStateJob] #{@job.slug} PR ##{@job.pr_number} approved and clean; queued for landing")
  end

  def sync_github_review_approvals
    return unless @job.pr_number.present?

    pr_repo = @job.effective_pr_repository
    reviews = @client.pr_reviews(pr_repo.slug, @job.pr_number)

    Array(reviews).each do |review|
      next unless review.state == "APPROVED"

      github_login = review.user&.login
      next if github_login.blank?

      approver = User.find_by(github_handle: github_login)
      next unless approver
      next if @job.job_approvals.where(user: approver).exists?

      submitted_at = review_submitted_at(review)
      @job.job_approvals.create!(user: approver, approved_at: submitted_at || Time.current)
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
      # Concurrent poller created the record between exists? and create!
    end
  end

  def dispatch_rebase
    if rebase_deferred_until_front_of_queue?
      audit("auto_merge: PR ##{@job.pr_number} is #{mergeable_state} but not near the front of the landing queue; deferring rebase until it advances")
      Rails.logger.info("[PollMergeStateJob] #{@job.slug} PR ##{@job.pr_number} #{mergeable_state} but far back in landing queue; skipping proactive rebase")
      return
    end

    if RebaseLoopGuard.noop_rebase_for?(job: @job, pr: @pr, client: @client)
      audit("auto_merge: #{mergeable_state} for same head/base after a no-op rebase; waiting for GitHub mergeability to refresh")
      Rails.logger.info("[PollMergeStateJob] #{@job.slug} PR ##{@job.pr_number} still #{mergeable_state} after no-op rebase; waiting")
      return
    end

    return if attempt_cap_reached?
    return if rebase_failure_cooling_down?
    return if repo_rebase_concurrency_reached?
    return if external_pr_ingest_not_ready?
    return if start_blocked?
    return if merge_train_active_for_stack?
    return if automatic_stack_rebase_deferred_until_epic_materialized?
    return if stack_rebase_blocked_by_unchanged_deps?

    workflow = RebaseWorkflowSelector.instantiate(job: @job, pr: @pr)
    audit("auto_merge: dispatching rebase #{workflow.slug} before merge")
    Rails.logger.info("[PollMergeStateJob] #{@job.slug} PR ##{@job.pr_number} needs rebase before merge-state evaluation")
    WorkUnits::Launcher.start!(workflow)
  end

  # An approved Job that's behind/dirty but far back in the landing
  # queue doesn't need a proactive rebase — the base will move again
  # (re-dirtying it) before it reaches the front, and the auto_merge
  # preflight rebases the front Job inline when it lands. Only Jobs not
  # yet approved (still working toward mergeable so they can BE
  # approved) and the front-of-queue prefetch set get rebased here.
  def rebase_deferred_until_front_of_queue?
    @job.approved? && !LandingQueueProcessor.rebase_prefetch_candidate?(@job)
  end

  def audit(message)
    run = @job.current_run
    return unless run

    JobLog.append!(run: run, chunk: message, kind: "system")
  end

  def attempt_cap_reached?
    return false unless RebaseAttemptGuard.cap_reached?(@job, pr: @pr)

    audit(
      "auto_merge: PR ##{@job.pr_number} hit #{PollRebaseJob::REBASE_ATTEMPT_CAP} " \
      "consecutive failed agent rebases for the same head/base; waiting for PR changes or cooldown expiry"
    )
    Rails.logger.info(
      "[PollMergeStateJob] #{@job.slug} PR ##{@job.pr_number} " \
      "rebase repeat-failure cooldown active; skipping dispatch"
    )
    true
  end

  def rebase_failure_cooling_down?
    return false unless RebaseAttemptGuard.cooling_down?(@job, pr: @pr)

    audit("auto_merge: PR ##{@job.pr_number} has a recent failed rebase for the same head/base; waiting for PR changes or cooldown expiry")
    Rails.logger.info("[PollMergeStateJob] #{@job.slug} PR ##{@job.pr_number} rebase failure cooldown active; skipping dispatch")
    true
  end

  # The landing queue names this wait (`waiting_rebase_slot`,
  # LandingQueueProcessor#rebase_slot_wait_reason); the Job's log says it too.
  def repo_rebase_concurrency_reached?
    active = RebaseWorkflowSelector.active_in_repository(@job.repository).count
    return false if active < PollRebaseJob::CONCURRENT_REBASES_PER_REPO

    audit("auto_merge: PR ##{@job.pr_number} needs rebase but every rebase slot in #{@job.repository.slug} is held (#{active}/#{PollRebaseJob::CONCURRENT_REBASES_PER_REPO}); waiting for one to free up")
    Rails.logger.info("[PollMergeStateJob] #{@job.slug} PR ##{@job.pr_number} needs rebase but repo is at the concurrent-rebase cap (#{active}/#{PollRebaseJob::CONCURRENT_REBASES_PER_REPO}); skipping dispatch")
    true
  end

  def merge_train_active_for_stack?
    train = RebaseWorkflowSelector.active_merge_trains_for_jobs([ @job ]).order(:id).first
    return false unless train

    audit("auto_merge: PR ##{@job.pr_number} needs rebase but merge train ##{train.id} is active for this stack; waiting for the train to finish")
    Rails.logger.info("[PollMergeStateJob] #{@job.slug} PR ##{@job.pr_number} needs rebase but merge train ##{train.id} is active for this stack; skipping dispatch")
    true
  end

  def automatic_stack_rebase_deferred_until_epic_materialized?
    return false unless RebaseWorkflowSelector.stack_rebase?(@job)

    epic = @job.epic
    return false unless epic
    return false if epic.fully_materialized_for_stack_rebase?

    audit("auto_merge: PR ##{@job.pr_number} needs a stack rebase but #{epic.slug} still has unimplemented child work; waiting")
    Rails.logger.info("[PollMergeStateJob] #{@job.slug} PR ##{@job.pr_number} needs stack rebase but #{epic.slug} is not fully materialized; skipping dispatch")
    true
  end

  # A same-repo external PR whose most recent external_pr_ingest Workflow
  # failed is an operator-action state (deterministic grader/application
  # failure, or exhausted repair iterations). Rebase must not be the
  # implicit recovery path for that — the operator retries ingestion
  # explicitly (Retry PR Ingestion), which dispatches a fresh
  # external_pr_ingest Workflow and clears this gate.
  def external_pr_ingest_not_ready?
    return false unless @job.external_pr_ingest_blocked?

    audit("auto_merge: PR ##{@job.pr_number || @job.external_pr_number} needs rebase but its external_pr_ingest workflow failed and has not been retried; waiting for operator action")
    Rails.logger.info("[PollMergeStateJob] #{@job.slug} PR ##{@job.pr_number || @job.external_pr_number} needs rebase but external_pr_ingest failed; skipping dispatch until retried")
    true
  end

  def start_blocked?
    if @job.dependencies_failed_for_execution?
      audit("auto_merge: PR ##{@job.pr_number} needs rebase but a dependency failed; waiting for operator action")
      Rails.logger.info("[PollMergeStateJob] #{@job.slug} PR ##{@job.pr_number} needs rebase but a dependency failed; skipping dispatch")
      return true
    end

    unless @job.dependencies_satisfied_for_execution?
      audit("auto_merge: PR ##{@job.pr_number} needs rebase but dependencies are not ready for execution; waiting")
      Rails.logger.info("[PollMergeStateJob] #{@job.slug} PR ##{@job.pr_number} needs rebase but dependencies are not ready for execution; skipping dispatch")
      return true
    end

    unless @job.ready_for_execution?
      audit("auto_merge: PR ##{@job.pr_number} needs rebase but the job is not ready for execution; waiting")
      Rails.logger.info("[PollMergeStateJob] #{@job.slug} PR ##{@job.pr_number} needs rebase but job is not ready for execution; skipping dispatch")
      return true
    end

    false
  end

  # Skip dispatching a stack_rebase when the last rebase workflow was
  # cancelled because stack dependencies weren't ready AND the parent
  # job's state hasn't changed since — creating and immediately cancelling
  # a new workflow every poll is wasteful churn with no chance of success.
  # Returns to normal dispatch as soon as the parent job is updated (state
  # transition, any attribute change via update!).
  def stack_rebase_blocked_by_unchanged_deps?
    return false unless RebaseWorkflowSelector.stack_rebase?(@job)

    last_blocked = @job.workflows
      .where(trigger_kind: RebaseWorkflowSelector::TRIGGER_KINDS, state: "cancelled")
      .reorder(id: :desc)
      .first
    return false unless last_blocked
    return false unless WorkUnits::StartBlock.for(last_blocked).blocked_for?(StepDispatcher::STACK_BLOCK_REASON)

    blocked_at_str = last_blocked.artifact("start_blocked_at").to_s
    return false if blocked_at_str.blank?

    blocked_at = begin
      Time.zone.parse(blocked_at_str)
    rescue ArgumentError, TypeError
      return false
    end

    parent = @job.parent_job
    return false unless parent

    parent.updated_at <= blocked_at
  end
end
