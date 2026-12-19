class PollExternalPrJob < ApplicationJob
  COMMENT_WATERMARK_OVERLAP = 5.minutes
  include SkipIfPending
  include GithubPollingRateLimitGuard
  include GithubPrPollHelpers

  queue_as :polling
  TRANSIENT_GITHUB_ERROR_CLASSES = [
    Octokit::ServerError,
    Faraday::TimeoutError,
    Faraday::ConnectionFailed
  ].freeze

  # One concurrent poll per Job — prevents races on the closure write.
  limits_concurrency to: 1, key: ->(job_id, *) { "external_pr_poll:#{job_id}" }

  def perform(job_id)
    @job = Job.find_by(id: job_id)
    return unless @job&.open? && @job.external_pr_number.present?
    return if !@job.external_pr? && @job.pr_number.present?
    return if @job.repository.archived?
    return if github_polling_rate_limited?(@job.repository, user: @job.user, retry_args: [ job_id ])

    with_github_polling_rate_limit_backoff(@job.repository, user: @job.user, retry_args: [ job_id ]) do
      @client = GithubClient.for(repository: @job.repository, user: @job.user)
      @slug = @job.repository.slug
      @pr = @client.pull_request(@slug, @job.external_pr_number)
      @client.clear_api_blocked!

      return close_with("external_pr_merged") if @pr.merged
      return close_with("external_pr_closed") if @pr.state == "closed"

      return unless @job.external_pr?

      react_to_pr_reviews
      return if @job.reload.closed?

      ingest_pr_comments
    end
  rescue *TRANSIENT_GITHUB_ERROR_CLASSES => e
    Rails.logger.warn("[PollExternalPrJob] #{@job&.slug || job_id}: transient GitHub polling failure — #{e.class}: #{e.message}")
  end

  private

  def close_with(reason)
    Rails.logger.info("[PollExternalPrJob] closing #{@job.slug}: #{reason}")
    if reason == "external_pr_merged"
      sha = @pr.respond_to?(:merge_commit_sha) ? @pr.merge_commit_sha : @pr[:merge_commit_sha]
      @job.update_column(:landed_sha, sha) if sha.present?
    end
    JobClosure.request!(@job, reason)
  end

  # ----- upstream PR review state ---------------------------------------
  # Mirrors PollPullRequestJob#react_to_pr_reviews / #react_to_review_state
  # / #react_to_pr_reviews_single for external_pr Jobs, which never have a
  # Syrus pr_number and so are invisible to PollPullRequestJob's own guard.

  def react_to_pr_reviews
    reviews = @client.pr_reviews(@slug, @job.external_pr_number)
    react_to_review_state(reviews)
    return if @job.reload.closed?

    approvals = reviews.select { |review| review.state == "APPROVED" }
    return if approvals.empty?

    react_to_pr_reviews_single(approvals)
  end

  def react_to_review_state(reviews)
    if changes_requested?(reviews)
      return if ExternalPrReviewRecovery.call(job: @job, pr: @pr, client: @client, reviews: reviews)

      @job.set_needs_attention!(reason: "upstream_pr_changes_requested")
      # A bot author never answers the review: Syrus repairs, refreshes, or
      # closes instead of waiting (human authors keep the wait).
      outcome = ExternalPrBotPolicy.call(
        job: @job, pr: @pr, client: @client,
        changes_requested: latest_per_reviewer(reviews).select { |review| review.state == "CHANGES_REQUESTED" }
      )
      Rails.logger.info("[PollExternalPrJob] #{@job.slug}: bot PR policy #{outcome}") unless outcome == :not_applicable
    elsif @job.needs_attention_reason == "upstream_pr_changes_requested"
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

  def react_to_pr_reviews_single(approvals)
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

  # ----- comment ingestion -----------------------------------------------
  # Attribution + actionable classification via the same PrCommentIngester
  # pipeline PollPullRequestJob uses for Syrus-authored PRs. For fork Jobs
  # (Syrus cannot push to the branch), qualifying feedback puts the Job
  # into the same waiting state as a formal CHANGES_REQUESTED review. For
  # same-repo Jobs (Syrus controls the head branch), qualifying feedback
  # dispatches a Workflows::ExternalPrFeedback fix-and-push workflow instead.

  def ingest_pr_comments
    cutoff = @job.last_seen_comment_at
    all_issue_comments = reject_syrus_bot_comments(@client.pr_issue_comments(@slug, @job.external_pr_number))
                         .reject { |comment| ExternalPrBotPolicy.bot_command?(comment.body) }
    all_review_comments = reject_syrus_bot_comments(@client.pr_review_comments(@slug, @job.external_pr_number))
    recorded = PrReviewComment.where(job: @job).pluck(:comment_kind, :github_comment_id).to_set
    issue_comments = comments_needing_ingestion(all_issue_comments, cutoff: cutoff, kind: "issue", recorded: recorded)
    review_comments = comments_needing_ingestion(all_review_comments, cutoff: cutoff, kind: "review", recorded: recorded)
    return if issue_comments.empty? && review_comments.empty?

    user = @job.owner_user || @job.user
    provider = @job.workflow_agent_provider

    issue_result = PrCommentIngester.call(
      job: @job, comments: issue_comments, pr_type: "external",
      comment_kind: "issue", user: user, agent_provider: provider
    )
    review_result = PrCommentIngester.call(
      job: @job, comments: review_comments, pr_type: "external",
      comment_kind: "review", user: user, agent_provider: provider
    )

    qualifying_records = react_to_qualifying_feedback(
      issue_result, review_result, all_comments: all_issue_comments + all_review_comments
    )

    advance_comment_watermark(issue_comments + review_comments, cutoff) unless unconsumed_feedback?(qualifying_records)
  end

  def comments_needing_ingestion(comments, cutoff:, kind:, recorded:)
    return comments if cutoff.nil?

    overlap_cutoff = cutoff - COMMENT_WATERMARK_OVERLAP
    comments.select do |comment|
      created_at = comment.created_at
      created_at.nil? || created_at >= overlap_cutoff || !recorded.include?([ kind, comment.id ])
    end
  end

  # `qualifying_records` (per PrCommentIngester#qualifies_for_workflow?)
  # already covers job_owner comments unconditionally, and member comments
  # when the repository's feedback_policy is "auto" — so a
  # qualifying record here is exactly the set the operator said should be
  # treated like a formal CHANGES_REQUESTED review, no distinction. External
  # comments aren't auto-acted on; they're surfaced to the job owner as a notification
  # instead of pausing landing. Fork Jobs get a waiting state (Syrus can't
  # push to someone else's fork); same-repo Jobs get the full
  # fix-and-push treatment via dispatch_fix_and_push!.
  def react_to_qualifying_feedback(issue_result, review_result, all_comments:)
    qualifying = issue_result.qualifying_records + review_result.qualifying_records
    non_qualifying = issue_result.non_qualifying_records + review_result.non_qualifying_records
    external_notify_records = non_qualifying.select { |record| record.actionable? && record.external? }

    return qualifying if qualifying.empty? && external_notify_records.empty?

    if qualifying.any?
      if @job.external_pr_fork?
        @job.set_needs_attention!(reason: "upstream_pr_changes_requested")
        unapprove_stale_approval!
      else
        dispatch_fix_and_push!(qualifying, all_comments)
      end
    end

    external_notify_records.each { |record| notify_external_feedback(record) }
    qualifying
  end

  def unapprove_stale_approval!
    @job.with_lock do
      @job.stop_landing! if @job.landing?
      @job.reload(lock: true)
      Job::ApprovalUnapprover.call(job: @job, user: @job.user) if @job.may_unapprove?
    end
  end

  # Same-repo external PR (job.external_pr_fork? == false): Syrus already
  # has push access to the branch (external_pr_ingest already pushes fixes
  # here), so qualifying feedback gets the same treatment as feedback on a
  # Syrus-authored PR — unapprove if approved, dispatch an agentic
  # fix-and-push workflow. Mirrors
  # PollPullRequestJob#enqueue_followup_run / #pending_followup?.
  def dispatch_fix_and_push!(qualifying_records, all_comments)
    workflow = nil
    @job.with_lock do
      @job.reload(lock: true)
      return if pending_external_pr_feedback?

      consumable_records = PrReviewComment.where(
        id: qualifying_records.map(&:id),
        qualified_for_workflow: true,
        handling_workflow_id: nil
      ).lock.to_a
      return if consumable_records.empty?

      @job.stop_landing! if @job.landing?
      @job.reload(lock: true)
      Job::ApprovalUnapprover.call(job: @job, user: @job.user) if @job.may_unapprove?

      iteration = @job.workflows.where(trigger_kind: Workflow::TriggerKind.feedback_values).count + 1
      source_handle = consumable_records.first&.github_handle
      artifacts = {
        "pr_comments" => all_comments.map { |c| serialize_comment(c) },
        "feedback_cutoff" => @job.last_seen_comment_at&.iso8601,
        "pr_feedback_iteration" => iteration,
        "pr_feedback_auto" => true,
        "pr_feedback_source_handle" => source_handle,
        "pr_review_comment_ids" => consumable_records.map(&:id)
      }
      workflow = WorkUnits::Launcher.instantiate(
        kind: "external_pr_feedback",
        job: @job,
        artifacts: artifacts,
        agent_provider: @job.workflow_agent_provider
      )
      consumable_records.each do |record|
        record.mark_handling_started!(workflow: workflow, by: "auto_poll")
      end
    end
    WorkUnits::Launcher.start!(workflow)
  rescue WorkUnits::Launcher::LockConflict => e
    Rails.logger.info("[PollExternalPrJob] #{@job.slug}: external_pr_feedback already locked by WorkUnit ##{e.work_unit.id}")
  end

  def pending_external_pr_feedback?
    WorkUnits::Ownership.active_for_job_kind?(@job, Workflow::TriggerKind.feedback_values)
  end

  def unconsumed_feedback?(qualifying_records)
    return false if @job.external_pr_fork? || qualifying_records.empty?

    PrReviewComment.where(id: qualifying_records.map(&:id), handling_workflow_id: nil).exists?
  end

  def notify_external_feedback(record)
    recipient = @job.owner_user || @job.user
    from = record.github_handle.present? ? "@#{record.github_handle}" : "an external contributor"
    body = "New feedback on #{@job.slug}'s external PR ##{@job.external_pr_number} from #{from}: " \
           "#{record.body.to_s.truncate(160)}"

    NotificationService.create_for(
      user: recipient,
      kind: "external_pr_feedback",
      job: @job,
      pr_url: App::Presentation.external_pr_url(@job),
      body: body
    )
  rescue => e
    Rails.logger.warn("[PollExternalPrJob] #{@job.slug}: could not send external_pr_feedback notification — #{e.message}")
  end

  def advance_comment_watermark(comments, cutoff)
    latest = comments.map(&:created_at).compact.max
    @job.update!(last_seen_comment_at: latest) if latest && (cutoff.nil? || latest > cutoff)
  end
end
