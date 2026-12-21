/-!
# Superseded and stale Local Mode daemon calls terminate

This extends the Local Mode protocol with the daemon connection generation and
heartbeat decision. A call starts dispatched to generation zero. A different
connection handshake supersedes that generation and fails the call while the
session lock is held. A stale heartbeat tick disconnects the matching
generation and fails every pending or dispatched call in the same locked
operation. Completion, explicit failure, and requester timeout are the other
terminal paths.

`all_schedules_safe` covers every finite interleaving and every fresh/stale or
same/replacement input in the model's domain, with no schedule-length bound.
`supersession_terminates_within_one_step` and
`stale_tick_terminates_within_one_step` give the bound: once either real Ruby
operation obtains the session lock, the dispatched call is terminal before
that operation returns. Thus the wall-clock stale bound is
`HEARTBEAT_TIMEOUT + HEARTBEAT_INTERVAL` (60 seconds), plus the finite database
work inside that heartbeat tick.

The domain is one durable call already dispatched to one connection, one
session row, and arbitrarily many serialized operations. Database failures,
thread starvation, transport behavior before the heartbeat becomes stale,
deletion, and the finite duration of the database work are outside the model.
Ruby row locks serialize connection replacement/disconnection with dispatch;
the call row lock serializes either failure with a concurrent terminal result.
-/

namespace SyrusModel
namespace LocalDaemonTermination

inductive CallPhase where | dispatched | terminal
  deriving DecidableEq, Repr

inductive Connection where
  | live (generation : Nat)
  | dead
  deriving DecidableEq, Repr

structure State where
  connection : Connection := .live 0
  ownerGeneration : Nat := 0
  callPhase : CallPhase := .dispatched
  deriving DecidableEq, Repr

inductive Op where
  | connect (generation : Nat)
  | heartbeat (fresh : Bool)
  | complete
  | fail
  | timeout
  deriving DecidableEq, Repr

def initial : State := {}

/-- One linearized Ruby operation. A replacement handshake and a stale
heartbeat tick include failing the call before their session lock is released. -/
def step (s : State) : Op → State
  | .connect generation =>
    match s.connection with
    | .live current =>
      if current = generation then s
      else { s with connection := .live generation, callPhase := .terminal }
    | .dead => { s with connection := .live generation }
  | .heartbeat fresh =>
    if fresh then s
    else { s with connection := .dead, callPhase := .terminal }
  | .complete | .fail | .timeout => { s with callPhase := .terminal }

/-- A nonterminal dispatched call is owned by the only live connection. -/
def Safe (s : State) : Prop :=
  s.callPhase = .dispatched → s.connection = .live s.ownerGeneration

theorem step_safe (s : State) (op : Op) (safe : Safe s) : Safe (step s op) := by
  cases s with
  | mk connection owner phase =>
    cases connection <;> cases phase <;> cases op <;>
      simp_all [Safe, step] <;> split <;> simp_all

def run : State → List Op → State
  | s, [] => s
  | s, op :: rest => run (step s op) rest

theorem run_safe (s : State) (ops : List Op) (safe : Safe s) : Safe (run s ops) := by
  induction ops generalizing s with
  | nil => exact safe
  | cons op rest ih => exact ih (step s op) (step_safe s op safe)

/-- Every finite schedule preserves that no call waits on a dead or superseded
connection. -/
theorem all_schedules_safe (ops : List Op) : Safe (run initial ops) :=
  run_safe initial ops (by simp [Safe, initial])

/-- A different connection generation terminates the call in that operation. -/
theorem supersession_terminates_within_one_step (generation : Nat)
    (different : generation ≠ 0) :
    (step initial (.connect generation)).callPhase = .terminal := by
  simp [step, initial, Ne.symm different]

/-- Once the heartbeat freshness check answers stale, that tick terminates the
call in the same operation. -/
theorem stale_tick_terminates_within_one_step :
    (step initial (.heartbeat false)).callPhase = .terminal := by
  rfl

end LocalDaemonTermination
end SyrusModel
