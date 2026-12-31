# Ends a grading round as soon as a `fail_fast` grader proves it failed.
#
# Every grader of a distributed round starts at once, and the round's collect
# waits for all of them. A round that failed in its first minutes, on a
# repository-wide consistency spec, still held its landing slot until its
# slowest shard finished half an hour or more later, and only then went to
# repair. A grader marked `fail_fast` for the round's phase (see
# docs on `fail_fast` in config/syrus_docs/syrus_yml.md) is the check that
# fails first: when it is required and its own process failed on a genuine
# test failure, which base retry and the known-flaky record did not accept,
# the round's other unfinished graders are stopped rather than awaited. Queued
# ones are cancelled before they start; running ones are cancelled and their
# processes asked to stop.
#
# A stopped grader is cancelled, which the collect reads as inconclusive. The
# collect still fails the round on this grader's failure and the repair loop
# runs; the next round reruns the stopped graders, since only a passing grader
# carries forward. Nothing here cascades: a cancelled Step or Run would
# otherwise cancel its Workflow, which for a merge train reads as an operator
# abort.
#
# Stopping costs the evidence the stopped graders would have produced, so it
# never fires twice for a failure the collect dismissed. If an earlier round of
# this Workflow stopped its siblings for this grader and the collect then
# accepted that failure (an inherited or known failure), the stopped graders
# made the round inconclusive and it was regraded; firing again would make
# every regrade inconclusive the same way, until the retries ran out.
class GraderFailFast
  CANCELLATION_REASON = "fail_fast".freeze
  # On a stopped grader: which grader stopped it, and when.
  STOPPED_BY_KEY = "fail_fast_stopped_by".freeze
  # On the failing grader: the graders it stopped.
  STOPPED_KEY = "fail_fast_stopped".freeze
  # The phases a grader fails fast in, from `.syrus.yml` (SyrusYml).
  PHASES_KEY = "fail_fast_phases".freeze

  def self.call(...) = new(...).call

  # Whether a grader Step is marked to fail fast in the phase it runs in.
  def self.marked?(step)
    details = step.details.to_h
    Array(details[PHASES_KEY]).map(&:to_s).include?(details["phase"].to_s)
  end

  def initialize(step:, outcome:, now: Time.current, log: nil)
    @step = step
    @outcome = outcome
    @now = now
    @log = log
  end

  # The names of the graders it stopped.
  def call
    return [] unless armed?

    siblings = unfinished_siblings
    return [] if siblings.empty?

    stopped = stop!(siblings)
    return [] if stopped.empty?

    request_process_kills!(stopped)
    record!(stopped)
    names = stopped.map { |sibling| sibling.details.to_h["name"] }
    @log&.call("[grader:#{step.details.to_h['name']}] fail_fast: stopped #{names.size} unfinished grader(s) of this round: #{names.join(', ')}")
    names
  end

  private

  attr_reader :step, :outcome, :now

  def armed?
    return false unless outcome&.test_failed?
    return false if step.details.to_h["required"] == false
    return false unless self.class.marked?(step)
    return false unless fanout

    !dismissed_after_stopping_before?
  end

  # The round's fanout: a distributed round's graders each depend on it alone.
  # A sequential round (graders chained one after another) has none, and there
  # is nothing to stop -- the graders behind this one have not started.
  def fanout
    return @fanout if defined?(@fanout)

    ids = step.depends_on_step_ids
    @fanout = ids.size == 1 ? step.workflow.steps.find_by(id: ids.first, kind: "grader_fanout") : nil
  end

  def round_graders
    step.workflow.steps.where(kind: "grader").where.not(id: step.id).select do |grader|
      grader.depends_on_step_ids == [ fanout.id ]
    end
  end

  # Other fail-fast graders are left to finish: they are short by design, and
  # two of them failing at once would otherwise cancel each other's failure.
  def unfinished_siblings
    round_graders.select do |grader|
      Step::ACTIVE_STATES.include?(grader.state) && !self.class.marked?(grader)
    end
  end

  # This Step included: a regrade may reopen the same Step rather than create
  # a new one, and it keeps the details of its earlier attempt.
  def dismissed_after_stopping_before?
    step.workflow.steps.where(kind: "grader").where("id <= ?", step.id).any? do |earlier|
      details = earlier.details.to_h
      details["name"] == step.details.to_h["name"] && details[STOPPED_KEY].present? && details["accepted_failure"].present?
    end
  end

  def stop!(siblings)
    Step.suppress_cancel_cascade do
      StateTransition.with_source("system", reason: CANCELLATION_REASON, metadata: transition_metadata) do
        Workflow.transaction do
          Lineage.lock_all!(siblings)
          workflow = Workflow.lock.find_by(id: step.workflow_id)
          next [] unless workflow&.running?

          # A locking read: the rows as committed, Runs claimed since the
          # siblings were read included.
          active_runs = Run.lock.where(step_id: siblings.map(&:id), state: Run::ACTIVE_STATES).to_a
          stopped = siblings.select { |sibling| cancel_step!(sibling) }
          stopped_ids = stopped.map(&:id).to_set
          active_runs.each { |run| run.cancel_without_step_cascade! if stopped_ids.include?(run.step_id) }
          stopped
        end
      end
    end
  end

  def cancel_step!(sibling)
    return false unless sibling.may_cancel?

    sibling.cancel
    sibling.cancellation_reason ||= CANCELLATION_REASON
    sibling.details = sibling.details.to_h.merge(
      STOPPED_BY_KEY => {
        "grader" => step.details.to_h["name"],
        "step_id" => step.id,
        "stopped_at" => now.iso8601
      }
    )
    sibling.save!
    true
  end

  # A running grader's process polls for this and stops within seconds; its
  # Run is already cancelled, so RunJob records nothing over it.
  def request_process_kills!(stopped)
    SpawnedProcess.running.where(run_id: Run.where(step_id: stopped.map(&:id)).select(:id)).find_each(&:request_kill!)
  rescue StandardError => e
    @log&.call("[grader:#{step.details.to_h['name']}] fail_fast: could not ask the stopped graders' processes to stop: #{e.class}: #{e.message}")
  end

  def record!(stopped)
    step.update!(details: step.reload.details.to_h.merge(
      STOPPED_KEY => {
        "graders" => stopped.map { |sibling| sibling.details.to_h["name"] },
        "step_ids" => stopped.map(&:id),
        "stopped_at" => now.iso8601
      }
    ))
  end

  def transition_metadata
    { "fail_fast_step_id" => step.id, "fail_fast_grader" => step.details.to_h["name"] }
  end
end
