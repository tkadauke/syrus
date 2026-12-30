import SyrusModel.RepairLadder

/-!
# Terminal repair selection

Mirror the decision after the planner narrows the ladder to its remaining
suffix. A spent budget or an operator-only recovery starts at the decision.
Availability abstracts the recovery and routing policies because the selector
only sees a plan (including a temporary wait) or no candidate. The first
operator ends the search, so the fixture omits subsequent consent and break
glass choices. Actor checks assume the validated, unconsented ladder.
-/

namespace SyrusModel.RepairLadder

/-- The planner skips infeasible rungs, waits on temporary blockers and stops
at the first decision. The automatic prefix is validated at construction. -/
def selectRung {Op : Type} (available : Op → Bool) : List (Rung Op) → Option (Rung Op)
  | [] => none
  | r :: rs => if r.actor = .operator || available r.op then some r else selectRung available rs

def surface {Op : Type} (r : Option (Rung Op)) : Bool :=
  r.any fun x => x.actor == .operator

theorem surface_only_at_decision {Op : Type} (r : Option (Rung Op)) :
    surface r = true ↔ ∃ x, r = some x ∧ x.actor = .operator := by
  cases r <;> simp [surface]

theorem auto_rungs_precede_operator_rungs {Op : Type} (available : Op → Bool)
    (front rest : List (Rung Op)) (r : Rung Op)
    (ha : ∀ x ∈ front, x.actor = .reconciler)
    (h : r.actor = .operator) (hs : surface (selectRung available (front ++ r :: rest)) = true) :
    selectRung available (front ++ r :: rest) = some r ∧
      ∀ x ∈ front, available x.op = false := by
  induction front with
  | nil => simp [selectRung, h]
  | cons x xs ih =>
    simp only [List.forall_mem_cons] at ha
    cases hx : available x.op with
    | true => simp [selectRung, ha.1, hx, surface] at hs
    | false =>
      simp [selectRung, ha.1, hx] at hs ⊢
      exact ih ha.2 hs

/-- Input to selection after policy, budget and recovery checks. Waiting is
a selected automatic candidate and does not consume an attempt. Only a missing
candidate can be skipped. The index identifies a variant as well as its op. -/
inductive Availability where
  | skip | wait | run
  deriving DecidableEq

def choose (states : List Availability) (start : Nat) : Option (Rung Nat) :=
  let autos := (List.range states.length).map fun i => (⟨i, .reconciler, false, .repair⟩ : Rung Nat)
  selectRung (fun i => states[i]? != some .skip)
    ((autos ++ [(⟨states.length, .operator, true, .repair⟩ : Rung Nat)]).drop (min start states.length))

/-- Each charged attempt contributes the 1-based position of its operation,
or zero for an ordinary queue replacement. The input is in launch order for
one job, definition and problem since success. Database grouping, deduplication
of preserved replacements and the retry-kind mapping are input assumptions. -/
def historyUsed (positions : List Nat) : Nat :=
  positions.foldl (fun used position => max (used + 1) position) 0

theorem relaunch_decreases (positions : List Nat) (position limit : Nat)
    (h : historyUsed positions < limit) :
    limit - historyUsed (positions ++ [position]) < limit - historyUsed positions := by
  simp only [historyUsed, List.foldl_append, List.foldl_cons, List.foldl_nil] at *
  omega

theorem skipped_prefix_spent (positions : List Nat) (position : Nat) :
    position ≤ historyUsed (positions ++ [position]) := by
  simp [historyUsed]
  omega

/-- A dedicated repair never enters automatic rung selection, even if
    its failed Run independently has a retryable classification. -/
def automaticAllowed (freshConfirmation retryable : Bool) := !freshConfirmation && retryable

theorem terminal_repair (retryable : Bool) : automaticAllowed true retryable = false := by
  simp [automaticAllowed]

end SyrusModel.RepairLadder
