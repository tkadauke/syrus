module Workflows
  # Approved PR is ready to land.
  #
  #   mergeability_preflight → prepare → retry_until([generate →] grader_fanout → grader_collect, repair: landing_fix) → push → auto_merge
  #
  # The final gate starts with graders on the exact PR branch Syrus
  # is about to merge, after any final rebase. landing_fix only runs
  # after a failed grade. push publishes fixes from any repair
  # iteration, and auto_merge re-fetches PR state immediately before
  # calling GitHub's merge API.
  #
  # A landing always grades the tree it merges. When the base moved after the
  # grade and a trusted clean rebase onto it does not carry the grade
  # (LandingValidationCache's base rule), auto_merge fails with
  # landing_base_moved_regrade and the Try node inserts
  #
  #   retry_until(grader_fanout → grader_collect, repair: landing_fix) → push → auto_merge
  #
  # on the rebased head, nested up to BASE_MOVE_REGRADE_ATTEMPTS times like the
  # merge train's base-move recovery. The innermost auto_merge is plain: a base
  # that moves again there defers the landing, whose next attempt grades anew.
  class AutoMerge < Base
    BASE_MOVE_REGRADE_ATTEMPTS = 3

    def self.trigger_kind = "auto_merge"

    def self.queue_name = :merges

    def self.steps_for(job)
      generate = landing_generate?(job)
      chain = [
        "mergeability_preflight",
        "prepare",
        landing_grader_retry_loop(generate: generate),
        "push",
        auto_merge_with_base_move_regrade(generate: generate)
      ]
      without_skipped_prepare(job, chain)
    end

    def self.auto_merge_with_base_move_regrade(remaining_attempts: BASE_MOVE_REGRADE_ATTEMPTS, generate: false)
      return "auto_merge" if remaining_attempts <= 0

      Workflows::Try.new(:auto_merge).on_failure(
        Steps::AutoMergeControl::BaseMovedRegrade::FAILURE_CODE,
        [
          landing_grader_retry_loop(generate: generate),
          :push,
          auto_merge_with_base_move_regrade(remaining_attempts: remaining_attempts - 1, generate: generate)
        ]
      )
    end

    # Structured landing failure code recorded when a landing is failed before
    # any Run exists (StepDispatcher.fail_unstartable_landing_workflow!).
    LANDING_FAILURE_CODE_ARTIFACT = "landing_failure_code".freeze

    def self.after_success(workflow)
      LandingQueueProcessor.try_land!
      DeployContinuousTrigger.after_landing!(workflow.job.repository)
    end

    def self.after_fail(workflow)
      job = workflow.job
      cleanup_unrepaired_workspace(workflow)
      LandingWorkJobState.ensure_landing!(job: job, workflow: workflow, reason: "auto_merge_failed") if job && !job.landing?
      return unless job&.landing?

      LandingFailureHandler.call(
        job: job, reason: failure_reason_for(workflow), run: latest_failed_run(workflow),
        code: workflow.artifact(LANDING_FAILURE_CODE_ARTIFACT).presence
      )
    end

    # Without this hook, a cancelled auto_merge workflow (e.g. the operator
    # clicking "Stop Landing") leaves the Job stuck in :landing forever --
    # unlike merge_train, whose after_cancel already reverts members via
    # MergeTrainFailureHandler. Mirrors after_fail's revert path; the
    # explicit ATTRIBUTABLE_FAILURE code is not a deferral, so it always
    # fail_landings (-> :implemented, approval cleared) rather than
    # silently re-queueing.
    def self.after_cancel(workflow)
      job = workflow.job
      cleanup_unrepaired_workspace(workflow)
      return unless job&.landing?

      LandingFailureHandler.call(job: job, reason: "operator stopped landing", code: LandingFailureCode::ATTRIBUTABLE_FAILURE)
    end

    def self.cleanup_unrepaired_workspace(workflow)
      return if workflow.steps.where(kind: "landing_fix", state: "succeeded").exists?

      WorkflowWorkspace.cleanup_for(workflow)
    end

    def self.failure_reason_for(workflow)
      explicit_reason = workflow.failure_reason.presence || workflow.artifact("failure_reason").presence
      return explicit_reason if explicit_reason

      run = latest_failed_run(workflow)
      diagnostic = run&.run_diagnostic
      return "#{diagnostic.error_class}: #{diagnostic.error_message}" if diagnostic
      return "agent_outcome=#{run.agent_outcome}" if run&.agent_outcome.present?

      "auto_merge workflow failed"
    end

    def self.latest_failed_run(workflow)
      workflow.runs.where(state: "failed").includes(:run_diagnostic).reorder(created_at: :desc).first
    end
  end
end
