# Closes the open Syrus-authored PR of a Job that was closed without
# delivering its work (Job::ClosureReason.abandoning?: cancelled, replaced,
# declined, gave up) and deletes its Syrus branch. Without this, a cancelled
# Job's PR stayed open on GitHub forever, and the open PR kept the stale-branch
# reaper from ever deleting its branch.
#
# Best-effort and idempotent: the closure is already final, so every GitHub
# failure is recorded rather than raised, and running it again only finishes
# what is left. The outcome is recorded on the Job's closing StateTransition
# under OUTCOME_KEY.
#
# Never touches:
# - external_pr Jobs (CloseExternalPrJob owns those) or any PR whose head is
#   not this Job's own `syrus/*` branch in the Job's repository (fork PRs, PRs
#   someone else authored);
# - fork-review Jobs, whose branch may still back an upstream PR;
# - a PR another open Job still tracks;
# - a branch another open Job, stacked child, dependent, Workflow, merge
#   train, or open PR still needs (BranchCleanup::Reconciler decides).
class AbandonedJobCleanup
  OUTCOME_KEY = "abandoned_work_cleanup".freeze
  CLOSE_COMMENT = "Syrus closed this pull request because its Job was closed as `%{reason}` without landing it.".freeze

  def self.call(...) = new(...).call

  def self.applicable?(job)
    job.closed? && Job::ClosureReason.abandoning?(job.closure_reason) && !job.external_pr? &&
      !job.in_fork_review_mode? && !foreign_pr_repository?(job) &&
      (job.pr_number.present? || job.branch_name.present?)
  end

  def self.foreign_pr_repository?(job)
    job.pr_repository_id.present? && job.pr_repository_id != job.repository_id
  end

  # Whether this cleanup closed the Job's current PR (and so may have deleted
  # its branch). Reopening such a Job forgets the PR and branch (NY52): the
  # closed PR cannot be reopened once its branch is gone, and keeping its
  # number made the PR poller close the reopened Job again.
  def self.closed_pull_request?(job)
    return false if job.pr_number.blank?

    transition = StateTransition.for_subject(job).where(to_state: "closed").recent.first
    outcome = transition&.metadata.to_h[OUTCOME_KEY].to_h
    pull_request = outcome["pull_request"].to_h
    pull_request["status"] == "closed" && pull_request["number"].to_i == job.pr_number
  end

  def initialize(job:, now: Time.current)
    @job = job
    @now = now
  end

  # Returns the recorded outcome hash, or nil when the Job does not qualify.
  def call
    job.reload
    return unless self.class.applicable?(job)

    outcome = {
      "closure_reason" => job.closure_reason,
      "attempted_at" => @now.iso8601,
      "pull_request" => pull_request_outcome,
      "branch" => branch_outcome
    }
    record!(outcome)
    outcome
  end

  private

  attr_reader :job

  def pull_request_outcome
    return { "status" => "not_applicable" } if job.pr_number.blank?

    outcome = { "number" => job.pr_number }
    return outcome.merge("status" => "skipped", "reason" => "tracked by another open Job") if tracked_by_open_job?

    pr = client.pull_request(slug, job.pr_number, bypass_cache: true)
    return outcome.merge("status" => "already_merged") if pr.merged
    return outcome.merge("status" => "already_closed") if pr.state == "closed"
    if (reason = not_syrus_authored_reason(pr))
      return outcome.merge("status" => "skipped", "reason" => reason)
    end

    client.close_pull_request(slug, job.pr_number)
    outcome.merge("status" => "closed", "comment" => post_comment)
  rescue Octokit::NotFound
    outcome.merge("status" => "already_closed", "reason" => "pull request not found")
  rescue => e
    outcome.merge("status" => "failed", "error" => "#{e.class}: #{e.message}")
  end

  def not_syrus_authored_reason(pr)
    head_repo = pr.head&.repo&.full_name
    return "pull request head is on a fork" if head_repo.present? && !head_repo.casecmp?(slug)

    head_ref = pr.head&.ref.to_s
    "pull request head is not this Job's Syrus branch" unless head_ref.start_with?("syrus/") && head_ref == job.branch_name
  end

  # A replacement Job may have adopted the PR, or reuse the branch it heads.
  def tracked_by_open_job?
    open_jobs = Job.where(repository_id: job.repository_id).where.not(id: job.id).where.not(state: Job::TERMINAL_STATES)
    open_jobs.where("pr_number = :number OR external_pr_number = :number", number: job.pr_number).exists? ||
      (job.branch_name.present? && open_jobs.where(branch_name: job.branch_name).exists?)
  end

  def post_comment
    client.add_issue_comment(slug, job.pr_number, format(CLOSE_COMMENT, reason: job.closure_reason))
    "posted"
  rescue => e
    "failed: #{e.class}: #{e.message}"
  end

  def branch_outcome
    return { "status" => "not_applicable" } if job.branch_name.blank?

    result = BranchCleanup::JobBranch.call(job: job)
    { "name" => job.branch_name, "status" => result.status.to_s, "reason" => result.reason }
  rescue => e
    { "name" => job.branch_name, "status" => "failed", "error" => "#{e.class}: #{e.message}" }
  end

  # On the transition that closed the Job, next to its closure provenance; a
  # Job closed without one (old rows) gets a closed -> closed record.
  def record!(outcome)
    transition = StateTransition.for_subject(job).where(to_state: "closed").recent.first
    if transition
      transition.update!(metadata: transition.metadata.to_h.merge(OUTCOME_KEY => outcome))
    else
      StateTransition.create!(subject: job, from_state: "closed", to_state: "closed", source: "system",
                              event_name: OUTCOME_KEY, metadata: { OUTCOME_KEY => outcome })
    end
  rescue => e
    Rails.logger.warn("[AbandonedJobCleanup] #{job.slug}: could not record cleanup outcome: #{e.class}: #{e.message}")
  end

  def slug = job.repository.slug
  def client = @client ||= GithubClient.for(repository: job.repository, user: job.user)
end
