/-!
# Epic lifecycle transitions

This models `Epic#complete?`, `auto_complete`, `archive` /
`close_child_jobs_on_archive!`, and `unstart` /
`restore_child_epic_blocks!`.

The child abstraction retains exactly the facts those methods inspect:
whether a Job is closed successfully, is queued without any started Run, or
has started. Archival cancellation details and the successful closure reason
of an already-closed child are outside the property; both are represented by
the child remaining closed. `actorAllowed` models `actor_can_advance?`.

Theorems are over arbitrary finite child collections. `parent` is the
within-Epic dependency relation. A valid linear chain has no self-reference,
fork, or cycle, matching `JobDependency` validation. The transitions never
change that relation, so every finite schedule preserves a valid chain.
-/

namespace SyrusModel
namespace EpicTransitions

inductive EpicState where | ready | inProgress | done | archived
  deriving DecidableEq, Repr

inductive Child where
  | held
  | queuedUnstarted
  | started
  | closedSuccess
  | closedFailure
  deriving DecidableEq, Repr

def Child.closed : Child → Bool
  | .closedSuccess | .closedFailure => true
  | _ => false

def Child.successful : Child → Bool
  | .closedSuccess => true
  | _ => false

def Child.archive : Child → Child
  | .closedSuccess => .closedSuccess
  | .closedFailure => .closedFailure
  | _ => .closedFailure

def Child.restoreBlock : Child → Child
  | .queuedUnstarted => .held
  | c => c

structure World (n : Nat) where
  epic : EpicState
  child : Fin n → Child
  /-- The sibling each child waits on, if any. -/
  parent : Fin n → Option (Fin n)

variable {n : Nat}

/-- Ruby requires a nonempty Epic and a successful close for every child. -/
def complete (s : World n) : Bool := n > 0 && (List.finRange n).all fun i => (s.child i).successful

def autoComplete (actorAllowed : Bool) (s : World n) : World n :=
  if s.epic = .inProgress && complete s && actorAllowed then { s with epic := .done } else s

def archive (s : World n) : World n :=
  { s with epic := .archived, child := fun i => (s.child i).archive }

def unstart (s : World n) : World n :=
  if s.epic = .inProgress then
    { s with epic := .ready, child := fun i => (s.child i).restoreBlock }
  else s

/-- Completion implies every child is closed (and excludes an empty Epic). -/
theorem complete_only_when_every_child_closed (s : World n) (h : complete s = true) :
    n > 0 ∧ ∀ i, (s.child i).closed = true := by
  simp only [complete, Bool.and_eq_true, decide_eq_true_eq] at h
  refine ⟨h.1, ?_⟩
  intro i
  have hs := (List.all_eq_true.mp h.2) i (List.mem_finRange i)
  cases hc : s.child i <;> simp_all [Child.successful, Child.closed]

/-- From an in-progress Epic, reaching `done` through auto-completion implies
every child was closed successfully. -/
theorem autoComplete_done_only_when_every_child_closed (actorAllowed : Bool) (s : World n)
    (hs : s.epic = .inProgress) (hd : (autoComplete actorAllowed s).epic = .done) :
    n > 0 ∧ ∀ i, (s.child i).closed = true := by
  by_cases hc : complete s = true
  · exact complete_only_when_every_child_closed s hc
  · by_cases ha : actorAllowed <;> simp [autoComplete, hs, hc, ha] at hd

theorem archive_closes_every_child (s : World n) :
    ∀ i, ((archive s).child i).closed = true := by
  intro i
  change Child.closed (Child.archive (s.child i)) = true
  cases s.child i <;> rfl

/-- Unstarting restores every queued, never-started child to its Epic block. -/
theorem unstart_restores_every_eligible_child (s : World n) (h : s.epic = .inProgress) :
    ∀ i, s.child i = .queuedUnstarted → (unstart s).child i = .held := by
  intro i hi
  simp [unstart, h, hi, Child.restoreBlock]

def hasCycleFrom (parent : Fin n → Option (Fin n)) : Nat → Fin n → List (Fin n) → Bool
  | 0, _, _ => false
  | fuel + 1, i, seen =>
    if seen.contains i then true
    else match parent i with
      | none => false
      | some j => hasCycleFrom parent fuel j (i :: seen)

/-- The constraints enforced for dependencies within a linear Epic: no child
waits on itself, no two children wait on the same child, and no dependency
path is cyclic. Each child has at most one parent by construction. -/
def IsLinearChain (parent : Fin n → Option (Fin n)) : Prop :=
  (∀ i, parent i ≠ some i) ∧
  (∀ i j k, parent i = some k → parent j = some k → i = j) ∧
  (∀ i, hasCycleFrom parent (n + 1) i [] = false)

theorem autoComplete_preserves_chain (actorAllowed : Bool) (s : World n)
    (h : IsLinearChain s.parent) : IsLinearChain (autoComplete actorAllowed s).parent := by
  simp only [autoComplete]
  split <;> assumption

theorem archive_preserves_chain (s : World n) (h : IsLinearChain s.parent) :
    IsLinearChain (archive s).parent := h

theorem unstart_preserves_chain (s : World n) (h : IsLinearChain s.parent) :
    IsLinearChain (unstart s).parent := by
  simp only [unstart]
  split <;> assumption

inductive Op where
  | autoComplete (actorAllowed : Bool)
  | archive
  | unstart

def apply (s : World n) : Op → World n
  | .autoComplete actorAllowed => autoComplete actorAllowed s
  | .archive => archive s
  | .unstart => unstart s

def run : List Op → World n → World n
  | [], s => s
  | op :: ops, s => run ops (apply s op)

theorem apply_keeps_parent (op : Op) (s : World n) : (apply s op).parent = s.parent := by
  cases op <;> simp only [apply, autoComplete, archive, unstart]
  all_goals split <;> rfl

/-- Every finite schedule of the modelled transitions preserves the child's
linear dependency chain. -/
theorem every_schedule_preserves_chain (ops : List Op) (s : World n)
    (h : IsLinearChain s.parent) : IsLinearChain (run ops s).parent := by
  have hp : ∀ (ops : List Op) (s : World n), (run ops s).parent = s.parent := by
    intro scheduled initial
    induction scheduled generalizing initial with
    | nil => rfl
    | cons op rest ih =>
      calc
        (run (op :: rest) initial).parent = (run rest (apply initial op)).parent := rfl
        _ = (apply initial op).parent := ih (apply initial op)
        _ = initial.parent := apply_keeps_parent op initial
  rw [hp ops s]
  exact h

end EpicTransitions
end SyrusModel
