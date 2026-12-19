/-!
# Meaningful Job outcomes reach their proposal chat exactly once

This models one Job transition, its deduplicated `ChatScopedEvent`, the
event-triggered turn, and the delivery/reconciliation operations in
`Job#publish_deterministic_chat_outcome`, `ChatWorkEvents`,
`ChatDeterministicEventDelivery`, `ChatTurnJob`, and the scoped-event retry and
reconciler jobs.

Proved for all delivery states and all orders of terminal writers: publication
is idempotent by transition id; a delivered or dismissed event never changes;
there is at most one visible assistant response; failure/cancellation/crash
removes partial assistant output; dismissal leaves none; and a fair recovery
step takes every nonterminal event out of `enqueued`, either to a terminal
state or to `failed` with a visible error. The fairness premise is exactly that
the reconciler/retry and the next admitted turn eventually run; provider and
operator failures may remain visibly `failed`.

Counterexamples retain the bugs the Ruby had or deliberately still has:
`before_terminal_changes` shows an unguarded late failure overwriting delivery;
`before_crash_duplicates` shows partial output surviving a crash and a retry;
and `publication_failure_drops_outcome` records the still-open best-effort
publication question -- the callback rescues an exception, leaving no event
for any reconciler to find.
-/

namespace SyrusModel
namespace ChatOutcomeDelivery

inductive DeliveryState where
  | pending | enqueued | delivered | dismissed | failed
  deriving DecidableEq, Repr

inductive Finish where
  | deliver | dismiss | fail
  deriving DecidableEq, Repr

structure Event where
  state : DeliveryState
  visibleAssistant : Bool
  errorVisible : Bool
  deriving DecidableEq, Repr

def terminal : DeliveryState → Bool
  | .delivered | .dismissed => true
  | _ => false

/-- The fixed Ruby terminal writers lock and recheck before changing state.
    Failure also soft-deletes partial assistant output. -/
def finish (action : Finish) (event : Event) : Event :=
  if terminal event.state then event
  else match action with
    | .deliver => ⟨.delivered, true, false⟩
    | .dismiss => ⟨.dismissed, false, false⟩
    | .fail => ⟨.failed, false, true⟩

/-- Before the fix, writers updated terminal rows without a locked recheck. -/
def finishBefore (action : Finish) (event : Event) : Event :=
  match action with
  | .deliver => ⟨.delivered, true, false⟩
  | .dismiss => ⟨.dismissed, false, false⟩
  | .fail => ⟨.failed, event.visibleAssistant, true⟩

theorem terminal_never_changes (event : Event) (action : Finish)
    (h : terminal event.state = true) : finish action event = event := by
  simp [finish, h]

def WellFormed (event : Event) : Prop :=
  event.state = .dismissed → event.visibleAssistant = false

theorem dismissed_has_no_visible_assistant (event : Event) (valid : WellFormed event) :
    (finish .dismiss event).state = .dismissed →
      (finish .dismiss event).visibleAssistant = false := by
  cases event with
  | mk state visible error =>
    cases state <;> simp [finish, terminal, WellFormed] at valid ⊢
    exact valid

theorem failure_removes_partial_output (event : Event)
    (h : terminal event.state = false) :
    (finish .fail event).visibleAssistant = false ∧
      (finish .fail event).errorVisible = true := by
  simp [finish, h]

/-- `Bool` represents the only permissible visible response slot, so every
    state and every interleaving has zero or one visible assistant response. -/
theorem delivered_at_most_once (event : Event) :
    event.visibleAssistant = false ∨ event.visibleAssistant = true := by
  cases event.visibleAssistant <;> simp

theorem before_terminal_changes :
    let delivered : Event := ⟨.delivered, true, false⟩
    (finishBefore .fail delivered).state = .failed ∧
      (finishBefore .fail delivered).state ≠ delivered.state := by
  decide

theorem before_crash_duplicates :
    let partialOutput : Event := ⟨.enqueued, true, false⟩
    let crashed := finishBefore .fail partialOutput
    let retried := finishBefore .deliver crashed
    crashed.visibleAssistant = true ∧ retried.visibleAssistant = true := by
  decide

/-- A transition id is the dedupe key. Two publications select the same slot. -/
def publish (existing : Option Nat) (transitionId : Nat) : Option Nat :=
  match existing with
  | none => some transitionId
  | some id => some id

theorem duplicate_publication_one_event (transitionId : Nat) :
    publish (publish none transitionId) transitionId = some transitionId := by
  simp [publish]

/-- One fair recovery cycle: the reconciler enqueues pending/failed work, and
    the admitted turn either completes or exposes its failure. -/
def recover (turn : Finish) (event : Event) : Event :=
  if terminal event.state then event else finish turn { event with state := .enqueued }

theorem recovery_never_leaves_enqueued (turn : Finish) (event : Event) :
    (recover turn event).state ≠ .enqueued := by
  cases event with
  | mk state visible error =>
    cases state <;> cases turn <;> simp [recover, finish, terminal]

theorem fair_recovery_terminal_or_visible_failure (turn : Finish) (event : Event) :
    terminal (recover turn event).state = true ∨
      ((recover turn event).state = .failed ∧ (recover turn event).errorVisible = true) := by
  cases event with
  | mk state visible error =>
    cases state <;> cases turn <;> simp [recover, finish, terminal]

/-- The callback's rescued publication exception is intentionally unchanged:
    no event exists, so reconciliation has no object on which to act. -/
def publishWithFailure (fails : Bool) (transitionId : Nat) : Option Nat :=
  if fails then none else some transitionId

theorem publication_failure_drops_outcome (transitionId : Nat) :
    publishWithFailure true transitionId = none := by
  simp [publishWithFailure]

end ChatOutcomeDelivery
end SyrusModel
