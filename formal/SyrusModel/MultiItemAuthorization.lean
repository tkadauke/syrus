import SyrusModel.PendingActionOnce

/-!
# Multi-item authorization executes once, only after every item is approved

This extends `PendingActionOnce` with the approval gate before its `start`
event. An operator approves one item at a time; the reconciler approves the remaining
items together when the remembered rule or live lease covers all of them.
An execution attempt starts the existing pending-action protocol only when all
items are approved.

The proof covers lists of any length and schedules of any length. It abstracts
denials (which deliver a refusal without issuing an invocation), unavailable items, uncovered rules, invalid requests, transaction
failure, and invocation execution after the pending action is claimed: those
events are no-ops in this approval-only domain, while `PendingActionOnce`
proves the downstream effect remains at most once. The mirror manifest states
the corresponding Ruby limits.
-/

namespace SyrusModel
namespace MultiItemAuthorization

inductive Decider where
  | operator | reconciler
  deriving DecidableEq, Repr

structure State where
  approved : List Bool
  execution : PendingActionOnce.State
  deriving DecidableEq, Repr

inductive Event where
  | approve (decider : Decider) (item : Nat)
  | reconcile (covered : List Nat)
  | execute
  | downstream (event : PendingActionOnce.Event)
  deriving DecidableEq, Repr

def initial (items : Nat) : State :=
  ⟨List.replicate items false, PendingActionOnce.initial⟩

def approveAt : List Bool → Nat → List Bool
  | [], _ => []
  | _ :: rest, 0 => true :: rest
  | value :: rest, item + 1 => value :: approveAt rest item

def approveCovered (items : List Bool) (covered : List Nat) : List Bool :=
  covered.foldl approveAt items

def ready (s : State) : Bool := !s.approved.isEmpty && s.approved.all id

def step (s : State) : Event → State
  | .approve _ item => { s with approved := approveAt s.approved item }
  | .reconcile covered => { s with approved := approveCovered s.approved covered }
  | .execute => if ready s then { s with execution := PendingActionOnce.step s.execution .start } else s
  | .downstream event =>
    if event = .start then s
    else { s with execution := PendingActionOnce.step s.execution event }

/-- Coverage includes policy and prerequisite checks under the request lock.
A lease also needs a live, matching execution context. -/
inductive Authority where
  | permanent
  | scoped (live sameOrigin : Bool)

def reconciliation (authority : Authority) (individualReview fullyCovered : Bool) (items : List Nat) : Event :=
  let available := match authority with
    | .permanent => true
    | .scoped live sameOrigin => live && sameOrigin
  .reconcile (if !individualReview && available && fullyCovered then items else [])

/-- The individual-review flag includes legacy autonomy refusals. The request
lock serializes this check with changes to that flag. Policy, prerequisites,
item validity, and capacity are inputs to fullyCovered. Reservation and claim
are outside this approval gate. -/
theorem individual_review_preserves_state (s : State) (a : Authority) (covered : Bool) (items : List Nat) :
    step s (reconciliation a true covered items) = s := by
  simp [reconciliation, step, approveCovered]

theorem expired_or_foreign_lease_preserves_state (s : State) (live sameOrigin individual covered : Bool)
    (items : List Nat) (h : (live && sameOrigin) = false) :
    step s (reconciliation (.scoped live sameOrigin) individual covered items) = s := by
  simp [reconciliation, h, step, approveCovered]

theorem partial_coverage_preserves_state (s : State) (a : Authority) (individual : Bool) (items : List Nat) :
    step s (reconciliation a individual false items) = s := by
  simp [reconciliation, step, approveCovered]

/-- The batched scan can only narrow the work. Under lock, every live
resource must still agree with its reviewed identity. -/
def checkedReconciliation (a : Authority) (individual selected policyCovered sameResource : Bool)
    (items : List Nat) : Event :=
  reconciliation a individual (selected && policyCovered && sameResource) items

theorem changed_resource_preserves_state (s : State) (a : Authority) (individual selected covered : Bool)
    (items : List Nat) :
    step s (checkedReconciliation a individual selected covered false items) = s := by
  simp [checkedReconciliation, partial_coverage_preserves_state]

def run : State → List Event → State
  | s, [] => s
  | s, event :: events => run (step s event) events

def Safe (s : State) : Prop :=
  PendingActionOnce.Safe s.execution ∧
    (s.execution.phase ≠ .pending → s.execution.phase ≠ .cancelled →
      s.approved.isEmpty = false ∧ s.approved.all id = true)

theorem initial_safe (items : Nat) : Safe (initial items) := by
  constructor
  · exact PendingActionOnce.initial_safe
  · simp [initial, PendingActionOnce.initial]

theorem approveAt_all_true (items : List Bool) (item : Nat)
    (h : items.all id = true) : (approveAt items item).all id = true := by
  induction items generalizing item with
  | nil => simp [approveAt]
  | cons value rest ih =>
      cases item with
      | zero =>
          simp only [approveAt, List.all_cons, Bool.and_eq_true] at h ⊢
          exact ⟨rfl, h.2⟩
      | succ item =>
          simp only [approveAt, List.all_cons, Bool.and_eq_true] at h ⊢
          exact ⟨h.1, ih item h.2⟩

