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

  RETRY_KINDS = %w[ failed_step resume_failed_step retry_workflow preserved_merge_train retry_from_source rerun_graders switch_provider switch_provider_step deploy_fix fresh_session rebuild_train ].freeze

  WORKER_DIED_CLASSIFICATION = "worker_died"
  # The worker lacked a system dependency the step needs; the retry runs on
  # another worker (WorkerEnvironmentGap), so it never fails the Workflow.
  WORKER_ENVIRONMENT_MISSING_CLASSIFICATION = "worker_environment_missing"
  IN_PLACE_STEP_CLASSIFICATIONS = [
    WORKER_DIED_CLASSIFICATION, "git_transport_transient", WORKER_ENVIRONMENT_MISSING_CLASSIFICATION
  ].freeze
  MAX_ATTEMPTS = RepairLadder::DEFAULT_RETRIES
  MAX_WORKER_DIED_ATTEMPTS = RepairLadder::WORKER_DIED_RETRIES
  BACKOFFS = [ 5.minutes, 20.minutes, 1.hour ].freeze
  # Failures that are an external service being down: GitHub's API, the
  # agent provider, a package registry, artifact storage. Repeating
  # identically is what an outage looks like, so they are not counted toward
  # the identical-failure budget (Runs::RepeatedFailure); they are retried on
  # a time-based backoff while the outage is younger than
  # OUTAGE_RETRY_HORIZON, the horizon the old three-step ladder covered
  # (5m + 20m + 1h). The attempt cap only backstops the horizon: the backoffs
  # reach it first.
  OUTAGE_CLASSIFICATIONS = RepairLadder::OUTAGE_CODES
  OUTAGE_RETRY_HORIZON = 90.minutes
  OUTAGE_BACKOFFS = [ 5.minutes, 10.minutes, 20.minutes ].freeze
  MAX_OUTAGE_ATTEMPTS = RepairLadder::OUTAGE_RETRIES
  # How a skipped attempt settles with its ladder scope (RepairLadderCursor):
  #
  # * WAIT -- a condition outside the Job's control that is expected to clear
  #   (the Job went terminal, the attempt was superseded, the default provider
  #   changed, the branch was rewritten, the source step recovered). The rung is
  #   given back, but only RepairLadder::MAX_WAITS times per cursor: a permanent
  #   reason mistaken for a transient one used to be unbounded recursion (the
  #   attempt skipped, the budget not advanced, the planner planning another),
  #   ~460,000 attempts at two per second in one incident. After the bound a
  #   wait charges like any other skip.
  # * CHARGED -- everything else. A skip with no stated disposition is charged,
  #   so the safe answer is the default.
  #
  # The disposition is a column written where the skip happens, never read back
  # from the reason's text.
  CHARGED_DISPOSITION = "charged".freeze
  WAIT_DISPOSITION = "wait".freeze
  SKIP_DISPOSITIONS = [ CHARGED_DISPOSITION, WAIT_DISPOSITION ].freeze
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
  before_validation :default_skip_disposition
  after_create :advance_ladder_cursor!

  validates_agent_provider
  validates :failure_classification, presence: true
  validates :retry_kind, presence: true, inclusion: { in: RETRY_KINDS }
  validates :attempt_number, presence: true, numericality: { only_integer: true, greater_than: 0 }
  validates :scheduled_at, presence: true
  validates :skip_disposition, inclusion: { in: SKIP_DISPOSITIONS }, allow_nil: true

  # Attempts that spent a rung of their ladder scope: pending, performed, or
  # skipped with a charged disposition. WAITs gave their rung back. This is the
  # history a RepairLadderCursor is seeded from; the cursor is what the retry
  # paths read.
  scope :charged_for, ->(job:, agent_provider:, failure_classification:) {
    where(job: job, agent_provider: agent_provider, failure_classification: failure_classification)
      .where(skip_disposition: [ nil, CHARGED_DISPOSITION ])
  }

  # Not yet performed and not skipped — a retry that is still going to happen.
  scope :pending, -> { where(performed_at: nil, skipped_reason: nil) }
  scope :pending_in_schedule_order, -> { pending.order(:scheduled_at, :id) }
  scope :retry_workflow, -> { where(retry_kind: %w[retry_workflow switch_provider]) }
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
        skip = attempt.stale_pending_skip
        next unless skip

        attempt.skip_stale_pending!(skip.reason, reason_code: attempt.stale_pending_reason_code, disposition: skip.disposition)
        count += 1
      end

    count
  end

  Skip = Data.define(:reason, :disposition)

  # Why a pending attempt is no longer worth running, with how the skip settles.
  # Every reason here is a WAIT: the Job, its Workflow or its branch moved on,
  # which is not a failure of the retry.
  def stale_pending_skip
    wait = ->(reason) { Skip.new(reason: reason, disposition: WAIT_DISPOSITION) }
    return wait.call("job is terminal") if job&.state.in?(Job::TERMINAL_STATES)
    return wait.call("source workflow was already superseded by a successful workflow") if superseded_by_successful_workflow?
    if (newer = Workflows::AutoRetrySupersession.later_job_attempt_for(workflow))
      return wait.call("source workflow was already superseded by newer attempt Workflow ##{newer.id} (#{newer.state})")
    end
    return wait.call("source step already recovered") if run&.step&.state.in?(%w[succeeded skipped])
    return wait.call("source step superseded by a later loop iteration") if run&.step&.superseded_by_later_loop_iteration?
    # Only a same-attempt retry reuses the source Run's workspace; a fresh
    # Workflow starts from the current PR branch, so a moved branch is what
    # it recovers from, not a reason to skip it.
    return wait.call(BRANCH_REWRITTEN_SKIP_REASON) if same_attempt_retry? && branch_head_moved?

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
  def stale_pending_reason = stale_pending_skip&.reason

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

    skip!(ENQUEUE_FAILED_SKIP_REASON, reason_code: "enqueue_failed")
    WorkUnits::AutoRetryBackoff.clear!(self)
    Rails.logger.warn("[AutoRetryAttempt] ##{id}: AutoRetryJob was not enqueued; skipped the attempt")
    false
  end

  # Skips the attempt and settles its rung. A WAIT gives the rung back while
  # the scope's waits last; a wait past the bound, and every other skip,
  # stays charged.
  def skip!(reason, reason_code: nil, disposition: CHARGED_DISPOSITION)
    with_lock do
      disposition = settle_disposition(disposition)
      update!(skipped_reason: reason, skipped_reason_code: reason_code, skip_disposition: disposition)
    end
  end

  def skip_stale_pending!(reason, reason_code: nil, disposition: CHARGED_DISPOSITION)
    skip!(reason, reason_code: reason_code, disposition: disposition)
    WorkUnits::AutoRetryBackoff.clear!(self)
    request_reconciliation if reason == BRANCH_REWRITTEN_SKIP_REASON
  end

  private

  def settle_disposition(requested)
    return CHARGED_DISPOSITION unless requested.to_s == WAIT_DISPOSITION

    cursor = RepairLadderCursor.lock_for(job: job, agent_provider: agent_provider, problem_code: failure_classification)
    cursor.settle_wait!
  end

  def default_skip_disposition
    self.skip_disposition = CHARGED_DISPOSITION if skipped_reason.present? && skip_disposition.blank?
  end

  # Creating an attempt spends the next rung of its ladder scope, whichever
  # retry path created it.
  def advance_ladder_cursor!
    RepairLadderCursor.lock_for(
      job: job, agent_provider: agent_provider, problem_code: failure_classification, except_attempt_id: id
    ).advance!
  end

  # Compares the head the source run recorded for its workspace against the PR
  # head GitHub reported at the latest mergeability check. Only trusted when
  # that check happened after the source run finished; otherwise the two SHAs
  # are simply from different moments and a difference proves nothing.
  def branch_head_moved?
    self.class.branch_rewritten_since?(job, run)
  end

  def same_attempt_retry?
    WorkUnits::AutoRetryBackoff.same_attempt?(retry_kind)
  end

  def request_reconciliation
    WorkEngine::Reconciler.request(source: self.class.name, job: job, workflow: workflow)
  rescue StandardError => e
    Rails.logger.error("[AutoRetryAttempt] reconciliation request failed for #{job&.slug}: #{e.class}: #{e.message}")
  end

  def assign_retry_workflow_uniqueness_key
    self.retry_workflow_uniqueness_key = retry_kind.in?(%w[retry_workflow switch_provider]) && skipped_reason.blank? ? "retry_workflow" : nil
  end

  def superseded_by_successful_workflow?
    Workflows::ValidationSupersession.superseded_by_successful_workflow?(workflow)
  end
end
