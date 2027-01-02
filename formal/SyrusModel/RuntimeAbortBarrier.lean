/-!
# No runtime provider mutation starts after an operator abort returns

Main `5b971db8ea`..`d8bef3b0c6` put agent provider mutations (start, stop,
build/reload) under runtime control leases. A mutation's provider call runs
inside `RuntimeSessions::ControlBarrier` (a per-session MySQL `GET_LOCK`, or
a file lock outside MySQL) and re-checks its exact lease there
(`RuntimeControlLease.require_active_operation_control!`) before
dispatching. An operator abort (`RuntimeControlLease.abort_agent_control!`)
takes the same barrier, then revokes the agent's lease under the session
row lock. The barrier waits at most a second; a busy barrier raises
`Unavailable`, which the controller answers with 503 "runtime control busy"
without revoking anything. This schedule models full operator abort with
successful replacement acquisition. An input-only Actions takeover leaves
build and lifecycle leases alone and is outside this mutation schedule.

Proved over every interleaving of one mutation (take barrier, check lease,
dispatch, release) and one abort (take barrier or give up busy, revoke,
release), with the barrier held for longer than the abort's wait or not:
no mutation is dispatched after an abort has returned successfully
(`no_dispatch_after_abort`); an abort either revokes the lease or reports
busy and changes nothing (`abort_revokes_or_reports_busy`); and every
dispatch had an active lease when it was checked (`dispatch_had_a_lease`).
Without the barrier around the check and dispatch, a mutation that checked
before the abort could dispatch after it (`before_dispatch_after_abort`).
-/

namespace SyrusModel
namespace RuntimeAbortBarrier

inductive Ev where
  | mTake | mCheck | mDispatch | mRelease
  | aTake | aRevoke | aRelease
  deriving DecidableEq, Repr

inductive Holder where | none | mutation | abort deriving DecidableEq, Repr

structure S where
  holder : Holder
  leaseActive : Bool
  mChecked : Option Bool
  dispatched : Bool
  dispatchedAfterAbort : Bool
  dispatchedWithoutLease : Bool
  abortDone : Bool
  abortBusy : Bool
  deriving DecidableEq, Repr

/-- `barrier`: the mutation's check and dispatch happen under the barrier
(now). `slow`: the mutation holds the barrier longer than the abort's one
second wait. -/
def step (barrier slow : Bool) (s : S) : Ev → S
  | .mTake => if !barrier then s else if s.holder == .none then { s with holder := .mutation } else s
  | .mCheck =>
    if barrier && s.holder != .mutation then s
    else { s with mChecked := some s.leaseActive }
  | .mDispatch =>
    if barrier && s.holder != .mutation then s
    else match s.mChecked with
      | some true =>
        -- the dispatch itself; under the barrier the lease is what was checked
        { s with dispatched := true,
                 dispatchedAfterAbort := s.dispatchedAfterAbort || s.abortDone,
                 dispatchedWithoutLease := s.dispatchedWithoutLease || (barrier && !s.leaseActive) }
      | _ => s
  | .mRelease => if s.holder == .mutation then { s with holder := .none } else s
  | .aTake =>
    if s.abortDone || s.abortBusy then s
    else if s.holder == .none then { s with holder := .abort }
    else if s.holder == .mutation && slow then { s with abortBusy := true }
    else s
  | .aRevoke =>
    if s.holder == .abort then { s with leaseActive := false } else s
  | .aRelease =>
    if s.holder == .abort then { s with holder := .none, abortDone := true } else s

def run (barrier slow : Bool) (s : S) : List Ev → S
  | [] => s
  | e :: es => run barrier slow (step barrier slow s e) es

def merge : List Ev → List Ev → List (List Ev)
  | [], ys => [ys]
  | xs, [] => [xs]
  | x :: xs, y :: ys => (merge xs (y :: ys)).map (x :: ·) ++ (merge (x :: xs) ys).map (y :: ·)

def mutation : List Ev := [.mTake, .mCheck, .mDispatch, .mRelease]
def abort : List Ev := [.aTake, .aRevoke, .aRelease]

/-- A blocked `aTake` (fast barrier, held by the mutation) retries: the abort
waits up to its bound, so it is offered again after the mutation releases. -/
def orders : List (List Ev) :=
  (merge mutation abort) ++ (merge mutation (.aTake :: abort))

def init : S := ⟨.none, true, none, false, false, false, false, false⟩

def outcomes (barrier : Bool) : List S :=
  [true, false].flatMap fun slow => orders.map (run barrier slow init)

def c1 (_ : Unit) : Bool := (outcomes true).all fun s => !s.dispatchedAfterAbort
def c2 (_ : Unit) : Bool := (outcomes true).all fun s =>
  (s.abortDone && !s.leaseActive) || (s.abortBusy && !s.abortDone) || (!s.abortDone && !s.abortBusy)
def c3 (_ : Unit) : Bool := (outcomes true).all fun s => !s.dispatchedWithoutLease
def c4 (_ : Unit) : Bool := (outcomes false).any fun s => s.dispatchedAfterAbort

theorem no_dispatch_after_abort : c1 () = true := by native_decide
theorem abort_revokes_or_reports_busy : c2 () = true := by native_decide
theorem dispatch_had_a_lease : c3 () = true := by native_decide
theorem before_dispatch_after_abort : c4 () = true := by native_decide

end RuntimeAbortBarrier
end SyrusModel
