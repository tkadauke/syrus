module Workflows
  # Land a whole Epic's children together as one atomic merge.
  #
  #   merge_train_assemble → merge_train_build → prepare → merge_train_reconcile →
  #     retry_until([generate →] grader_fanout → grader_collect, repair: landing_fix) →
  #     try(merge_train_land).on_failure("merge_train_base_moved",
  #       merge_train_rebase → merge_train_agent_rebase →
  #       retry_until(grader_fanout → grader_collect, repair: landing_fix) →
  #       try(merge_train_land_after_rebase) ...)
  #
  # assemble validates the train members; build rebases/merges them into a
  # single integration branch in topological order; prepare installs deps
  # before the reconcile agent runs, so it can run the integrated suite
  # without first installing gems and packages itself (it used to spend
  # minutes on `bundle install` while prepare, run after it, took seconds from
  # the cached layer). Graders still test the reconciled tree: their source is
  # snapshotted at grader_fanout, and a reconcile that changes a lockfile only
  # makes the prepared archive's fingerprint miss, so graders prepare afresh;
  # the grade & fix loop runs graders ONCE on the integrated tip (the exact
  # tree that will exist on base after the Epic merges) and lets the agent
  # commit focused landing fixes; land merges the integration branch into the
  # base in a single atomic merge and closes the child PRs. An unrepairable
  # integration fails the whole Epic attempt and lands nothing (Epic
  # consistency); repository-configured failure rungs may run before the train
  # is torn down. See docs/plans/landing-merge-train.md.
  #
  # When merge_train_land detects that the base branch moved (before or during
  # the merge API call), it raises BaseMoved with failure_code
  # "merge_train_base_moved". The Try node inserts merge_train_rebase (tries a
  # mechanical git-rebase of the integration branch onto the new base tip),
  # merge_train_agent_rebase (skipped when the mechanical rebase was clean; on
  # conflict, resolves the in-progress rebase), a fresh grader loop, and another
  # guarded land step. If the base keeps moving, the guarded land step repeats
  # the same recovery path up to a bounded budget.
  class MergeTrain < Base
    BASE_MOVE_RECOVERY_ATTEMPTS = 3

    def self.trigger_kind = "merge_train"

    def self.queue_name = :merges

    def self.steps_for(job)
      generate = landing_generate?(job)
      chain = [
        "merge_train_assemble",
        "merge_train_build",
        "prepare",
        "merge_train_reconcile",
        landing_grader_retry_loop_with_agent_rung(generate: generate),
        merge_train_land_with_rebase_recovery(generate: generate)
      ]
      without_skipped_prepare(job, chain)
    end

    def self.merge_train_land_with_rebase_recovery(step_kind = :merge_train_land, remaining_attempts: BASE_MOVE_RECOVERY_ATTEMPTS, generate: false)
      return step_kind if remaining_attempts <= 0

      Workflows::Try.new(step_kind).on_failure(
        Steps::MergeTrainLand::BaseMoved::FAILURE_CODE,
        [
          :merge_train_rebase,
          :merge_train_agent_rebase,
          landing_grader_retry_loop(generate: generate),
          merge_train_land_with_rebase_recovery(:merge_train_land_after_rebase, remaining_attempts: remaining_attempts - 1, generate: generate)
        ]
      )
    end

    def self.after_success(workflow)
      DeployContinuousTrigger.after_landing!(workflow.job.repository)
    end

    def self.after_fail(workflow)
      MergeTrainFailureHandler.call(workflow: workflow)
    end

    def self.after_cancel(workflow)
      MergeTrainFailureHandler.call(workflow: workflow, cancelled: true)
    end
  end
end
