/-!
# A stack-base replay that failed validation is never published

`StackBaseFreshness#ensure_fresh!`: when the stacked child's parent moved,
pr_open replays the child onto the live parent and runs post-rebase
validation. Before `validate_or_restore!`, a failing validation raised but
left the rebased tree checked out. That tree descends from the live parent, so
the in-place rerun of pr_open found the base "fresh", skipped validation and
published the tree that had just failed it.

A checkout is a tree with the parent version it descends from and whether it
was validated (the initial head is the one every grader judged). One pr_open
pass against parent version `p` with validator outcome `v`: a tree already on
`p` is published; otherwise it is replayed, and a failing replay raises.

Proved: with the restore, every checked-out tree stays validated across any
sequence of passes, so every published tree was validated; without it, two
passes publish an unvalidated tree.
-/

namespace SyrusModel
namespace StackReplayRestore

structure Tree where
  base : Nat
  validated : Bool
  deriving DecidableEq, Repr

inductive Outcome | published (t : Tree) | raised
  deriving DecidableEq, Repr

/-- One pass. `restore` selects the fixed behaviour. -/
def pass (restore : Bool) (head : Tree) (p : Nat) (v : Bool) : Tree × Outcome :=
  if head.base = p then (head, .published head)
  else
    let replayed : Tree := ⟨p, v⟩
    if v then (replayed, .published replayed)
    else (if restore then head else replayed, .raised)

def run (restore : Bool) : Tree → List (Nat × Bool) → Tree × List Outcome
  | head, [] => (head, [])
  | head, (p, v) :: rest =>
    let (h', o) := pass restore head p v
    let (h'', os) := run restore h' rest
    (h'', o :: os)

theorem pass_keeps_validated (head : Tree) (p : Nat) (v : Bool) (h : head.validated = true) :
    (pass true head p v).1.validated = true ∧
      ∀ t, (pass true head p v).2 = .published t → t.validated = true := by
  unfold pass
  by_cases hb : head.base = p
  · simp [hb, h]
  · cases v <;> simp [hb, h]

theorem published_validated (steps : List (Nat × Bool)) :
    ∀ head : Tree, head.validated = true →
      (run true head steps).1.validated = true ∧
        ∀ t, Outcome.published t ∈ (run true head steps).2 → t.validated = true := by
  induction steps with
  | nil => intro head h; simp [run, h]
  | cons s rest ih =>
    intro head h
    obtain ⟨p, v⟩ := s
    obtain ⟨h1, h2⟩ := pass_keeps_validated head p v h
    obtain ⟨ih1, ih2⟩ := ih _ h1
    refine ⟨by simpa [run] using ih1, ?_⟩
    intro t ht
    simp only [run, List.mem_cons] at ht
    rcases ht with ht | ht
    · exact h2 t ht.symm
    · exact ih2 t ht

/-- Without the restore: validation fails, the rerun publishes the failed tree. -/
theorem without_restore_publishes_unvalidated :
    (run false ⟨0, true⟩ [(1, false), (1, true)]).2 = [.raised, .published ⟨1, false⟩] := by decide

end StackReplayRestore
end SyrusModel
