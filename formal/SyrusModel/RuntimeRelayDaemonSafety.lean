/-!
# Runtime relay daemon admission and cancellation safety

This models `RuntimeRelay::Daemon#serve_request`, `#run_handler`,
`#call_with_deadline`, `#cancel_inflight`, and `Context#cancel!` together with
the context emission methods. Admission and removal share `@inflight_lock`, so
every admitted request observes the current cardinality and the number of
in-flight calls never exceeds `max_inflight`. An admission is fresh only when
its request ID is absent; a duplicate ID leaves the existing context unchanged.
Context cancellation and emission share `@emit_lock`; after `cancel!` returns,
media and byte emission are no-ops.

Before the emission lock, a producer could observe `cancelled? = false`, lose
the race to `cancel_inflight`, and enqueue after cancellation returned.
`before_check_cancel_enqueue` keeps that interleaving as a named counterexample.

`call_with_deadline`'s polling, worker bookkeeping, and distinct value,
cancelled, and deadline return paths are abstracted because they do not mutate
the modeled in-flight cardinality or output queues directly. Its
deadline-triggered `Context#cancel!` is the `cancel` action, and every return
path reaches `run_handler`'s ensure, whose guarded in-flight removal is the
`finish` action.

R1 assumption: an already-started RPC response write may race cancellation and
reach a later transport. This model does not claim otherwise. It is harmless
only because the hub's `complete_call` transition accepts responses for rows
still in `dispatched`; `RuntimeRelayCallSafety` models that separate database
fence. Media and byte queues have no corresponding row-state fence, which is
why their check and enqueue must be atomic with cancellation here.
-/

namespace SyrusModel
namespace RuntimeRelayDaemonSafety

inductive Action where
  | admit (fresh : Bool) | finish | cancel | emitMedia | emitBytes
  deriving DecidableEq, Repr

structure State where
  maxInflight : Nat
  inflight : Nat
  cancelled : Bool
  mediaQueued : Nat
  bytesQueued : Nat
  deriving DecidableEq, Repr

def step (s : State) : Action -> State
  | .admit fresh => if fresh = true ∧ s.inflight < s.maxInflight then { s with inflight := s.inflight + 1 } else s
  | .finish => if s.inflight = 0 then s else { s with inflight := s.inflight - 1 }
  | .cancel => { s with inflight := 0, cancelled := true }
  | .emitMedia => if s.cancelled then s else { s with mediaQueued := s.mediaQueued + 1 }
  | .emitBytes => if s.cancelled then s else { s with bytesQueued := s.bytesQueued + 1 }

def run : State -> List Action -> State
  | s, [] => s
  | s, action :: rest => run (step s action) rest

def Safe (s : State) : Prop := s.inflight <= s.maxInflight

theorem step_safe (s : State) (action : Action) (safe : Safe s) : Safe (step s action) := by
  change s.inflight <= s.maxInflight at safe
  cases action with
  | admit fresh =>
      simp only [step]
      split
      · change s.inflight + 1 <= s.maxInflight
        omega
      · exact safe
  | finish =>
      simp only [step]
      split
      · exact safe
      · change s.inflight - 1 <= s.maxInflight
        omega
  | cancel => simp [step, Safe]
  | emitMedia => simp only [step]; split <;> exact safe
  | emitBytes => simp only [step]; split <;> exact safe

theorem every_schedule_bounds_inflight (s : State) (schedule : List Action) (safe : Safe s) :
    Safe (run s schedule) := by
  induction schedule generalizing s with
  | nil => exact safe
  | cons action rest ih => exact ih (step s action) (step_safe s action safe)

theorem cancelled_media_is_not_queued (s : State) (cancelled : s.cancelled = true) :
    step s .emitMedia = s := by simp [step, cancelled]

theorem cancelled_bytes_are_not_queued (s : State) (cancelled : s.cancelled = true) :
    step s .emitBytes = s := by simp [step, cancelled]

structure PreFixState where
  checkedOpen : Bool
  cancelled : Bool
  queued : Nat
  deriving DecidableEq, Repr

def preFixCheck (s : PreFixState) : PreFixState := { s with checkedOpen := !s.cancelled }
def preFixCancel (s : PreFixState) : PreFixState := { s with cancelled := true }
def preFixEnqueue (s : PreFixState) : PreFixState :=
  if s.checkedOpen then { s with queued := s.queued + 1 } else s

/-- The old check-then-enqueue protocol admits an enqueue after cancellation. -/
theorem before_check_cancel_enqueue :
    let initial : PreFixState := ⟨false, false, 0⟩
    let result := preFixEnqueue (preFixCancel (preFixCheck initial))
    result.cancelled = true ∧ result.queued = 1 := by decide

structure PreFixAdmissionState where
  tracked : Nat
  admitted : Nat
  deriving DecidableEq, Repr

def preFixAdmit (s : PreFixAdmissionState) (maxInflight : Nat) : PreFixAdmissionState :=
  if s.tracked < maxInflight then { tracked := 1, admitted := s.admitted + 1 } else s

/-- Before duplicate IDs were rejected, four same-ID requests bypassed a two-call bound. -/
theorem before_duplicate_id_bypasses_bound :
    let initial : PreFixAdmissionState := ⟨0, 0⟩
    let result := List.foldl (fun s _ => preFixAdmit s 2) initial [1, 2, 3, 4]
    result.tracked = 1 ∧ result.admitted = 4 := by decide

end RuntimeRelayDaemonSafety
end SyrusModel
