class LandingFailureHandler
  def self.call(...) = new(...).call

  def initialize(job:, reason:, run: nil, problem: nil, code: nil)
    @job = job
    @reason = reason.to_s.presence || "auto_merge workflow failed"
    @run = run
    @problem = problem
    @explicit_code = code && LandingFailureCode.fetch(code.respond_to?(:code) ? code.code : code)
  end

  def call
    return unless job&.landing?

    job.landing_failure_reason = reason.truncate(500)
    job.landing_failure_code = failure_code.code
    if failure_code.pause_landing?
      pause_landing!
      job.defer_landing! if job.may_defer_landing?
    elsif runaway_retry_refused?
      log_runaway_stop!
      job.fail_landing! if job.may_fail_landing?
    elsif failure_code.defer_landing?
      log_deferral!
      job.defer_landing! if job.may_defer_landing?
    else
      job.fail_landing! if job.may_fail_landing?
    end
    job.save! if job.changed?
  end

  private

  attr_reader :job, :reason, :run

  # What the failing step said the problem was, when it said anything.
  #
  # This used to be inferred by matching `reason` against two anchored
  # patterns, which failed in both directions: RunJob prefixes the reason with
  # the exception class (so `\A` never matched), and steps raise nine other
  # "rebuild required" messages the patterns did not list. The step now
  # declares a Problem and it is read here; the patterns stay only as a
  # fallback for reasons that never came from a step at all.
  def problem
    return @problem if @problem || @problem_resolved

    @problem_resolved = true
    # Queried directly, not through associations: CaptureRunDiagnostic and
    # RunFailureClassifier can create rows after the Run object was loaded,
    # leaving cached associations stale on the very Run we are asked about.
    code = if run
      RunDiagnostic.where(run_id: run.id).pick(:problem_code).presence ||
        RunFailureClassification.where(run_id: run.id).pick(:classification)
    end
    @problem = Problem.resolve(code) if code.present?
  end

  def problem_code = problem&.code

  # The outcome comes from the structured signal only: an explicit code, else
  # the declared Problem. With neither, the failure is the change's own.
  def failure_code
    @failure_code ||= @explicit_code ||
      LandingFailureCode.from_problem(problem) ||
      LandingFailureCode.fetch(LandingFailureCode::ATTRIBUTABLE_FAILURE)
  end

  # A transient deferral keeps the approval and the landing queue launches
  # the landing again, with no budget of its own: the Job's runaway limits
  # (Job#enforce_workflow_runaway_limits!) are the only bound, and they stop
  # counting once runaway protection is set. So a Job an operator approved
  # while it was runaway-protected relaunched a deterministically failing
  # landing (a prepare that could not build, read as transient) every few
  # minutes for hours. Runaway protection means automatic retries wait for an
  # operator; here that is the approval, so the landing fails back to
  # :implemented instead (formal/SyrusModel/RetryTermination.lean).
  def runaway_retry_refused?
    failure_code.code == LandingFailureCode::TRANSIENT_BLOCKER && job.runaway_protected?
  end

  def log_runaway_stop!
    log_run = run || job.current_run
    return unless log_run

    JobLog.append!(
      run: log_run,
      kind: "system",
      chunk: "landing_queue: landing failed after a transient failure and was not deferred because runaway protection " \
        "(#{job.runaway_protection}) is active; re-approve to try again (#{reason.truncate(180)})"
    )
  rescue StandardError => e
    Rails.logger.warn("[LandingFailureHandler] failed to log runaway landing stop for #{job.slug}: #{e.class}: #{e.message}")
  end

  # Whether a landing failure code (a stored `failure_code` /
  # `landing_failure_code`, or a LandingFailureCode) means the merge train must
  # be rebuilt. Takes the code, never the reason text.
  def self.stale_merge_train_base?(code)
    code = code.code if code.respond_to?(:code)
    LandingFailureCode.resolve(code)&.merge_train_rebuild_required? || false
  end

  # After the surrounding transaction commits: the User ranks above the
  # Epic and Job in the row-lock order (NY40), and a Workflow failure reaches
  # here holding its Job, Workflow and Steps. Outside a transaction this runs
  # at once.
  def pause_landing!
    ActiveRecord.after_all_transactions_commit do
      user = job.user.reload
      unless user.landing_paused?
        user.update!(landing_paused: true)
        log_pause!
      end
    end
  end

  def log_pause!
    log_run = run || job.current_run
    return unless log_run

    JobLog.append!(
      run: log_run,
      kind: "system",
      chunk: "landing_queue: paused landing because auto-merge hit an infrastructure blocker; resume landing after clearing it (#{reason.truncate(180)})"
    )
  rescue StandardError => e
    Rails.logger.warn("[LandingFailureHandler] failed to log landing pause for #{job.slug}: #{e.class}: #{e.message}")
  end

  def log_deferral!
    log_run = run || job.current_run
    return unless log_run

    message = if failure_code.landing_start_blocker?
      "landing_queue: deferred landing because the landing workflow could not start yet (#{reason.truncate(180)})"
    elsif failure_code.code == LandingFailureCode::TRANSIENT_BLOCKER
      "landing_queue: deferred landing after a transient failure; the Job keeps its approval and the queue will try again (#{reason.truncate(180)})"
    elsif failure_code.merge_train_rebuild_required?
      "landing_queue: deferred landing because the merge-train validation is stale or incomplete; Syrus will rebuild the train"
    elsif failure_code.capability_hold?
      "landing_queue: deferred landing because no live worker can run a landing step; the Job keeps its approval and waits for a capable worker (#{reason.truncate(180)})"
    else
      "landing_queue: deferred landing because the rebase cap was reached; run a manual rebase or wait for the PR head/base to change before retrying"
    end

    JobLog.append!(
      run: log_run,
      kind: "system",
      chunk: message
    )
  rescue StandardError => e
    Rails.logger.warn("[LandingFailureHandler] failed to log landing deferral for #{job.slug}: #{e.class}: #{e.message}")
  end
end
