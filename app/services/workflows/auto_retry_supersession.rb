module Workflows
  # Whether an auto-retry's source Workflow no longer needs retrying. One rule,
  # used by the reconciler's retry planning (before an attempt is scheduled),
  # AutoRetryJob (before launching the retry) and the reconciler's
  # stale_auto_retry_workflow classifier (after). When the two disagreed, a
  # retry passed the launch check, started, and was cancelled as stale moments
  # later -- leaving a requested WorkIntent the launcher materialized again.
  module AutoRetrySupersession
    module_function

    def superseded?(source)
      return false unless source

      source.succeeded? ||
        Workflows::ValidationSupersession.superseded_by_successful_workflow?(source) ||
        divergence_recovered_by_current_pr_branch?(source) ||
        superseded_by_later_job_attempt?(source)
    end

    def divergence_recovered_by_current_pr_branch?(source)
      recovery = source.artifact("branch_divergence_recovery")
      recovery.is_a?(Hash) && recovery["action"] == "superseded_by_current_pr_branch"
    end

    # A failed whole-Job attempt (a `retry`-kind Workflow) is replaced by any
    # newer whole-Job attempt launched after it finished, whatever became of
    # that newer one: it redid the source's work from the Job, and its own
    # failures are planned against it, not against the source.
    #
    # ValidationSupersession alone cannot see this. It keeps a failed repair
    # Workflow "still needing validation" until a *validating* Workflow
    # succeeds after it, and the attempt that finished the Job here was a
    # checkpoint resume (prepare, pr_open) of a newer retry whose graders had
    # passed. So the stale failure of the older retry stayed live: it was
    # planned again the moment the newer one succeeded, and the retry launched
    # re-implemented a Job that was already implemented.
    #
    # The only newer attempt that does not count is one still in flight that
    # was launched *for this source* -- that is the retry answering it, and
    # counting it would make every retry cancel itself as stale.
    def superseded_by_later_job_attempt?(source)
      later_job_attempt_for(source).present?
    end

    def later_job_attempt_for(source)
      return nil unless source&.job && source.failed?
      return nil unless job_attempt_trigger_kinds.include?(source.trigger_kind.to_s)

      cutoff = source.finished_at || source.created_at
      return nil unless cutoff

      source.job.workflows
        .reorder(nil)
        .select(:id, :state, :job_id, :trigger_kind, :created_at)
        .where(trigger_kind: job_attempt_trigger_kinds)
        .where.not(id: source.id)
        .where.not(state: "cancelled")
        .where("created_at > ? OR (created_at = ? AND id > ?)", cutoff, cutoff, source.id)
        .order(:id)
        .detect { |workflow| !in_flight_answer_to?(workflow, source) }
    end

    def in_flight_answer_to?(workflow, source)
      return false if workflow.succeeded? || workflow.failed?

      attempt_id = workflow.artifact("auto_retry_attempt_id")
      attempt_id.present? && AutoRetryAttempt.where(id: attempt_id, workflow_id: source.id).exists?
    end

    def job_attempt_trigger_kinds
      WorkDefinitions.workflow_trigger_kinds_for(WorkDefinitions.retry_workflow_attempt_kinds)
    end
  end
end
