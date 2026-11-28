class PollAllMergeStatesJob < ApplicationJob
  include SkipIfPending

  queue_as :polling

  # Fan-out for the unified rebase + auto-merge loop. Iterates every
  # Job that has a PR — Syrus-authored (pr_number) OR external
  # (external_pr_number, set by the preempted-Job ingest path) when
  # we control the head repo. Each enqueued PollMergeStateJob
  # decides per-PR whether to dispatch AutoMerge, Rebase, or wait.
  def perform
    return if AppSetting.polling_paused?

    jobs = GithubPollingBudget.take_pollable_jobs(
      pollable_jobs,
      kind: :merge_state,
      limit: GithubPollingBudget::MERGE_STATE_LIMIT
    )

    PollMergeStateJob.perform_later_missing_simple_args(
      jobs.filter_map do |job|
        next if job.repository.github_api_rate_limited_for?(user: job.user)

        [ job.id ]
      end
    )
  end

  private

  def pollable_jobs
    tracker_reasons = Job::ClosureReason.external_pr_tracker_values
    Job.joins(:repository)
       .merge(Repository.active)
       .where(<<~SQL.squish, closed: "closed", preempted: "preempted", tracker_reasons: tracker_reasons)
         (
           jobs.state != :closed
           AND (jobs.pr_number IS NOT NULL OR jobs.external_pr_number IS NOT NULL)
         )
         OR (
           jobs.state = :closed
           AND (jobs.closure_reason = :preempted OR jobs.closure_reason IN (:tracker_reasons))
           AND jobs.external_pr_number IS NOT NULL
         )
       SQL
  end
end
