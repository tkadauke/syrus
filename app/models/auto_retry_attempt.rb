class AutoRetryAttempt < ApplicationRecord
  include ValidatesAgentProvider

  # `preserved_merge_train` is a `failed_step` retry with one extra promise:
  # the merge-train failure handler decided to keep the assembled train and
  # its integration branch, so this attempt is what makes that decision real.
  # It is a distinct kind because preservation is granted for failures that
  # are deliberately *not* retryable -- a lost landing lock, a base that moved,
  # no capable worker -- and the generic retryability guards would otherwise
  # skip exactly the attempts the train is now waiting on.
  PRESERVED_MERGE_TRAIN_RETRY_KIND = "preserved_merge_train".freeze

  RETRY_KINDS = %w[ failed_step resume_failed_step retry_workflow preserved_merge_train ].freeze

  WORKER_DIED_CLASSIFICATION = "worker_died"
  # The worker lacked a system dependency the step needs; the retry runs on
  # another worker (WorkerEnvironmentGap), so it never fails the Workflow.
  WORKER_ENVIRONMENT_MISSING_CLASSIFICATION = "worker_environment_missing"
  IN_PLACE_STEP_CLASSIFICATIONS = [
    WORKER_DIED_CLASSIFICATION, "git_transport_transient", WORKER_ENVIRONMENT_MISSING_CLASSIFICATION
  ].freeze
  MAX_ATTEMPTS = 3
  MAX_WORKER_DIED_ATTEMPTS = 20
  BACKOFFS = [ 5.minutes, 20.minutes, 1.hour ].freeze
  # Failures that are an external service being down: GitHub's API, the
  # agent provider, a package registry. Repeating identically is what an
  # outage looks like, so they are not counted toward the identical-failure
  # budget (Runs::RepeatedFailure); they are retried on a time-based
  # backoff while the outage is younger than OUTAGE_RETRY_HORIZON, the
  # horizon the old three-step ladder covered (5m + 20m + 1h). The attempt
  # cap only backstops the horizon: the backoffs reach it first.
  OUTAGE_CLASSIFICATIONS = %w[github_api_transient provider_transient prepare_network_transient].freeze
  OUTAGE_RETRY_HORIZON = 90.minutes
  OUTAGE_BACKOFFS = [ 5.minutes, 10.minutes, 20.minutes ].freeze
  MAX_OUTAGE_ATTEMPTS = 8
  # Reasons a skipped attempt should NOT consume the retry budget: each names a
  # condition outside the Job's control that is expected to clear, so charging
  # the Job for it would spend its retries on the weather.
  #
  # Every entry must therefore describe something *transient*. A permanent
  # reason listed here is unbounded recursion: the attempt is skipped, the
  # budget does not advance, the planner sees budget available and plans
  # another. "failure classification changed" used to be here, and
  # `AutoRetryJob#skip_if_failure_no_longer_retryable` wrote a message with that
  # prefix whenever the fresh classification was non-retryable -- whether or not
  # anything had changed. Runs 121870/121914 produced ~460,000 attempts at two
  # per second before anyone noticed. That skip now writes
  # NOT_RETRYABLE_SKIP_PREFIX, which is deliberately absent from this list.
  BUDGET_EXEMPT_SKIPPED_REASON_CODES = %w[
    agent_unavailable claude_degraded codex_degraded job_terminal
    source_workflow_superseded failure_classification_changed
    default_provider_changed branch_divergence_recovered branch_rewritten
  ].freeze

  # The job's branch head moved after the source run recorded its workspace
  # head (e.g. a stack rebase force-pushed it). The workspace is stale, but the
  # pushed branch may already be correct, so the skip hands the job to the
  # reconciler for re-evaluation rather than dropping the work.
  BRANCH_REWRITTEN_SKIP_REASON = "job branch was rewritten since the source run recorded its workspace".freeze

  # A failure that is simply not retryable. Counts against the budget, so a
  # planner that keeps proposing retries runs out instead of spinning.
  NOT_RETRYABLE_SKIP_PREFIX = "failure is not retryable".freeze

  # Bounded categories for `skipped_reason`, safe to use as a metric tag (see
  # Syrus::Metrics::TagAllowlist) -- the raw string routinely carries
  # per-attempt interpolation (a classification name, a provider, another
  # attempt's schedule time) that would make it an unbounded label if used
  # directly. Built from the exact same prefixes that decide budget
  # exemption, so `syrus_auto_retry_attempts_total{skip_reason}` is a direct
  # instrument for BUDGET_EXEMPT_SKIPPED_REASON_PREFIXES staying correct: a
  # permanent condition wrongly added to that list shows up here as a
  # specific, spiking category instead of disappearing into "other".
  # `skipped_reason_code` -> a small, bounded category for metrics/reporting.
  # `nil` (not skipped -- still pending, or already performed) categorizes as
  # "none".
  def self.skip_reason_category(skipped_reason_code)
    return "none" if skipped_reason_code.blank?
    return skipped_reason_code if BUDGET_EXEMPT_SKIPPED_REASON_CODES.include?(skipped_reason_code)
    return "not_retryable" if skipped_reason_code == "not_retryable"

    "other"
  end

  belongs_to :job
  belongs_to :workflow
  belongs_to :run, optional: true

  before_validation :assign_retry_workflow_uniqueness_key

  validates_agent_provider
  validates :failure_classification, presence: true
  validates :retry_kind, presence: true, inclusion: { in: RETRY_KINDS }
  validates :attempt_number, presence: true, numericality: { only_integer: true, greater_than: 0 }
  validates :scheduled_at, presence: true

  # Skips that say the source Run's failure stopped mattering: its Step
  # recovered, or a later loop iteration replaced it. They never ran, and
  # nothing about them says the *next* failure is a repeat. They still count
  # toward retrying their own source Run -- that is what stops the planner
  # re-planning a retry for a superseded Run forever -- but not toward a
  # different Run's.
  #
  # Counting them Job-wide let a stale failure spend a new one's budget: a
  # superseded grader timeout was re-planned and skipped three times within
  # half an hour, which exhausted the Job's `timeout` budget, and a later
  # transient failure in the operator's retry was left for operator review
  # with no attempt ever made.
  SOURCE_RUN_MOOT_SKIPPED_REASON_CODES = [
    "source_step_superseded",
    "source_step_recovered"
  ].freeze

  # `run:` is the Run the budget is being spent for; omitted, every
  # non-exempt attempt counts, as before.
  scope :budget_scope_for, ->(job:, agent_provider:, failure_classification:, run: nil) {
    scope = where(
      job: job,
      agent_provider: agent_provider,
      failure_classification: failure_classification
    )
    counted_skips = scope.where.not(skipped_reason: nil).where(skipped_reason_code: nil)
      .or(scope.where.not(skipped_reason: nil).where.not(skipped_reason_code: BUDGET_EXEMPT_SKIPPED_REASON_CODES))
    scope = scope.where(skipped_reason: nil).or(counted_skips)
    next scope unless run

    scope.where(
      "skipped_reason IS NULL OR run_id = ? OR skipped_reason_code NOT IN (?) OR skipped_reason_code IS NULL",
      run.id, SOURCE_RUN_MOOT_SKIPPED_REASON_CODES
    )
  }

  # Not yet performed and not skipped — a retry that is still going to happen.
  scope :pending, -> { where(performed_at: nil, skipped_reason: nil) }
  scope :pending_in_schedule_order, -> { pending.order(:scheduled_at, :id) }
  scope :retry_workflow, -> { where(retry_kind: "retry_workflow") }
  scope :unskipped, -> { where(skipped_reason: nil) }

  def self.retry_workflow_scheduled_for?(workflow, lock: false)
    scope = where(workflow: workflow).retry_workflow.unskipped
    (lock ? scope.lock : scope).exists?
  end

  # A failed Run whose in-place step retry is still to come leaves its Step
  # running on purpose (Runs::LifecyclePropagation#scheduled_in_place_step_retry?).
  # Every in-place classification counts, not only worker_died: finishing the
  # Step from the failed Run throws the retry away.
  # Any active Step of the Workflow held that way. The Step's projected state
  # follows its failed Run, so a Workflow whose remaining work is only such a
  # hold looks as if nothing were left.
  def self.pending_in_place_step_retry_in?(workflow)
    return false unless workflow

    pending_in_place_step_retry_among?(Run.where(step_id: workflow.steps.active.select(:id)))
  end

  def self.pending_in_place_step_retry_for?(step)
    return false unless step

    pending_in_place_step_retry_among?(step.runs)
  end

  # The in-place retry is scheduled from the Step kind's recovery
  # declaration, so the hold must recognize every classification that
  # declaration retries in place, not only a fixed list: a grader whose
  # worker died under resource pressure was retried in place, then failed by
  # the reconciler before the retry fired.
  def self.pending_in_place_step_retry_among?(runs)
    pending.where(run_id: runs.select(:id), retry_kind: "failed_step")
      .includes(run: :step).any? do |attempt|
        in_place_step_classification?(attempt.failure_classification, attempt.run&.step&.kind)
      end
  end

  def self.in_place_step_classification?(classification, step_kind)
    return true if classification.in?(IN_PLACE_STEP_CLASSIFICATIONS)
    return false if step_kind.blank?

    declaration = Step::Kind.recovery_handler_for(step_kind).recovery_for(classification)
    !declaration.equal?(Steps::Base::UNDECLARED) && declaration.in_place?
  rescue ArgumentError, KeyError
    false
  end

  def self.retry_budget_limit_for(classification)
    return MAX_WORKER_DIED_ATTEMPTS if classification == WORKER_DIED_CLASSIFICATION
    return MAX_OUTAGE_ATTEMPTS if outage_classification?(classification)

    MAX_ATTEMPTS
  end

  def self.outage_classification?(classification)
    classification.to_s.in?(OUTAGE_CLASSIFICATIONS)
  end

  # The wait before attempt `attempt_number`: an outage is retried on its
  # own shorter, capped backoff (the horizon, not the count, ends it).
  def self.backoff_for(classification, attempt_number)
    backoffs = outage_classification?(classification) ? OUTAGE_BACKOFFS : BACKOFFS
    backoffs[attempt_number.to_i - 1] || backoffs.last
  end

  # Shared with the reconciler's retry planner: a retry from a Run whose
  # workspace the PR branch has moved past is skipped here as budget-exempt,
  # so planning one anyway repeats forever (formal/SyrusModel/Agreement.lean).
  def self.branch_rewritten_since?(job, run)
    return false unless job && run
    return false if run.finished_at.blank? || job.mergeability_checked_at.blank?
    return false if job.mergeability_checked_at <= run.finished_at

    sha_moved?(run.head_sha, job.mergeability_head_sha) ||
      sha_moved?(run.base_sha, job.mergeability_base_sha)
  end

  def self.sha_moved?(recorded, current)
    recorded.present? && current.present? && recorded != current
  end
  private_class_method :sha_moved?

  def self.prune_stale_pending!(limit: 1_000)
    count = 0

    pending_in_schedule_order
      .includes(:job, :workflow)
      .limit(limit)
      .each do |attempt|
        reason = attempt.stale_pending_reason
        next unless reason

        attempt.skip_stale_pending!(reason, reason_code: attempt.stale_pending_reason_code)
        count += 1
      end

    count
  end

  def stale_pending_reason
    return "job is terminal" if job&.state.in?(Job::TERMINAL_STATES)
    return "source workflow was already superseded by a successful workflow" if superseded_by_successful_workflow?
    if (newer = Workflows::AutoRetrySupersession.later_job_attempt_for(workflow))
      return "source workflow was already superseded by newer attempt Workflow ##{newer.id} (#{newer.state})"
    end
    return "source step already recovered" if run&.step&.state.in?(%w[succeeded skipped])
    return "source step superseded by a later loop iteration" if run&.step&.superseded_by_later_loop_iteration?
    # Only a same-attempt retry reuses the source Run's workspace; a fresh
    # Workflow starts from the current PR branch, so a moved branch is what
    # it recovers from, not a reason to skip it.
    return BRANCH_REWRITTEN_SKIP_REASON if same_attempt_retry? && branch_head_moved?

    nil
  end

  def stale_pending_reason_code
    return "job_terminal" if job&.state.in?(Job::TERMINAL_STATES)
    return "source_workflow_superseded" if superseded_by_successful_workflow? || Workflows::AutoRetrySupersession.later_job_attempt_for(workflow)
    return "source_step_recovered" if run&.step&.state.in?(%w[succeeded skipped])
    return "source_step_superseded" if run&.step&.superseded_by_later_loop_iteration?
    return "branch_rewritten" if same_attempt_retry? && branch_head_moved?

    nil
  end

  ENQUEUE_FAILED_SKIP_REASON = "auto-retry job could not be enqueued".freeze

  # Enqueues the AutoRetryJob that drives this attempt. Every enqueue goes
  # through here. perform_later answers false, without raising, when the queue
  # refuses the job, and a pending attempt nothing will run blocks every later
  # retry of its Workflow ("retry already pending") with nothing left to
  # unblock it (F171). An enqueue the queue did not accept skips the attempt,
  # which frees the slot for the reconciler's next plan.
  def enqueue_retry_job!(wait_until: scheduled_at)
    enqueued = AutoRetryJob.set(wait_until: wait_until, priority: job&.solid_queue_priority).perform_later(id)
    return true if enqueued

    update!(skipped_reason: ENQUEUE_FAILED_SKIP_REASON)
    WorkUnits::AutoRetryBackoff.clear!(self)
    Rails.logger.warn("[AutoRetryAttempt] ##{id}: AutoRetryJob was not enqueued; skipped the attempt")
    false
  end

  def skip_stale_pending!(reason, reason_code: nil)
    update!(skipped_reason: reason, skipped_reason_code: reason_code)
    WorkUnits::AutoRetryBackoff.clear!(self)
    request_reconciliation if reason == BRANCH_REWRITTEN_SKIP_REASON
  end

  private

  # Compares the head the source run recorded for its workspace against the PR
  # head GitHub reported at the latest mergeability check. Only trusted when
  # that check happened after the source run finished; otherwise the two SHAs
  # are simply from different moments and a difference proves nothing.
  def branch_head_moved?
    self.class.branch_rewritten_since?(job, run)
  end

  def same_attempt_retry?
    retry_kind.in?(WorkUnits::AutoRetryBackoff::SAME_ATTEMPT_RETRY_KINDS)
  end

  def request_reconciliation
    WorkEngine::Reconciler.request(source: self.class.name, job: job, workflow: workflow)
  rescue StandardError => e
    Rails.logger.error("[AutoRetryAttempt] reconciliation request failed for #{job&.slug}: #{e.class}: #{e.message}")
  end

  def assign_retry_workflow_uniqueness_key
    self.retry_workflow_uniqueness_key = retry_kind == "retry_workflow" && skipped_reason.blank? ? "retry_workflow" : nil
  end

  def superseded_by_successful_workflow?
    Workflows::ValidationSupersession.superseded_by_successful_workflow?(workflow)
  end
end
