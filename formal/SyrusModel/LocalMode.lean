/-!
# Local Mode tool-call dispatch safety

This models one `LocalToolCall` from creation through dispatch, completion,
failure, and requester timeout.  `dispatch` includes the daemon transmission:
Ruby holds the call's row lock while yielding to `LocalTunnelChannel`, so no
timeout can linearize between the state claim and the send.  Reconnect and the
broadcast/poll paths are all represented by repeated `dispatch` operations.

The domain is one durable call and arbitrarily many callers. Database row
locking gives each operation one position in the schedule. Transport loss
after `transmit` returns, daemon execution, cancellation, and deletion are
outside the model: they cannot add another server-side transmission. Time is
abstracted to the `alive` input on dispatch; Ruby derives it from
`deadline_at > Time.current` while holding the row lock.
-/

namespace SyrusModel
namespace LocalMode

inductive Phase where
  | pending | dispatched | completed | failed | timedOut
deriving DecidableEq, Repr

structure State where
  phase : Phase
  requesterWaiting : Bool
  transmissions : Nat
deriving DecidableEq, Repr

inductive Op where
  | dispatch (alive : Bool)
  | complete
  | fail
  | timeout
deriving DecidableEq, Repr

def initial : State := ⟨.pending, true, 0⟩

/-- One atomic, row-locked Ruby transition. Dispatch includes transmission. -/
def step (s : State) : Op → State
  | .dispatch alive =>
      if s.phase = .pending && alive && s.requesterWaiting then
        { s with phase := .dispatched, transmissions := s.transmissions + 1 }
      else s
  | .complete =>
      if s.phase = .completed || s.phase = .failed || s.phase = .timedOut then s
      else { s with phase := .completed, requesterWaiting := false }
  | .fail =>
      if s.phase = .completed || s.phase = .failed || s.phase = .timedOut then s
      else { s with phase := .failed, requesterWaiting := false }
  | .timeout =>
      if s.phase = .completed || s.phase = .failed || s.phase = .timedOut then
        { s with requesterWaiting := false }
      else { s with phase := .timedOut, requesterWaiting := false }

def Safe (s : State) : Prop :=
  s.transmissions ≤ 1 ∧
    (s.transmissions = 1 → s.phase ≠ .pending) ∧
    (!s.requesterWaiting → s.phase ≠ .pending)

/-- Every possible next actor preserves at-most-once dispatch and prevents a
new transmission after the requester has stopped waiting. -/
theorem step_safe (s : State) (op : Op) (safe : Safe s) : Safe (step s op) := by
  rcases s with ⟨phase, waiting, transmissions⟩
  simp only [Safe] at safe ⊢
  have count : transmissions = 0 ∨ transmissions = 1 := by omega
  rcases count with rfl | rfl <;>
    cases phase <;> cases waiting <;> cases op <;> simp_all [step] <;>
    split <;> simp_all

def run : State → List Op → State
  | s, [] => s
  | s, op :: rest => run (step s op) rest

theorem run_safe (s : State) (ops : List Op) (safe : Safe s) : Safe (run s ops) := by
  induction ops generalizing s with
  | nil => exact safe
  | cons op rest ih => exact ih (step s op) (step_safe s op safe)

/-- The property holds for every finite schedule and every dispatch deadline
answer in the model's domain, with no bound on schedule length. -/
theorem all_schedules_safe (ops : List Op) : Safe (run initial ops) :=
  run_safe initial ops (by simp [Safe, initial])

/-- Before transmission moved inside the dispatch lock, claim and send were
separate events: timeout could make the requester give up between them and the
stale dispatcher would still send. -/
theorem before_split_claim_send_counterexample :
    let claimed : State := ⟨.dispatched, true, 0⟩
    let timedOut := step claimed .timeout
    !timedOut.requesterWaiting ∧ timedOut.transmissions = 0 ∧
      ({ timedOut with transmissions := timedOut.transmissions + 1 }).transmissions = 1 := by
  decide

end LocalMode
end SyrusModel
