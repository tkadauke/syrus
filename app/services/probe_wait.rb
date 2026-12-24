# Whether a WAIT rung still holds, decided from a typed probe Result
# (Probes::Result) and how long the wait has lasted.
#
#   release  the probe passed: the wait ends and the attempt the ladder already
#            charged for runs
#   hold     the probe still fails and the wait is inside its bound
#   expire   the bound ran out: the wait ends and the attempt runs, so a probe
#            that never clears cannot hold a Job forever
#
# A wait is not an attempt. It never creates one, never moves the ladder's rung
# cursor and never gives a rung back: the rung is spent by the attempt that
# waits, once. Modelled in formal/SyrusModel/ProbeWait.lean
# (wait_never_advances_ladder, wait_ends_on_probe_change, wait_ends_within_cap).
class ProbeWait
  Decision = Data.define(:action, :retry_at, :result) do
    def hold? = action == :hold
    def release? = action == :release
    def expire? = action == :expire
    # The wait is over, whichever way it ended.
    def ended? = !hold?
  end

  # How soon a failing probe is asked again when it names no time of its own.
  POLL_INTERVAL = 5.minutes
  MIN_POLL_INTERVAL = 1.minute

  # ProbeWait.lean `decide`.
  def self.decide(result:, started_at:, now: Time.current, cap: RepairLadder::WAIT_CAP)
    return Decision.new(action: :release, retry_at: nil, result: result) if result.passed?

    deadline = started_at + cap
    return Decision.new(action: :expire, retry_at: nil, result: result) if now >= deadline

    wanted = result.retry_at || (now + POLL_INTERVAL)
    retry_at = [ [ wanted, now + MIN_POLL_INTERVAL ].max, deadline ].min
    Decision.new(action: :hold, retry_at: retry_at, result: result)
  end
end