theorem approveCovered_all_true (items : List Bool) (covered : List Nat)
    (h : items.all id = true) : (approveCovered items covered).all id = true := by
  induction covered generalizing items with
  | nil => exact h
  | cons item rest ih => exact ih _ (approveAt_all_true items item h)

theorem approveAt_nonempty (items : List Bool) (item : Nat)
    (h : items.isEmpty = false) : (approveAt items item).isEmpty = false := by
  cases items with
  | nil => simp at h
  | cons value rest => cases item <;> simp [approveAt]

theorem approveCovered_nonempty (items : List Bool) (covered : List Nat)
    (h : items.isEmpty = false) : (approveCovered items covered).isEmpty = false := by
  induction covered generalizing items with
  | nil => exact h
  | cons item rest ih => exact ih _ (approveAt_nonempty items item h)

theorem downstream_active_was_active (s : State) (event : PendingActionOnce.Event)
    (executionSafe : PendingActionOnce.Safe s.execution)
    (notStart : event ≠ .start)
    (active : (PendingActionOnce.step s.execution event).phase ≠ .pending)
    (notCancelled : (PendingActionOnce.step s.execution event).phase ≠ .cancelled) :
    s.execution.phase ≠ .pending ∧ s.execution.phase ≠ .cancelled := by
  cases execution : s.execution.execution <;> cases phase : s.execution.phase <;> cases event <;>
    simp_all [PendingActionOnce.step, PendingActionOnce.Safe]

theorem step_safe (s : State) (event : Event) (h : Safe s) : Safe (step s event) := by
  rcases h with ⟨executionSafe, gate⟩
  cases event with
  | approve decider item =>
      constructor
      · exact executionSafe
      · intro active
        intro notCancelled
        have old := gate active notCancelled
        exact ⟨approveAt_nonempty _ _ old.1, approveAt_all_true _ _ old.2⟩
  | reconcile covered =>
      constructor
      · exact executionSafe
      · intro active
        intro notCancelled
        have old := gate active notCancelled
        exact ⟨approveCovered_nonempty _ _ old.1, approveCovered_all_true _ _ old.2⟩
  | execute =>
      simp only [step]
      split
      · rename_i isReady
        constructor
        · exact PendingActionOnce.step_safe _ _ executionSafe
        · intro active notCancelled
          simp only [ready, Bool.and_eq_true] at isReady
          simpa using isReady
      · exact ⟨executionSafe, gate⟩
  | downstream downstreamEvent =>
      simp only [step]
      split
      · exact ⟨executionSafe, gate⟩
      · rename_i notStart
        constructor
        · exact PendingActionOnce.step_safe _ _ executionSafe
        · intro active notCancelled
          have old := downstream_active_was_active s downstreamEvent executionSafe notStart active notCancelled
          exact gate old.1 old.2

theorem run_safe (s : State) (events : List Event) (h : Safe s) : Safe (run s events) := by
  induction events generalizing s with
  | nil => exact h
  | cons event events ih => exact ih (step s event) (step_safe s event h)

/-- For every number of items and every finite interleaving of operator
decisions, reconciler decisions, execution attempts, and downstream pending-
action events, execution starts only after every item is approved and the
effect can return at most once. -/
theorem every_schedule_safe (items : Nat) (events : List Event) :
    Safe (run (initial items) events) :=
  run_safe _ _ (initial_safe items)

theorem effect_only_after_every_item_approved (items : Nat) (events : List Event)
    (effectRan : (run (initial items) events).execution.effects = 1) :
    (run (initial items) events).approved.isEmpty = false ∧
      (run (initial items) events).approved.all id = true := by
  have safe := every_schedule_safe items events
  rcases safe with ⟨executionSafe, gate⟩
  apply gate
  · intro pending
    cases execution : (run (initial items) events).execution.execution <;>
      simp_all [PendingActionOnce.Safe]
  · intro cancelled
    cases execution : (run (initial items) events).execution.execution <;>
      simp_all [PendingActionOnce.Safe]

theorem effect_at_most_once (items : Nat) (events : List Event) :
    (run (initial items) events).execution.effects ≤ 1 :=
  (every_schedule_safe items events).1.1

/-- Once a nonempty request is fully approved, an execution attempt followed
by the existing worker claim and effect return runs the effect exactly once. -/
theorem all_approved_executes_once (approved : List Bool)
    (nonempty : approved.isEmpty = false) (allApproved : approved.all id = true) :
    let state : State := ⟨approved, PendingActionOnce.initial⟩
    (run state [ .execute, .downstream .claim, .downstream .effectReturn ]).execution.effects = 1 := by
  simp [run, step, ready, nonempty, allApproved, PendingActionOnce.initial, PendingActionOnce.step]

/- Before the reconciler accepted already-approved items, one operator
approval made the reconciler skip the request. This is one concrete trace,
not a bounded search: both items are covered, but the request remains pending
after the old reconciler and therefore cannot start. -/
def beforeReconcile (s : State) (covered : List Nat) : State :=
  if s.approved.any id then s else step s (.reconcile covered)

theorem before_mixed_deciders_cannot_complete :
    let afterOperator := step (initial 2) (.approve .operator 0)
    let afterReconciler := beforeReconcile afterOperator [0, 1]
    let afterExecute := step afterReconciler .execute
    afterExecute.approved = [true, false] ∧
      afterExecute.execution.phase = .pending := by
  decide

end MultiItemAuthorization
end SyrusModel
