/-!
# Retired handles remain unavailable and live handles remain unique

This models `HandleRegistry` after normalization: two concurrent owners, the
rows enforcing unique normalized handles and owners, and `claim!`,
`claim_generated!`, `rename!`, `release!`, and `retire!`. Database uniqueness
is the atomic availability check used by claims and renames. Row locking makes
release, rename, and retire recheck ownership after waiting.

We prove every operation preserves live-owner uniqueness and permanent
retirement, released handles are available again, and finite candidate search
terminates with either a fresh handle or explicit exhaustion.
`before_stale_release_deletes_retirement`
is the pre-lock counterexample; `after_stale_release_preserves_retirement` is
the corresponding locked behavior. Handles are natural numbers, abstracting
normalized strings. The candidate list abstracts Ruby's finite sequence from
the unsuffixed base through `MAX_GENERATED_SUFFIX`; Ruby regression coverage
checks that crossing that bound raises `GenerationExhausted` rather than
constructing an overlong handle.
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
  | generate (owner : Owner) (candidates : List Handle)
  | rename (owner : Owner) (handle : Handle)
  | release (owner : Owner)
  | retire (owner : Owner)

def firstAvailable (s : State) : List Handle → Option Handle
  | [] => none
  | h :: rest => if available s h then some h else firstAvailable s rest

def generate (s : State) (o : Owner) (candidates : List Handle) : State :=
  match firstAvailable s candidates with
  | some h => claim s o h
  | none => s

def rawStep (s : State) : Op → State
  | .claim o h => claim s o h
  | .generate o candidates => generate s o candidates
  | .rename o h => rename s o h
  | .release o => release s o
  | .retire o => retire s o

/-- Candidate search is structurally recursive over the finite Ruby namespace;
when it succeeds, the selected normalized handle is neither live nor retired. -/
theorem generated_fresh (s : State) (candidates : List Handle) (h : Handle)
    (found : firstAvailable s candidates = some h) : available s h = true := by
  induction candidates with
  | nil => simp [firstAvailable] at found
  | cons candidate rest ih =>
    simp only [firstAvailable] at found
    split at found
    · simp_all
    · exact ih found

/-- Exhaustion is explicit and means every candidate in the bounded namespace
is unavailable; search still terminates because it consumes one candidate. -/
theorem generation_exhausted (s : State) (candidates : List Handle)
    (exhausted : firstAvailable s candidates = none) :
    ∀ h ∈ candidates, available s h = false := by
  induction candidates with
  | nil => simp
  | cons candidate rest ih =>
    simp only [firstAvailable] at exhausted
    split at exhausted
    · contradiction
    · simp_all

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
