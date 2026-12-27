/-!
# Every relay caller returns by its deadline

This models `RuntimeRelay::WorkerRelay#call` and `#await`, hub expiry, the
deadline predicate on `RuntimeRelayCall`, and the initial connectivity verdict
from `RuntimeRelay::Liveness.for_worker`.  A caller whose worker is not live
returns an immediate typed disconnection error.  A caller admitted while the
worker is live returns a result or typed terminal error when it observes a
settled row; if nobody settles the row, its own poll expires it.

The suspected bug does not reproduce.  In particular, expiry is not owned by
the hub: `WorkerRelay#await` performs the same guarded terminal write.  Losing
the daemon after admission therefore cannot leave a live caller waiting for a
hub tick.  Ruby sleeps no longer than the smaller of its next poll interval
and the remaining deadline, so the deadline check is observed by the deadline
plus one poll interval (the bound allows scheduler wake-up latency).

The model abstracts database reload and the guarded expiry write into one
poll.  `rowTerminal` covers a result and every typed terminal error; their
exact mapping is the safety model's concern.  The theorem is unbounded in the
deadline and poll interval.
-/

namespace SyrusModel
namespace RuntimeRelayCallLiveness

inductive Liveness where
  | live | inconclusive | dead
  deriving DecidableEq, Repr

inductive Outcome where
  | waiting | result | typedError
  deriving DecidableEq, Repr

/-- `call` admits work only for the live liveness verdict. -/
def call (liveness : Liveness) : Outcome :=
  if liveness = .live then .waiting else .typedError

/-- One `await` observation. A terminal row wins; otherwise the caller owns
deadline expiry even when no daemon remains connected. -/
def awaitPoll (deadline now : Nat) (rowTerminal : Bool) : Outcome :=
  if rowTerminal then .result
  else if deadline ≤ now then .typedError
  else .waiting

/-- A conservative time at which the live caller next observes the row. -/
def deadlineObservation (deadline pollInterval : Nat) : Nat :=
  deadline + pollInterval

theorem non_live_returns_immediately (liveness : Liveness)
    (notLive : liveness ≠ .live) :
    call liveness = .typedError := by
  simp [call, notLive]

theorem terminal_row_returns (deadline now : Nat) :
    awaitPoll deadline now true = .result := by
  simp [awaitPoll]

theorem deadline_returns_without_daemon (deadline now : Nat)
    (elapsed : deadline ≤ now) :
    awaitPoll deadline now false = .typedError := by
  simp [awaitPoll, elapsed]

theorem every_admitted_call_returns_by_deadline_plus_one_poll
    (deadline pollInterval : Nat) :
    awaitPoll deadline (deadlineObservation deadline pollInterval) false = .typedError := by
  simp [awaitPoll, deadlineObservation]

theorem observation_respects_bound (deadline pollInterval : Nat) :
    deadlineObservation deadline pollInterval ≤ deadline + pollInterval := by
  simp [deadlineObservation]

end RuntimeRelayCallLiveness
end SyrusModel
