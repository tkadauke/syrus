# The persisted rung cursor of one ladder scope: how many rungs of its
# RepairLadder a Job has used for one Problem on one provider, and how many
# WAITs it has been granted.
#
# The scope is (job, provider, Problem code). A retry from another Run or a
# reconciler restart finds the same row. A reclassification (FailureReclassification)
# records the new code as an alias of the scope it was reclassified from
# (`canonical_code`), so the failure continues that cursor instead of starting a
# fresh one, whatever the number of reclassifications (formal/SyrusModel/RepairLadder.lean
# `per_problem_scope_bounded`, `before_ladder_unbounded`). The rung index
# is read against the ladder of the code asked for, so a ladder shorter than
# the rungs already used has no automatic rung left.
#
# A failed attempt uses a rung: creating an AutoRetryAttempt advances the
# cursor. A WAIT -- a skip for a condition outside the Job's control that is
# expected to clear -- gives the rung back, but only MAX_WAITS times per
# cursor; after that a wait charges like any skip, so a permanent condition
# that was mistaken for a transient one is bounded (`ladder_terminates`).
class RepairLadderCursor < ApplicationRecord
  belongs_to :job

  validates :agent_provider, :problem_code, presence: true
  # The code the cursor was asked for; the ladder is that code's.
  attr_writer :effective_code

  validates :rung_index, :waits_used, numericality: { only_integer: true, greater_than_or_equal_to: 0 }

  class << self
    # The cursor row for a scope, locked for update. A scope with no row yet is
    # seeded from the attempts already recorded for it (leaving out the attempt
    # being created, which advances the cursor itself), so a cursor created
    # after attempts existed starts where the attempts say it is.
    def lock_for(job:, agent_provider:, problem_code:, except_attempt_id: nil)
      canonical = canonical_code(job_id: job.id, agent_provider: agent_provider, problem_code: problem_code)
      key = { job_id: job.id, agent_provider: agent_provider.to_s, problem_code: canonical }
      cursor = where(key).lock.first || seeded_cursor(key, except_attempt_id)
      cursor.effective_code = problem_code.to_s
      cursor
    end

    # The code of the scope a Problem code belongs to: itself, unless it was
    # recorded as a reclassification of another scope.
    def canonical_code(job_id:, agent_provider:, problem_code:)
      row = find_by(job_id: job_id, agent_provider: agent_provider.to_s, problem_code: problem_code.to_s)
      row&.canonical_code.presence || problem_code.to_s
    end

    # Records that failures now classified `to` continue the ladder scope of
    # `from`. The counters of a scope `to` already had are folded in, never
    # dropped, so no reclassification gives back a used rung.
    def alias_scope!(job:, agent_provider:, from:, to:)
      provider = agent_provider.to_s
      transaction do
        target = canonical_code(job_id: job.id, agent_provider: provider, problem_code: from)
        root = canonical_code(job_id: job.id, agent_provider: provider, problem_code: to)
        next if root == target

        scope = lock_for(job: job, agent_provider: provider, problem_code: target)
        group = where(job_id: job.id, agent_provider: provider)
        # The destination's whole canonical group (its counter holder and every
        # alias of it) joins the source scope, so rungs charged through an
        # already-aliased destination are folded in too.
        holder = group.where(problem_code: root).lock.first
        if holder
          scope.update!(rung_index: scope.rung_index + holder.rung_index, waits_used: [ scope.waits_used + holder.waits_used, RepairLadder::MAX_WAITS ].min)
          holder.update!(rung_index: 0, waits_used: 0, canonical_code: target)
        else
          create!(job_id: job.id, agent_provider: provider, problem_code: root, canonical_code: target)
        end
        group.where(canonical_code: root).update_all(canonical_code: target)
        unless group.exists?(problem_code: to.to_s)
          create!(job_id: job.id, agent_provider: provider, problem_code: to.to_s, canonical_code: target)
        end
      end
    end

    # The attempt number the next failure of this scope would get, without
    # taking a lock.
    def next_attempt_number(job:, agent_provider:, problem_code:)
      canonical = canonical_code(job_id: job.id, agent_provider: agent_provider, problem_code: problem_code)
      cursor = find_by(job_id: job.id, agent_provider: agent_provider.to_s, problem_code: canonical)
      (cursor ? cursor.rung_index : charged_attempts(job_id: job.id, agent_provider: agent_provider, problem_code: canonical).count) + 1
    end

    # Attempts recorded for a scope: those of its code and of every code
    # aliased to it.
    def charged_attempts(job_id:, agent_provider:, problem_code:)
      AutoRetryAttempt.charged_for(
        job: job_id, agent_provider: agent_provider.to_s, failure_classification: scope_codes(job_id, agent_provider, problem_code)
      )
    end

    private

    def scope_codes(job_id, agent_provider, canonical)
      [ canonical.to_s ] + where(job_id: job_id, agent_provider: agent_provider.to_s, canonical_code: canonical.to_s).pluck(:problem_code)
    end

    def seeded_cursor(key, except_attempt_id)
      create_seeded!(key, except_attempt_id)
      where(key).lock.first!
    rescue ActiveRecord::RecordNotUnique
      where(key).lock.first!
    end

    def create_seeded!(key, except_attempt_id)
      scope = charged_attempts(job_id: key[:job_id], agent_provider: key[:agent_provider], problem_code: key[:problem_code])
      scope = scope.where.not(id: except_attempt_id) if except_attempt_id
      waits = AutoRetryAttempt.where(
        job_id: key[:job_id], agent_provider: key[:agent_provider],
        failure_classification: scope_codes(key[:job_id], key[:agent_provider], key[:problem_code]),
        skip_disposition: AutoRetryAttempt::WAIT_DISPOSITION
      ).count
      create!(key.merge(rung_index: scope.count, waits_used: [ waits, RepairLadder::MAX_WAITS ].min))
    end
  end

  def ladder = RepairLadder.for(@effective_code || problem_code)

  # The rung the next attempt takes, or nil when the reconciler has none left
  # to run (the automatic rungs are used up, or an operator rung is next).
  def next_rung
    rung = ladder.rung_at(rung_index)
    rung if rung&.reconciler_may_run?
  end

  # Attempt number of the next automatic attempt.
  def next_attempt_number = rung_index + 1

  # The reconciler may schedule another automatic attempt.
  def automatic_attempt_available? = !next_rung.nil?

  def held? = ladder.held?(rung_index)

  # An attempt for this scope was created: its rung is used.
  def advance!
    update!(rung_index: rung_index + 1)
  end

  # An attempt was skipped as a WAIT. Returns the disposition it ends with:
  # the rung is given back while waits remain, otherwise the wait charges.
  def settle_wait!
    return AutoRetryAttempt::CHARGED_DISPOSITION if waits_used >= RepairLadder::MAX_WAITS

    update!(rung_index: [ rung_index - 1, 0 ].max, waits_used: waits_used + 1)
    AutoRetryAttempt::WAIT_DISPOSITION
  end
end
