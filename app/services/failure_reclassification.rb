# A repair-owned, typed re-classification of a failed Run: an operator (or an
# agent acting for one) says the recorded verdict was wrong -- the manual
# false-usage-limit repair -- and names the code it should have been.
#
# The verdict is written as a repair's (RunFailureClassification.repair_inputs),
# so RunFailureClassifier.persist! never re-derives over it, and everything
# that read the old verdict is then re-evaluated from the new Problem rather
# than from text: the retry (through the reconciler), the Job's
# `landing_failure_code`, and the landing pause or deferral the old code caused.
class FailureReclassification
  DECLARED_BY = "repair_reclassify_failure".freeze

  class Invalid < ArgumentError; end

  def self.call(...) = new(...).call

  def initialize(classification:, code:, reason:, user:)
    @classification = classification
    @code = code.to_s
    @reason = reason.to_s.strip
    @user = user
  end

  def call
    raise Invalid, "reclassify_as is not a known failure code: #{code}" unless problem
    raise Invalid, "reason is required" if reason.blank?

    previous_code = classification.classification
    # The verdict and its ladder scope change together: a failure alias that
    # cannot be written leaves the old verdict, so a retry of the repair sees
    # the same previous code. The redrive runs after the commit.
    ActiveRecord::Base.transaction do
      write_verdict!(previous_code)
      continue_ladder_scope!(previous_code)
    end
    redrive!
    classification
  end

  private

  attr_reader :classification, :code, :reason, :user

  def run = classification.run

  def problem
    @problem ||= Problem.resolve(code, evidence: {}, provenance: :structured)
  end

  def write_verdict!(previous_code)
    classification.assign_attributes(
      classification: problem.code,
      retryable: problem.retryable?,
      confidence: 1.0,
      reason: "Reclassified by an operator repair: #{reason}".truncate(500),
      provenance: "structured",
      problem_evidence: { "reclassified_from" => previous_code, "reclassified_by_user_id" => user&.id }.compact,
      classifier_inputs: RunFailureClassification.repair_inputs(DECLARED_BY, "reclassified_from" => previous_code),
      classified_at: Time.current
    )
    classification.save!
  end

  # The failure keeps the ladder scope of the code it was reclassified from, so
  # the reclassification cannot restart the ladder
  # (formal/SyrusModel/RepairLadder.lean `per_problem_scope_bounded`).
  def continue_ladder_scope!(previous_code)
    job = run.job
    return unless job

    RepairLadderCursor.alias_scope!(
      job: job, agent_provider: run.agent_provider.presence || job.agent_provider, from: previous_code, to: problem.code
    )
  end

  def redrive!
    reevaluate_landing!
    # Retry is the reconciler's: it owns the budget, the provider circuit and
    # the work locks, and reads the verdict written above.
    WorkEngine::Reconciler.request(source: "reclassify_failure", job: run.job, workflow: run.workflow, run: run)
  end

  # The landing outcome is a function of the Problem (LandingFailureCode.from_problem),
  # so a verdict that changed means the stored code, and a pause or deferral the
  # old code caused, may no longer hold. The guards are read with the owner and
  # the Job row-locked (User before Job, the lock order), so a landing attempt
  # that starts or fails concurrently is never overwritten from a stale read
  # and a pause another Job still holds is never released
  # (formal/SyrusModel/LandingReclassification.lean).
  def reevaluate_landing!
    job = run.job
    workflow = run.workflow
    return unless job && workflow&.trigger_kind == "auto_merge"

    new_code = LandingFailureCode.from_problem(problem)
    return if new_code.nil?

    owner = job.user
    return rewrite_landing_code!(job, new_code, owner: nil) unless owner

    owner.with_lock { rewrite_landing_code!(job, new_code, owner: owner) }
  end

  def rewrite_landing_code!(job, new_code, owner:)
    job.with_lock do
      next if job.landing_failure_code.blank? || job.landing?
      next if new_code.code == job.landing_failure_code

      old_code = LandingFailureCode.resolve(job.landing_failure_code)
      job.update!(landing_failure_code: new_code.code)
      withdraw_deferral!(job, old_code, new_code)
      owner.update!(landing_paused: false) if releases_pause?(job, owner, old_code, new_code)
    end
  end

  # A deferred landing is an :approved Job that keeps its approval so the queue
  # picks it up again. If the old code deferred and the new one does not, the
  # verdict is the change's own failure: LandingFailureHandler would have failed
  # the landing (back to :implemented, approval cleared), so do the same rather
  # than let the queue launch another landing.
  def withdraw_deferral!(job, old_code, new_code)
    return unless job.approved? && old_code&.defer_landing? && !new_code.defer_landing?

    job.unapprove!
  end

  # The owner's pause is shared by all their Jobs, so this Job's old code is
  # only a reason to clear it when no other Job of the owner still holds a
  # pausing code: a pause another Job's failure set stays. Read inside the
  # owner lock; a Job that fails afterwards pauses again after this commit.
  def releases_pause?(job, owner, old_code, new_code)
    return false unless owner&.landing_paused? && old_code&.pause_landing? && !new_code.pause_landing?

    !Job.where(user_id: owner.id, landing_failure_code: LandingFailureCode.pausing_codes)
        .where.not(id: job.id).exists?
  end
end
