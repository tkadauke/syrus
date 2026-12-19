class PollPullRequestJob < ApplicationJob
  COMMENT_WATERMARK_OVERLAP = 5.minutes
  include SkipIfPending
  include GithubPollingRateLimitGuard
  include GithubPrPollHelpers

  queue_as :polling
  PR_CHECK_CACHE_REFRESH_INTERVAL = 5.minutes
  PERSISTENCE_CONTENTION_CATCH_UP_DELAY = 30.seconds
  TRANSIENT_GITHUB_ERROR_CLASSES = [
    Octokit::ServerError,
    Faraday::TimeoutError,
    Faraday::ConnectionFailed
  ].freeze

  # Max ci_failure workflows on a Job in any rolling 24h window. CI
  # failures CAN runaway loop (agent's fix introduces new failures →
  # push → CI runs on new sha → another ci_failure workflow → repeat),
  # since each successful agent push advances head_sha and resets the
  # `last_ci_handled_sha` watermark. The 24h window means a long-quiet
  # Job recovers a fresh budget naturally; lifetime caps prevented
  # recovery forever, which was wrong.
  CI_FAILURE_WINDOW = 24.hours
  CI_FAILURE_CAP = 3
  NO_EFFECTIVE_CI_REPAIR_REASON = "CI repair made no effective change and checks are still failing"

  # One concurrent poll per Job — same Job's poll fanout shouldn't race
  # the watermark or stack two pr_comment Runs at once.
  limits_concurrency to: 1, key: ->(job_id, *) { "pr_poll:#{job_id}" }

  # `manual: true` is set by the Job detail feedback command (operator
  # clicked the "Check for PR feedback" button). The pr_comment /
  # ci_failure caps are runaway-loop defenses for the autonomous
  # 5-minute poller; the operator clicking the button is an
  # explicit override of that defense, so we skip the cap checks
  # in that path. Without this, the button silently no-ops on Jobs
  # that have already burned through their pr_comment quota.
  def perform(job_id, manual: false, agent_provider: nil)
    @manual = manual
    @agent_provider = agent_provider.presence
    @job = Job.find_by(id: job_id)
    return unless @job&.open? && @job.pr_number.present?
    return if @job.repository.archived?

    pr_repo = @job.effective_pr_repository
    retry_kwargs = { manual: manual }
    retry_kwargs[:agent_provider] = @agent_provider if @agent_provider
    return if github_polling_rate_limited?(pr_repo, user: @job.user, manual: manual, retry_args: [ job_id ], retry_kwargs: retry_kwargs)

    with_github_polling_rate_limit_backoff(pr_repo, user: @job.user, manual: manual, retry_args: [ job_id ], retry_kwargs: retry_kwargs) do
      @client = GithubClient.for(repository: pr_repo, user: @job.user)
      @slug = pr_repo.slug
      @pr = @client.pull_request(@slug, @job.pr_number)

      # Reaching this point means the user's GH token is at least
      # readable for pull_request — clear any stale "API blocked"
      # banner. Per-branch errors below mark it again if needed.
      @client.clear_api_blocked!

      return close_merged_pr if @pr.merged
      return handle_upstream_pr_reopened if upstream_pr_was_reopened?

      if @pr.state == "closed"
        handle_upstream_pr_closed
        return
      end

      return close_with("syrus_stop") if has_label?(@pr, "syrus-stop")

      react_to_pr_reviews
      react_to_pr_comments
      react_to_ci_failures
    end
  rescue Octokit::Forbidden, Octokit::Unauthorized => e
    # The pull_request fetch itself failed on permissions — record
    # for the banner, then re-raise so SolidQueue's failed_executions
    # table reflects the actual error class for later diagnostics.
    @client&.mark_api_blocked!(strip_docs_url(e.message)) || @job&.user&.mark_gh_api_blocked!(strip_docs_url(e.message))
    raise
  rescue *TRANSIENT_GITHUB_ERROR_CLASSES => e
    Rails.logger.warn("[PollPullRequestJob] #{@job&.slug || job_id}: transient GitHub polling failure — #{e.class}: #{e.message}")
  end

  private

  # ----- upstream PR closed / grace period -----------------------------------

  def upstream_pr_was_reopened?
    @pr.state == "open" && @job.needs_attention_reason == "upstream_pr_closed"
  end

  def handle_upstream_pr_reopened
    Rails.logger.info("[PollPullRequestJob] #{@job.slug}: upstream PR reopened; clearing grace period")
    @job.clear_needs_attention!
    @job.cancel_grace_period!
    # Resume normal polling for this cycle.
    react_to_pr_reviews
    react_to_pr_comments
    react_to_ci_failures
  end

  def handle_upstream_pr_closed
    if @job.in_grace_period? && @job.needs_attention_reason == "upstream_pr_closed"
      # Still in grace period, still closed — do nothing until expiry or reopen.
      return
    end

    reason = closed_pull_request_reason
    if reason == "pr_merged"
      # Shouldn't reach here (we guard on @pr.merged above), but handle defensively.
      close_with("pr_merged")
      return
    end

    if reason == "not_needed"
      close_with("not_needed")
      return
    end

    # Closed without merge: set needs_attention + start grace period.
    @job.set_needs_attention!(reason: "upstream_pr_closed")
    return if @job.grace_period_expires_at.present?

    duration = @job.repository.upstream_pr_grace_period_days.days
    @job.start_grace_period!(duration: duration)
    Rails.logger.info("[PollPullRequestJob] #{@job.slug}: upstream PR closed; grace period #{duration / 86400}d started")

    StackRebaseCoordinator.parent_closed(@job)
  end

  # ----- upstream PR review state --------------------------------------------

  def react_to_pr_reviews
    reviews = Array(@client.pr_reviews(@slug, @job.pr_number))
    react_to_review_state(reviews)
    return if withdraw_unstanding_github_review_approval!(reviews)

    # Only a standing approval is recorded: a reviewer's latest verdict, from
    # a human, while nobody requests changes. Recording an older APPROVED
    # review of a reviewer who has since requested changes would approve a
    # Job the next poll has to withdraw again. Write access as at landing
    # (AutoMergeGate): an approval the gate will not honour approved the Job,
    # every landing failed "PR is not approved", and the next poll approved
    # it again (F169).
    approvals = GithubReviewApprovals.standing_approvals(reviews)
    return if approvals.empty?

    if fork_review_upstream_job? && multi_person_review_policy?
      react_to_upstream_pr_reviews_multi(approvals)
    else
      react_to_pr_reviews_single(approvals)
    end
  end

  # A `github_review` approval survives rebases and force-pushes of the same
  # change (AutoMergeGate.recorded_github_review_approval?), so it has to be
  # withdrawn here once the review behind it no longer stands: the reviewer
  # dismissed it, a reviewer requested changes, or only a bot still
  # approves. Syrus-side approvals are not affected -- a review requesting
  # changes holds them in the landing queue instead.
  def withdraw_unstanding_github_review_approval!(reviews)
    return false unless AutoMergeGate.recorded_github_review_approval?(@job)
    return false if GithubReviewApprovals.standing_approvals(reviews).any?

    reason = GithubReviewApprovals.changes_requested?(reviews) ? "a reviewer requested changes" : "the approving review no longer stands"
    Rails.logger.info("[PollPullRequestJob] #{@job.slug}: withdrawing github_review approval; #{reason}")
    run = @job.current_run
    JobLog.append!(run: run, kind: "system", chunk: "landing_queue: withdrew GitHub review approval of PR ##{@job.pr_number}: #{reason}") if run
    # GitHub already shows the reviewers' verdicts, so unlike
    # clear_stale_approval! this dismisses no review: another reviewer's
    # approval stays on the PR for when the requested changes are resolved.
    @job.stop_landing! if @job.landing?
    @job.reload
    @job.unapprove! if @job.may_unapprove?
    true
  end

  def react_to_review_state(reviews)
    if changes_requested?(reviews)
      @job.set_needs_attention!(reason: "upstream_pr_changes_requested")
    elsif @job.needs_attention_reason == "upstream_pr_changes_requested"
      # All CHANGES_REQUESTED reviews are now APPROVED or DISMISSED.
      @job.clear_needs_attention!
    end
  end

  # Returns true if any reviewer's *latest* review is CHANGES_REQUESTED.
  def changes_requested?(reviews)
    latest_per_reviewer(reviews).any? { |review| review.state == "CHANGES_REQUESTED" }
  end

  def latest_per_reviewer(reviews)
    reviews
      .group_by { |review| review.respond_to?(:user) ? review.user&.login : nil }
      .values
      .map { |reviewer_reviews| reviewer_reviews.max_by { |r| review_submitted_at(r) || Time.at(0) } }
      .compact
  end

  # ----- close ---------------------------------------------------------------

  def close_merged_pr
    Rails.logger.info("[PollPullRequestJob] closing #{@job.slug}: pr_merged")
    PullRequestMergeCloser.call(job: @job, landed_sha: @pr.merge_commit_sha)
  end

  def close_with(reason)
    return close_merged_pr if reason == "pr_merged"

    Rails.logger.info("[PollPullRequestJob] closing #{@job.slug}: #{reason}")
    @job.update!(grace_period_expires_at: nil)
    return unless JobClosure.request!(@job, reason) == :closed

    StackRebaseCoordinator.parent_closed(@job) if reason == "pr_closed"

    if @job.branch_name.present? && @job.branch_deleted_at.nil?
      if fork_review_upstream_job?
        # For fork-review jobs, the upstream PR being closed (without merge) also means we
        # should clean up the feature branch on the fork and notify the job owner.
        delete_fork_branch
        notify_upstream_pr_closed(reason)
      end
    end
  end

  def delete_fork_branch
    fork_client = GithubClient.for(repository: @job.repository, user: @job.user)
    fork_client.delete_branch(@job.repository.slug, @job.branch_name)
    @job.update_column(:branch_deleted_at, Time.current)
  rescue => e
    Rails.logger.warn("[PollPullRequestJob] #{@job.slug}: could not delete fork branch — #{e.message}")
  end

  def fork_review_upstream_job?
    @job.pr_repository_id.present? && @job.pr_repository_id != @job.repository_id
  end

  def notify_upstream_pr_closed(reason)
    recipient = @job.owner_user || @job.user
    body = "Upstream PR ##{@job.pr_number} for #{@job.slug} was closed without merge: #{@job.title.truncate(80)}"
    body = "Upstream PR ##{@job.pr_number} for #{@job.slug} closed (no changes): #{@job.title.truncate(80)}" if reason == "not_needed"

    NotificationService.create_for(
      user: recipient,
      kind: "upstream_pr_closed",
      job: @job,
      pr_url: App::Presentation.job_pr_url(@job),
      body: body
    )
  rescue => e
    Rails.logger.warn("[PollPullRequestJob] #{@job.slug}: could not send upstream_pr_closed notification — #{e.message}")
  end

  def closed_pull_request_reason
    ClosedPullRequestResolution.reason(job: @job, pr: @pr, client: @client)
  end

  def has_label?(pr, name)
    Array(pr.labels).any? { |l| l.name == name }
  end

  def react_to_pr_reviews_single(approvals)
    latest_approval = approvals.max_by { |review| review_submitted_at(review) || Time.at(0) }
    return unless latest_approval

    sorted = approvals.sort_by { |r| review_submitted_at(r) || Time.at(0) }
    sorted.each do |review|
      submitted_at = review_submitted_at(review) || Time.current
      github_login = review.user&.respond_to?(:login) ? review.user.login : nil
      reviewer_user = github_login.present? ? User.find_by(github_handle: github_login) : nil

      @job.record_github_review_approval!(
        approved_at: submitted_at,
        review_url: review.respond_to?(:html_url) ? review.html_url : nil,
        reviewer_user: reviewer_user
      )
    end
  end

  # For fork-review mode with two_person or final_say policy, we need multiple
  # GitHub approvers on the upstream PR. Each approving reviewer is matched to
  # a Syrus user by github_handle and recorded as a JobApproval. Once the
  # policy's satisfaction condition is met, the job is approved for landing.
  def react_to_upstream_pr_reviews_multi(approvals)
    newly_recorded = false

    approvals.each do |review|
      github_handle = review.user&.login.to_s.presence
      next unless github_handle

      reviewer = User.where("LOWER(github_handle) = ?", github_handle.downcase).first
      next unless reviewer

      approval = @job.job_approvals.find_or_initialize_by(user: reviewer)
      next if approval.persisted?

      approval.save!
      newly_recorded = true
      Rails.logger.info("[PollPullRequestJob] #{@job.slug}: recorded upstream PR approval from @#{github_handle} (user #{reviewer.id})")
    end

    return unless newly_recorded || @job.reload.job_approvals.exists?
    return unless @job.approval_satisfied?
    return unless @job.may_approve?

    # Approval is independent of runtime and feedback work, as on the
    # single-reviewer path (formal/SyrusModel/ApprovalPaths.lean).
    @job.approve!(via: "github_review")
  end

  def multi_person_review_policy?
    ReviewPolicies.for(@job.repository.review_policy).new(@job).multi_person?
  end

  # ----- pr_comment branch ------------------------------------------------

  # No cap here. The timestamp is only a fetch/ingestion optimization; durable
  # per-comment workflow ownership provides the exactly-once boundary.
  def react_to_pr_comments
    return if pending_followup?
    return if provider_circuit_open?("pr_comment")

    cutoff = feedback_cutoff
    all_comments = fetch_all_comments
    new_comments = comments_needing_ingestion(all_comments, cutoff: cutoff)
    return if new_comments.empty?

    # Attribute and classify each new comment; only trigger a workflow
    # when at least one qualifies (job-owner actionable, or any actionable
    # when feedback_policy == 'auto').
    ingestion = ingest_new_comments(new_comments)
    return unless ingestion.any_qualifying?

    enqueue_followup_run(
      all_comments: all_comments,
      new_comments: new_comments,
      qualifying_records: ingestion.qualifying_records
    )
  end

  def comments_needing_ingestion(comments, cutoff:)
    return comments if cutoff.nil?

    overlap_cutoff = cutoff - COMMENT_WATERMARK_OVERLAP
    recorded = PrReviewComment.where(job: @job).pluck(:comment_kind, :github_comment_id).to_set
    comments.select do |comment|
      kind = comment.respond_to?(:path) && comment.path.present? ? "review" : "issue"
      created_at = comment.created_at
      created_at.nil? || created_at >= overlap_cutoff || !recorded.include?([ kind, comment.id ])
    end
  end

  def pending_followup?
    WorkUnits::Ownership.active_for_job_kind?(@job, Workflow::TriggerKind.feedback_values)
  end

  # Fetches the FULL comment thread (no `since:` cutoff), not just new
  # comments since the watermark. The agent needs the prior comments
  # too — otherwise it loses the arc of the conversation and
  # oscillates: addresses feedback in round N, reverts in round N+1,
  # re-adds in round N+2. The new-vs-prior distinction is preserved
  # by tagging in the artifact so the prompt can flag what's
  # actionable this round.
  def fetch_all_comments
    issue_comments = @client.pr_issue_comments(@slug, @job.pr_number)
    review_comments = @client.pr_review_comments(@slug, @job.pr_number)
    reject_syrus_bot_comments(issue_comments + review_comments).sort_by(&:created_at)
  end

  # `limits_concurrency` is only a Solid Queue semaphore — it can lapse (past
  # `expires_at` while a worker is still alive, or a manual re-enqueue) the
  # same way RunJob's equivalent key can, which is why RunJob pairs its key
  # with a real `Run#with_lock` backstop. Without one here, two concurrent
  # pollers could both compute the same "new" comments against the same
  # stale `last_seen_comment_at` and both enqueue a follow-up workflow. The
  # row lock re-reads the watermark right before the decision: whichever
  # poller commits first advances it, and the loser re-filters against the
  # fresh value and backs off instead of creating a duplicate workflow.
  def enqueue_followup_run(all_comments:, new_comments:, qualifying_records: [])
    ingest_comment_images(new_comments)

    latest = new_comments.map(&:created_at).compact.max
    workflow = nil

    begin
      PollingPersistenceRetry.call(
        job: @job,
        boundary: "pr_comment_transaction",
        context: { pr_number: @job.pr_number, pr_repository_id: @job.effective_pr_repository.id }
      ) do |retry_number|
        @job.reload if retry_number.positive?
        @job.with_lock do
          @job.reload(lock: true)
          fresh_cutoff = feedback_cutoff
          consumable_records = PrReviewComment.where(
            id: qualifying_records.map(&:id),
            qualified_for_workflow: true,
            handling_workflow_id: nil
          ).lock.to_a
          next if consumable_records.empty?

          clear_stale_approval!

          # Stash the full comment payload + the cutoff timestamp on the
          # workflow as a structured artifact; Steps::Respond reads it at
          # run time and composes the Prompts::PrFeedback prompt itself.
          # Polling job stays ignorant of prompt internals.
          iteration = feedback_iteration_number
          source_handle = consumable_records.first&.github_handle

          artifacts = {
            "pr_comments" => all_comments.map { |c| serialize_comment(c) },
            "feedback_cutoff" => fresh_cutoff&.iso8601,
            "pr_feedback_iteration" => iteration,
            "pr_feedback_auto" => true,
            "pr_feedback_source_handle" => source_handle,
            "pr_review_comment_ids" => consumable_records.map(&:id)
          }
          workflow = WorkUnits::Launcher.instantiate(
            kind: "pr_comment",
            job: @job,
            artifacts: artifacts,
            agent_provider: @agent_provider
          )

          consumable_records.each do |record|
            record.mark_handling_started!(workflow: workflow, by: "auto_poll")
          end

          @job.update!(last_seen_comment_at: latest) if latest && (@job.last_seen_comment_at.nil? || latest > @job.last_seen_comment_at)
        end
      end
    rescue *PollingPersistenceRetry::RETRYABLE_ERRORS => e
      schedule_persistence_contention_catch_up(error: e, boundary: "pr_comment_transaction")
      return
    end

    return unless workflow

    WorkUnits::Launcher.start!(workflow)
  rescue WorkUnits::Launcher::LockConflict => e
    Rails.logger.info("[PollPullRequestJob] #{@job.slug}: pr_comment already locked by WorkUnit ##{e.work_unit.id}")
  end

  def schedule_persistence_contention_catch_up(error:, boundary:)
    Rails.logger.warn(
      {
        event: "github_polling_persistence_catch_up_scheduled",
        boundary: boundary,
        job_id: @job.id,
        job_slug: @job.slug,
        repository_id: @job.repository_id,
        pr_repository_id: @job.effective_pr_repository.id,
        pr_number: @job.pr_number,
        error_class: error.class.name,
        error_message: error.message
      }.to_json
    )
    retry_job(wait: PERSISTENCE_CONTENTION_CATCH_UP_DELAY, error: error)
  end

  def feedback_iteration_number
    @job.workflows.where(trigger_kind: Workflow::TriggerKind.feedback_values).count + 1
  end

  def clear_stale_approval!
    @job.stop_landing! if @job.landing?
    @job.reload
    return unless @job.may_unapprove?

    Job::ApprovalUnapprover.call(job: @job, user: @job.user)
  end

  def ingest_comment_images(new_comments)
    new_comments.each do |comment|
      JobImageAttachmentIngestor.ingest_markdown_images(job: @job, markdown: comment.body)
    end
  end

  def feedback_cutoff
    return @job.last_feedback_addressed_at if @manual

    [ @job.last_seen_comment_at, @job.last_feedback_addressed_at ].compact.max
  end

  def ingest_new_comments(new_comments)
    issue_new = new_comments.reject { |c| c.respond_to?(:path) && c.path.present? }
    review_new = new_comments.select { |c| c.respond_to?(:path) && c.path.present? }

    user = @job.owner_user || @job.user
    provider = @agent_provider.presence || @job.workflow_agent_provider
    pr_type = pr_type_for_job

    issue_result = PrCommentIngester.call(
      job: @job, comments: issue_new, pr_type: pr_type,
      comment_kind: "issue", user: user, agent_provider: provider
    )
    review_result = PrCommentIngester.call(
      job: @job, comments: review_new, pr_type: pr_type,
      comment_kind: "review", user: user, agent_provider: provider
    )

    PrCommentIngester::Result.new(
      qualifying_records: issue_result.qualifying_records + review_result.qualifying_records,
      non_qualifying_records: issue_result.non_qualifying_records + review_result.non_qualifying_records
    )
  end

  def pr_type_for_job
    return "upstream" if @job.pr_repository_id.present? && @job.pr_repository_id != @job.repository_id

    "direct"
  end

  # ----- ci_failure branch -----------------------------------------------

  def react_to_ci_failures
    head_sha = @pr.head&.sha
    return unless head_sha.present?
    return if pr_checks_cache_allows_skip?(head_sha)

    # Fetch all check runs in one API call: updates the landing-gate cache
    # (pr_checks_state) AND collects failure details for ci_failure workflows.
    detail = @client.check_runs_detail_for(@slug, head_sha)
    cache_pr_checks_state(head_sha, detail)
    record_target_health_from_ci_checks(head_sha, detail)
    unless @manual || @job.repository.ci_repair_enabled?
      Rails.logger.info("[PollPullRequestJob] #{@job.slug}: ci_failure suppressed because repository CI repair is disabled")
      return
    end
    return if ci_infrastructure_failure_only?(head_sha, detail)
    return if main_health_broken?

    if no_effective_ci_repair?(head_sha, detail)
      record_no_effective_ci_repair!(head_sha, detail)
      return
    end

    return if @job.last_ci_handled_sha == head_sha   # already reacted to this commit
    return if landing_workflow_active?
    return if ci_repair_deferred_until_approval?
    return if ci_repair_deferred_to_epic_merge_train?
    return if ci_failure_cap_reached?
    return if pending_ci_failure_run?
    return if provider_circuit_open?("ci_failure")
    return unless detail[:any_failed?]
    return if ci_repair_base_not_ready?(head_sha)
    return if active_ci_repair_for_same_base?

    enqueue_ci_failure_run(head_sha, repairable_failed_checks(detail[:failed_checks]))
  rescue *PollingPersistenceRetry::RETRYABLE_ERRORS => e
    schedule_persistence_contention_catch_up(error: e, boundary: "pr_checks")
  rescue Octokit::Forbidden, Octokit::Unauthorized => e
    # Check-runs requires `Checks: read` (fine-grained) or `repo`
    # (classic). PR-comment polling above doesn't, so we treat
    # check-runs as best-effort: record the failure on the user
    # for the banner, log, and let the rest of the poll proceed.
    # Pre-existing pr_comment Runs that already enqueued this poll
    # shouldn't all die because CI scope is missing.
    reason = strip_docs_url(e.message)
    @client.mark_api_blocked!("check-runs: #{reason}")
    Rails.logger.warn("[PollPullRequestJob] #{@job.slug}: ci_failure path disabled — #{reason[0, 160]}")
  rescue *TRANSIENT_GITHUB_ERROR_CLASSES => e
    Rails.logger.warn("[PollPullRequestJob] #{@job.slug}: ci_failure check-runs skipped after transient GitHub failure — #{e.class}: #{e.message}")
  end

  def cache_pr_checks_state(head_sha, detail)
    state = if detail[:any_failed?] then "failing"
    elsif detail[:pending?] then "pending"
    elsif detail[:all_passed?] then "passing"
    else "unknown"
    end
    return if pr_checks_cache_fresh?(head_sha, state)

    attrs = {
      pr_checks_sha: head_sha,
      pr_checks_base_sha: pr_base_sha,
      pr_checks_state: state,
      pr_checks_checked_at: Time.current,
      pr_checks_failing_names: Job.failing_check_names_from(detail)
    }
    if no_effective_ci_repair_landing_reason? &&
       (!state.in?(%w[failing pending]) || (@job.pr_checks_sha.present? && @job.pr_checks_sha != head_sha))
      attrs[:landing_failure_reason] = nil
    end
    PollingPersistenceRetry.call(job: @job, boundary: "pr_checks") do |retry_number|
      @job.reload if retry_number.positive?
      @job.update_columns(attrs)
    end
  end

  def record_target_health_from_ci_checks(head_sha, detail)
    TargetHealthCiCheckRecorder.record!(
      job: @job,
      head_sha: head_sha,
      detail: detail
    )
  end

  def pr_checks_cache_fresh?(head_sha, state)
    return false if no_effective_ci_repair_landing_reason?
    return false unless @job.pr_checks_sha == head_sha
    return false if pr_base_sha.present? && @job.pr_checks_base_sha != pr_base_sha
    return false unless @job.pr_checks_state == state
    # A Job cached before failing names were recorded is not fresh enough to
    # skip: the landing gate needs the names to attribute the failure.
    return false if state == "failing" && @job.pr_checks_failing_names.nil?
    return false if @job.pr_checks_checked_at.blank?

    @job.pr_checks_checked_at > PR_CHECK_CACHE_REFRESH_INTERVAL.ago
  end

  def pr_checks_cache_allows_skip?(head_sha)
    return false if no_effective_ci_repair_landing_reason?
    return false unless @job.pr_checks_sha == head_sha
    return false if pr_base_sha.present? && @job.pr_checks_base_sha != pr_base_sha
    return false unless @job.pr_checks_checked_at&.> PR_CHECK_CACHE_REFRESH_INTERVAL.ago

    case @job.pr_checks_state
    when "passing", "pending"
      true
    when "failing"
      @job.last_ci_handled_sha == head_sha ||
        landing_workflow_active? ||
        ci_repair_deferred_until_approval? ||
        ci_repair_deferred_to_epic_merge_train? ||
        pending_ci_failure_run?
    else
      false
    end
  end

  def ci_infrastructure_failure_only?(head_sha, detail)
    failed_checks = Array(detail[:failed_checks] || detail["failed_checks"])
    return false unless failed_checks.any?
    return false unless failed_checks.all? { |check| ci_infrastructure_check?(check) }

    reason = "CI infrastructure failed before repository tests ran on #{head_sha[0, 7]}"
    @job.update!(landing_failure_reason: reason) unless @job.landing_failure_reason == reason
    Rails.logger.info("[PollPullRequestJob] #{@job.slug}: #{reason}; skipping agentic CI repair")
    true
  end

  def ci_infrastructure_check?(check)
    value = check[:failure_kind] || check["failure_kind"]
    value.to_s == "ci_infrastructure"
  end

  # Do not blame the Job's own diff when a work-policy provider says the base
  # is unavailable. Repair work remains exempt through the provider itself.
  def main_health_broken?
    veto = WorkGates.evaluate(job: @job).veto_for(StepDispatcher::MAIN_HEALTH_BLOCK_REASON)
    return false unless veto

    Rails.logger.info("[PollPullRequestJob] #{@job.slug}: ci_failure suppressed while main branch is broken")
    true
  end

  # Octokit error messages are shaped:
  #   "GET https://...: 403 - <real message> // See: <docs_url>"
  # We want the operator-facing slice (everything before the
  # ` // See:` documentation pointer) but split-on-`//` would
  # eat the URL's own protocol prefix. Anchor on " // " (with
  # spaces) to preserve the URL.
  def strip_docs_url(message)
    message.to_s.split(/ \/\/ /, 2).first.to_s.strip
  end

  # Rolling-window cap: max CI_FAILURE_CAP ci_failure workflows in
  # the last CI_FAILURE_WINDOW. Lifetime caps left long-running Jobs
  # permanently locked out after burning through their budget; a
  # rolling window lets a Job recover after the loop quiets down.
  def ci_failure_cap_reached?
    return false if @manual  # operator-initiated polls bypass autopoll defenses

    # Repair jobs must keep absorbing CI feedback until main is fixed.
    return false if @job.main_branch_repair?

    recent = @job.workflows.where(trigger_kind: "ci_failure")
                           .where("created_at >= ?", CI_FAILURE_WINDOW.ago)
                           .count
    return false unless recent >= CI_FAILURE_CAP
    Rails.logger.info("[PollPullRequestJob] #{@job.slug} hit ci_failure cap (#{CI_FAILURE_CAP} in #{CI_FAILURE_WINDOW.inspect}); skipping")
    true
  end

  def pending_ci_failure_run?
    WorkUnits::Ownership.active_for_job_kind?(@job, "ci_failure")
  end

  def landing_workflow_active?
    if (unit = WorkUnits::Ownership.active_ci_failure_blocking_unit_for_job(@job))
      Rails.logger.info("[PollPullRequestJob] #{@job.slug}: ci_failure suppressed while #{unit.kind} work unit ##{unit.id} is active")
      return true
    end

    return false unless @job.landing?

    Rails.logger.info("[PollPullRequestJob] #{@job.slug}: ci_failure suppressed while landing is active")
    true
  end

  def ci_repair_deferred_until_approval?
    return false if @job.main_branch_repair?
    return false if @job.approved?

    Rails.logger.info("[PollPullRequestJob] #{@job.slug}: ci_failure deferred until job is approved")
    true
  end

  # An approved Epic child's CI is repaired on the merge train's integration
  # branch -- but only where PR checks do not gate landing. Under the gate,
  # MergeTrainDispatcher will not start a train while a member's checks are
  # red, so deferring there left the repair waiting for the train and the
  # train waiting for the repair, indefinitely.
  def ci_repair_deferred_to_epic_merge_train?
    return false if @manual
    return false if @job.main_branch_repair?
    return false unless @job.approved? && @job.epic_id.present?
    return false if @job.repository.pr_checks_gate_landing?

    Rails.logger.info("[PollPullRequestJob] #{@job.slug}: ci_failure deferred to Epic merge train")
    true
  end

  def provider_circuit_open?(trigger_kind)
    return false if @manual

    provider = @agent_provider.presence || @job.workflow_agent_provider
    workflow = @job.latest_workflow
    account = workflow.provider_account if workflow&.agent_provider == provider
    account ||= @job.user.default_provider_account(provider)
    circuit = ProviderCircuitBreaker.call(provider, include_logs: false, user: @job.user, provider_account: account)
    return false unless circuit.open?

    Rails.logger.info(
      "[PollPullRequestJob] #{@job.slug}: #{trigger_kind} suppressed because #{circuit.provider} circuit is open " \
      "(#{circuit.reason}, failures=#{circuit.failure_count}, jobs=#{circuit.job_count}, retry_after=#{circuit.retry_after})"
    )
    true
  end

  def ci_repair_base_not_ready?(head_sha)
    return false if @manual
    return false if @job.main_branch_repair?

    base_sha = pr_base_sha
    unless base_sha
      Rails.logger.info("[PollPullRequestJob] #{@job.slug}: ci_failure suppressed because PR base SHA is unknown")
      PollMergeStateJob.perform_later(@job.id)
      return true
    end

    distance = commits_behind_base(head_sha: head_sha, base_sha: base_sha)
    if distance.nil?
      Rails.logger.info("[PollPullRequestJob] #{@job.slug}: ci_failure suppressed because commits-behind could not be verified")
      PollMergeStateJob.perform_later(@job.id)
      return true
    end

    @job.update_column(:commits_behind_base, distance) if @job.commits_behind_base != distance
    if distance.positive?
      dispatch_rebase_before_ci_repair(distance)
      return true
    end

    return false unless @job.repository.main_branch_health_enabled?
    return false if clean_base_health_known?(base_sha)

    # An unhealthy base used to suppress repair outright. That is right for
    # failures the PR *inherited* -- repairing a check that is broken on the
    # base chases someone else's bug, and a base refresh is what fixes it once
    # the base is green. It is wrong for failures the PR *introduced*: a check
    # that passes on the base and fails here is this branch's own, repairable
    # whatever else is broken upstream. Suppressing those meant one broken check
    # on the base silently disabled CI repair for every Job in the fleet.
    if (introduced = introduced_failing_check_names(base_sha)).present?
      Rails.logger.info("[PollPullRequestJob] #{@job.slug}: base #{base_sha[0, 7]} is unhealthy but #{introduced.join(', ')} fail only here; repairing those")
      BaseBranchHealth.poll_later(@job.repository_id)
      return false
    end

    Rails.logger.info("[PollPullRequestJob] #{@job.slug}: ci_failure suppressed because base #{base_sha[0, 7]} is not known healthy")
    BaseBranchHealth.poll_later(@job.repository_id)
    true
  end

  # Checks failing on this PR that are NOT failing on its base. Empty means every
  # failure is inherited and there is nothing here to repair.
  #
  # Both sides are read from what the poll just persisted, so this never issues
  # another API call: `cache_pr_checks_state` wrote `pr_checks_failing_names`
  # earlier in this same `react_to_ci_failures` pass.
  def introduced_failing_check_names(base_sha)
    CiRepair::FailingCheckComparison.call(job: @job, base_sha: base_sha, stacked_parent_fallback: true)
  end

  def pr_base_sha
    @pr&.base&.sha.to_s.presence
  end

  def commits_behind_base(head_sha:, base_sha:)
    pr_repo = @job.effective_pr_repository
    CommitsBehindCalculator.call(repository: pr_repo, user: @job.user, head_sha: head_sha, base_sha: base_sha)
  rescue StandardError => e
    Rails.logger.warn("[PollPullRequestJob] #{@job.slug}: commits-behind check skipped before ci_failure: #{e.class}: #{e.message}")
    nil
  end

  def dispatch_rebase_before_ci_repair(distance)
    Rails.logger.info("[PollPullRequestJob] #{@job.slug}: ci_failure suppressed because PR is #{distance} commits behind base; dispatching rebase first")
    return if RebaseWorkflowSelector.active_for_stack?(@job)
    return if @job.dependencies_failed_for_execution?
    return unless @job.dependencies_satisfied_for_execution?
    return unless @job.ready_for_execution?

    workflow = RebaseWorkflowSelector.instantiate(job: @job, pr: @pr)
    WorkUnits::Launcher.start!(workflow)
  rescue WorkUnits::Launcher::LockConflict => e
    Rails.logger.info("[PollPullRequestJob] #{@job.slug}: rebase before ci_failure already locked by WorkUnit ##{e.work_unit.id}")
  end

  def clean_base_health_known?(base_sha)
    repository = @job.repository
    branch = @job.effective_base_branch
    return true if branch == repository.default_branch &&
      repository.last_health_checked_sha == base_sha && repository.main_health == "healthy"

    BaseBranchHealth.checks
      .where(repository: repository, branch: branch, sha: base_sha)
      .where(ci_health: %w[healthy not_configured], grader_health: "healthy")
      .exists?
  end

  def active_ci_repair_for_same_base?
    return false if @manual
    return false if @job.main_branch_repair?

    base_sha = pr_base_sha
    return false unless base_sha

    if active_ci_failure_workflows_for_repository.any? { |workflow| ci_failure_base_sha_for(workflow) == base_sha }
      Rails.logger.info("[PollPullRequestJob] #{@job.slug}: ci_failure suppressed because another active CI repair is already handling base #{base_sha[0, 7]}")
      return true
    end

    false
  end

  def active_ci_failure_workflows_for_repository
    workflow_ids = WorkUnit
      .where(repository: @job.repository, kind: "ci_failure", state: WorkUnits::Gates::CiRepairSafety::RESERVING_STATES)
      .where.not(workflow_id: nil)
      .pluck(:workflow_id)

    Workflow.where(id: workflow_ids.uniq).includes(:job, work_unit: :work_intent)
  end

  def ci_failure_base_sha_for(workflow)
    workflow.artifact("base_sha") || workflow.work_unit&.work_intent&.payload_artifact("base_sha")
  end

  # When the base is unhealthy we only got here because some checks fail on this
  # PR and not on the base. Hand the repair exactly those, so the agent does not
  # spend its attempt chasing a failure it cannot fix from this branch. With a
  # healthy base every failure is this branch's own, so nothing is filtered.
  def repairable_failed_checks(failed_checks)
    base_sha = pr_base_sha
    return failed_checks if base_sha.blank?
    return failed_checks if clean_base_health_known?(base_sha)

    introduced = introduced_failing_check_names(base_sha)
    return failed_checks if introduced.blank?

    scoped = Array(failed_checks).select do |check|
      name = check.is_a?(Hash) ? (check[:name] || check["name"]) : check
      introduced.include?(name.to_s.strip)
    end
    scoped.presence || failed_checks
  end

  def enqueue_ci_failure_run(head_sha, failed_checks)
    failed_checks = failed_checks.map { |check| enrich_failed_check(check) }
    target_context = CiRepair::TargetContext.call(job: @job, head_sha: head_sha, failed_checks: failed_checks)
    failed_checks = target_context.failed_checks
    if ci_failure_diagnostics_missing?(failed_checks)
      record_missing_ci_failure_diagnostics!(head_sha, failed_checks)
      return
    end

    artifacts = {
      "head_sha"      => head_sha,
      "base_sha"      => pr_base_sha,
      "failed_checks" => failed_checks
    }
    artifacts["manual_ci_repair"] = { "source" => "manual_poll", "requested_at" => Time.current.iso8601 } if @manual
    result = WorkUnits::Launcher.create_and_start!(
      kind: "ci_failure",
      job: @job,
      artifacts: artifacts,
      agent_provider: @agent_provider
    )
    unless result.run
      Rails.logger.info("[PollPullRequestJob] #{@job.slug}: created CiFailure workflow ##{result.workflow.id} for #{head_sha[0..6]} but start was deferred")
      return
    end

    record_missed_target_edge_warnings!(result.workflow, target_context.missed_edges)
    @job.update!(last_ci_handled_sha: head_sha)
    Rails.logger.info("[PollPullRequestJob] #{@job.slug}: enqueued CiFailure workflow ##{result.workflow.id} for #{head_sha[0..6]} (#{failed_checks.size} failing)")
  rescue WorkUnits::Launcher::LockConflict => e
    Rails.logger.info("[PollPullRequestJob] #{@job.slug}: ci_failure already locked by WorkUnit ##{e.work_unit.id}")
  end

  def record_missed_target_edge_warnings!(workflow, missed_edges)
    Array(missed_edges).each do |edge|
      dedupe_key = edge["dedupe_key"].to_s
      next if dedupe_key.present? && ci_failed_skipped_target_warning_exists?(dedupe_key)

      WorkflowWarnings.record!(
        workflow: workflow,
        kind: "ci_failed_skipped_target",
        severity: "high",
        title: "CI failed for #{edge['target_label']} after target selection skipped it",
        evidence: edge,
        suggested_prompt: missed_target_edge_prompt(edge)
      )
    end
  end

  def ci_failed_skipped_target_warning_exists?(dedupe_key)
    WorkflowWarning
      .where(job: @job, kind: "ci_failed_skipped_target")
      .any? { |warning| warning.evidence.to_h["dedupe_key"].to_s == dedupe_key }
  end

  def missed_target_edge_prompt(edge)
    fixes = Array(edge["suggested_fixes"]).map { |fix| "- #{fix}" }.join("\n")
    <<~PROMPT.strip
      Investigate why CI check `#{edge['check_name']}` failed for target `#{edge['target_label']}` even though target selection skipped it as `#{edge['selection_reason']}`.

      Use the target context to add the missing dependency edge, move the grader into the correct nested `.syrus.yml`, widen the source scope, or declare an explicit CI target mapping.

      Suggested fixes:
      #{fixes}
    PROMPT
  end

  def no_effective_ci_repair?(head_sha, detail)
    @job.last_ci_handled_sha == head_sha &&
      (detail[:any_failed?] || detail[:pending?]) &&
      latest_succeeded_ci_failure_for(head_sha).present?
  end

  def latest_succeeded_ci_failure_for(head_sha)
    @latest_succeeded_ci_failure_for ||= {}
    @latest_succeeded_ci_failure_for[head_sha] ||= @job.workflows
      .where(trigger_kind: "ci_failure", state: "succeeded")
      .reorder(finished_at: :desc, id: :desc)
      .detect { |workflow| workflow.artifact("head_sha") == head_sha }
  end

  def record_no_effective_ci_repair!(head_sha, detail)
    workflow = latest_succeeded_ci_failure_for(head_sha)
    checks_state = detail[:any_failed?] ? "failing" : "pending"
    failed_checks = (detail[:failed_checks] || []).map do |check|
      check = check.to_h
      {
        "name" => check[:name] || check["name"],
        "conclusion" => check[:conclusion] || check["conclusion"],
        "html_url" => check[:html_url] || check["html_url"]
      }.compact
    end

    workflow.set_artifact!(
      "no_effective_ci_repair",
      {
        "head_sha" => head_sha,
        "checks_state" => checks_state,
        "failed_checks" => failed_checks,
        "detected_at" => Time.current.iso8601
      }
    )
    @job.update!(
      last_ci_handled_sha: head_sha,
      landing_failure_reason: "#{NO_EFFECTIVE_CI_REPAIR_REASON} on #{head_sha[0, 7]}"
    )
    Rails.logger.warn(
      "[PollPullRequestJob] #{@job.slug}: CI repair WF-#{workflow.id} made no effective change " \
      "for #{head_sha[0, 7]}; suppressing further automatic retries for this SHA"
    )
  end

  def no_effective_ci_repair_landing_reason?
    @job.landing_failure_reason.to_s.start_with?(NO_EFFECTIVE_CI_REPAIR_REASON)
  end

  def enrich_failed_check(check)
    CiRepair::CheckEnricher.call(check)
  end

  def ci_failure_diagnostics_missing?(failed_checks)
    failed_checks.any? && failed_checks.all? do |check|
      context = (check[:error_context] || check["error_context"]).to_h
      context[:parser].to_s == "empty" || context["parser"].to_s == "empty"
    end
  end

  def record_missing_ci_failure_diagnostics!(head_sha, failed_checks)
    failed = failed_checks.map do |check|
      context = (check[:error_context] || check["error_context"]).to_h
      {
        "name" => check[:name] || check["name"],
        "conclusion" => check[:conclusion] || check["conclusion"],
        "html_url" => check[:html_url] || check["html_url"],
        "error_summary" => context[:error_summary] || context["error_summary"]
      }.compact
    end
    reason = "CI failure diagnostics unavailable for #{head_sha[0, 7]}"
    if failed_checks.any? { |check| (check[:actions_access] || check["actions_access"]).to_s == "forbidden" }
      reason += ": GitHub refused access to the Actions logs; grant the GitHub App \"Actions: read\""
    end
    @job.update!(landing_failure_reason: reason) unless @job.landing_failure_reason == reason
    Rails.logger.warn(
      "[PollPullRequestJob] #{@job.slug}: suppressing ci_failure repair for #{head_sha[0, 7]} " \
      "because failed checks had no log or summary diagnostics: #{failed.inspect}"
    )
  end
end
