module MaintenanceTasks
  module Definitions
    # Clears the backlog left from before closing a Job cleaned up after it:
    # Jobs closed as cancelled, replaced, declined, or gave up whose Syrus PR
    # is still open on GitHub or whose Syrus branch was never deleted. Each
    # Job goes through AbandonedJobCleanup, the same service every new
    # abandoning close runs, which records its outcome on the closing
    # StateTransition; a recorded outcome marks the Job examined, so the task
    # converges even where GitHub refuses or a branch is still protected.
    class AbandonedJobPullRequestCleanup < Base
      key "abandoned_job_pull_request_cleanup"
      title "Close PRs of abandoned Jobs"
      summary "Closes open Syrus PRs and deletes Syrus branches of Jobs closed without delivering their work."
      category "repair"
      recurrence "one_off"
      required_role "admin"
      concurrency_key "abandoned_job_pull_request_cleanup"
      batch_size 25
      pause_between_batches 1
      max_parallelism 1

      step "clean_up", "Close PRs and delete branches", "Walks abandoned closed Jobs in primary-key windows and closes their open Syrus PRs and branches."

      def estimate_total_units = scope.count
      def pending_reason = "#{estimate_total_units} abandoned closed Job(s) may still have an open Syrus PR or branch."

      def perform_batch(task)
        task.current_step_key = "clean_up"
        task.current_step_title = "Close PRs and delete branches"
        after_id = task.checkpoint.to_h["after_id"].to_i
        jobs = scope.where("jobs.id > ?", after_id).includes(:repository, :user).order(:id).limit(batch_size).to_a
        outcomes = jobs.map { |job| AbandonedJobCleanup.call(job:) }.compact
        task.checkpoint = task.checkpoint.to_h.merge("after_id" => jobs.last&.id || after_id)

        closed = outcomes.count { |outcome| outcome.dig("pull_request", "status") == "closed" }
        deleted = outcomes.count { |outcome| outcome.dig("branch", "status") == "deleted" }
        failed = outcomes.count { |outcome| outcome.values_at("pull_request", "branch").any? { |part| part["status"] == "failed" } }
        # GitHub failures are recorded per Job and are best-effort, like the
        # cleanup on a live close; they do not fail the task.
        Result.new(done: jobs.length < batch_size, processed: jobs.length, failed:, non_blocking_failures: true,
                   message: "Checked #{jobs.length} Job(s); closed #{closed} PR(s), deleted #{deleted} branch(es), #{failed} failed.",
                   level: failed.positive? ? "warning" : "info")
      end

      private

      # Mirrors AbandonedJobCleanup.applicable? in SQL.
      def scope
        Job.closed_threads
          .where(closure_reason: abandoning_reasons)
          .where.not(kind: "external_pr")
          .where("jobs.target_repository_id IS NULL OR jobs.target_repository_id = jobs.repository_id")
          .where("jobs.pr_repository_id IS NULL OR jobs.pr_repository_id = jobs.repository_id")
          .where("jobs.pr_number IS NOT NULL OR (jobs.branch_name IS NOT NULL AND jobs.branch_deleted_at IS NULL)")
          .where.not(id: examined_job_ids)
      end

      # Stored legacy names that normalize to an abandoning reason count too.
      def abandoning_reasons
        legacy = Job::ClosureReason::LEGACY_ALIASES.select { |_, canonical| Job::ClosureReason.abandoning?(canonical) }.keys
        Job::ClosureReason.abandoning_values + legacy
      end

      def examined_job_ids
        StateTransition.where(subject_type: Job.polymorphic_name, to_state: "closed")
          .where("JSON_EXTRACT(metadata, '$.#{AbandonedJobCleanup::OUTCOME_KEY}') IS NOT NULL")
          .select(:subject_id)
      end
    end
  end
end
