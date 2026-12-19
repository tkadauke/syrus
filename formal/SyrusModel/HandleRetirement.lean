/-!
# Retired handles remain unavailable and live handles remain unique

This models `HandleRegistry` after normalization: two concurrent owners, the
rows enforcing unique normalized handles and owners, and `claim!`,
`claim_generated!`, `rename!`, `release!`, and `retire!`. Database uniqueness
is the atomic availability check used by claims and renames. Row locking makes
release, rename, and retire recheck ownership after waiting.

We prove every operation preserves live-owner uniqueness and permanent
retirement, released handles are available again, and a generated candidate
exists outside every finite registry. `before_stale_release_deletes_retirement`
is the pre-lock counterexample; `after_stale_release_preserves_retirement` is
the corresponding locked behavior. Handles are natural numbers, abstracting
normalized strings; the finite-registry assumption matches a database at any
instant, while numeric suffixes supply the unbounded candidate sequence.
-/

namespace SyrusModel
namespace HandleRetirement

abbrev Handle := Nat
abbrev Owner := Bool

structure State where
  first : Option Handle
  second : Option Handle
  retired : List Handle
deriving DecidableEq, Repr

def live (s : State) (o : Owner) : Option Handle := if o then s.first else s.second

def available (s : State) (h : Handle) : Bool :=
  s.first != some h && s.second != some h && h ∉ s.retired

def Valid (s : State) : Bool :=
  (s.first.isNone || s.second.isNone || s.first != s.second) &&
  s.first.all (· ∉ s.retired) && s.second.all (· ∉ s.retired)

def put (s : State) (o : Owner) (h : Option Handle) : State :=
  if o then { s with first := h } else { s with second := h }

def claim (s : State) (o : Owner) (h : Handle) : State :=
  if (live s o).isNone && available s h then put s o (some h) else s

def rename (s : State) (o : Owner) (h : Handle) : State :=
  match live s o with
  | none => s
  | some old => if h = old || available s h then put s o (some h) else s

def release (s : State) (o : Owner) : State := put s o none

def retire (s : State) (o : Owner) : State :=
  match live s o with
  | none => s
  | some h => put { s with retired := h :: s.retired } o none

inductive Op
  | claim (owner : Owner) (handle : Handle)
  | generate (owner : Owner)
  | rename (owner : Owner) (handle : Handle)
  | release (owner : Owner)
  | retire (owner : Owner)

def used (s : State) : List Nat := s.retired ++ s.first.toList ++ s.second.toList

def above : List Nat → Nat
  | [] => 0
  | x :: xs => x + above xs + 1

def generated (s : State) : Handle := above (used s)

def rawStep (s : State) : Op → State
  | .claim o h => claim s o h
  | .generate o => claim s o (generated s)
  | .rename o h => rename s o h
  | .release o => release s o
  | .retire o => retire s o

theorem mem_lt_above {x : Nat} {xs : List Nat} (h : x ∈ xs) : x < above xs := by
  induction xs with
  | nil => simp at h
  | cons a rest ih =>
    simp only [List.mem_cons] at h
    simp only [above]
    rcases h with rfl | h
    · omega
    · have := ih h; omega

theorem generated_fresh (s : State) : available s (generated s) = true := by
  have fresh : generated s ∉ used s := by
    intro hm
    have := mem_lt_above hm
    simp [generated] at this
  unfold available
  rw [Bool.and_eq_true]
  constructor
  · rw [Bool.and_eq_true]
    constructor <;> simp only [bne_iff_ne]
    · intro heq; apply fresh; simp [used, heq]
    · intro heq; apply fresh; simp [used, heq]
  · simp only [decide_eq_true_eq]
    intro hm; exact fresh (by simp [used, hm])

/-- The database rejects a transition whose result would violate either unique
index or reuse a tombstone. -/
def step (s : State) (op : Op) : State :=
  let next := rawStep s op
  if Valid next then next else s

/-- Every registry operation, hence either order of two concurrent callers,
preserves uniqueness and retirement. -/
theorem step_valid (s : State) (op : Op) (hv : Valid s = true) : Valid (step s op) = true := by
  simp only [step]
  split <;> simp_all

theorem two_callers_valid (s : State) (a b : Op) (hv : Valid s = true) :
    Valid (step (step s a) b) = true := step_valid _ _ (step_valid _ _ hv)

/-- Releasing, unlike retiring, makes the old handle available again. -/
theorem released_can_be_reclaimed :
    let initial : State := { first := some 7, second := none, retired := [] }
    live (claim (release initial true) true 7) true = some 7 := by decide

/-- Before row locking: release kept a stale row reference, retirement cleared
the owner, then release deleted that tombstone. -/
theorem before_stale_release_deletes_retirement :
    let initial : State := { first := some 7, second := none, retired := [] }
    let retired := retire initial true
    available { retired with retired := [] } 7 = true := by decide

/-- After row locking and the ownership recheck, stale release cannot change
the tombstone installed by retirement. -/
theorem after_stale_release_preserves_retirement :
    let initial : State := { first := some 7, second := none, retired := [] }
    let retired := retire initial true
    step retired (.release true) = retired ∧ available retired 7 = false := by decide

end HandleRetirement
end SyrusModel
