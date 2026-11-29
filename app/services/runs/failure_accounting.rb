module Runs
  # Whether a failed Run counts toward its Workflow's run-failure limit
  # (Workflow#record_run_failure!, AppSetting.max_job_failures). RunJob asks
  # after the Run's failure has propagated, and the work-engine simulator asks
  # the same question so its scenarios fail Workflows exactly where
  # production does.
  class FailureAccounting
    # A failed grader is evidence for its collect Step, not a failed Workflow:
    # the collector decides whether the failure stands, and a main-repair
    # preflight collector re-runs infrastructure failures on a fresh checkout.
    # Counted toward max_job_failures, three failed graders in a 130-grader
    # preflight failed the Workflow while 120 graders were still queued, so the
    # collector -- and its infrastructure retries -- never ran.
    COLLECTOR_JUDGED_GRADER_KINDS = %w[ grader preflight_grader ].freeze
    # Inside a loop these kinds fail into the loop's own iteration budget.
    LOOP_CONTROLLED_KINDS = %w[ grade grader grader_collect ].freeze

    def self.counts?(run) = new(run).counts?
    def self.retry_scheduled?(run) = new(run).retry_scheduled?
    def self.loop_controlled?(step) = step&.loop_id.present? && LOOP_CONTROLLED_KINDS.include?(step.kind)
    def self.collector_judged?(step) = COLLECTOR_JUDGED_GRADER_KINDS.include?(step&.kind)

    def initialize(run)
      @run = run
    end

    def counts?
      return false unless run&.step

      !self.class.loop_controlled?(run.step) &&
        !self.class.collector_judged?(run.step) &&
        !retry_scheduled?
    end

    # The Run's failure already scheduled another attempt at its own Step, so
    # that retry is the next thing to happen and this failure is not the
    # Workflow's. Counting it failed the Workflow out from under the retry: a
    # Workflow one failure short of the limit reopened a retryable Step with a
    # fresh Run, then failed in the same second and cancelled that Run, leaving
    # a failed Workflow whose failing Step sat `queued` behind a Run that never
    # started. Each of these retries is bounded by its own budget
    # (AutoRetryAttempt for in-place retries,
    # StepDispatcher::INFRASTRUCTURE_STEP_RETRY_LIMIT and
    # Runs::RepeatedFailure for dispatcher reruns); when it is spent the Step
    # stays failed and the failure counts.
    def retry_scheduled?
      return false unless run

      in_place_retry_pending? || step_reopened_for_retry?
    end

    private

    attr_reader :run

    # Runs::LifecyclePropagation#scheduled_in_place_step_retry? left the Step
    # running and scheduled an AutoRetryAttempt for this Run.
    def in_place_retry_pending?
      AutoRetryAttempt.pending.where(run_id: run.id).exists?
    end

    # StepDispatcher#retry_step_after_infrastructure_failure! reopened the Step
    # and either queued a fresh Run on it or parked it behind a provider
    # backoff (StepDispatcher::RETRY_NOT_BEFORE_DETAIL). Read from the
    # database: the caller's Step was loaded before the dispatch reopened it.
    def step_reopened_for_retry?
      step = Step.find_by(id: run.step_id)
      return false unless step
      return false if step.workflow&.terminal?

      newer_active_run = step.runs.where("id > ?", run.id).where(state: Run::ACTIVE_STATES).exists?
      return true if newer_active_run && (step.queued? || step.running?)

      step.queued? && step.details.to_h[StepDispatcher::RETRY_NOT_BEFORE_DETAIL].present?
    end
  end
end
