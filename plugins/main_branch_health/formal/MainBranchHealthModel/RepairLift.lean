/-!
# A landed main-branch repair lifts the pause only for the commit it proved

Requirements: "Stale or inconclusive evidence cannot be treated as current
proof of health"; "A successful repair lifts the correct pause".

When a main-branch repair Job closes as merged, `MainHealthChangedService#
repair_landed!` records main as healthy and calls `recovered!`, which lifts
the strict-policy landing pause and releases held work. The evidence behind
that is the repair's own landing validation, which covers its merge result
(`job.landed_sha`) and nothing after it.

The declared SHA is the first readable of the live default-branch head,
`job.landed_sha`, `job.head_sha`, and the repository's last checked SHA. A
known landed commit and a readable live head that differs from it are not
declared: the live head is graded (`PollMainBranchHealthJob`) instead, and
the pause stays until that grade says so. When nothing is readable (absent,
or `"unknown"`), `repair_landed!` logs and declares nothing.

Proved: with a known landed commit, the declared commit is either the live
head equal to it or, when the live head is unreadable, the landed commit
itself, never the repair branch head (`after_declares_live_landed_or_landed`,
`after_declares_only_landed`); the fixes change declarations only where the
landed commit is known (`after_declare_was_before`); nothing is declared
exactly when nothing is readable (`unreadable_declares_nothing`).

Bug history: it first declared the live head whatever had reached main after
the repair (`before`, `later_commit_declared_healthy`), and then, with an
unreadable live head, fell back to the repair branch head instead of the
landed commit (`afterHeadFallback`, `unreadable_head_declares_fallback`).
-/

namespace MainBranchHealthModel
namespace RepairLift

inductive Action where
  /-- Declare `sha` healthy and lift the pause. -/
  | declareHealthy (sha : Nat)
  /-- Keep the pause and grade the live head. -/
  | grade
  /-- No SHA could be determined: log, keep the pause, grade nothing. -/
  | nothing
  deriving DecidableEq, Repr

structure Input where
  /-- The repair's merge result (`job.landed_sha`), if recorded. -/
  landed : Option Nat
  /-- The live default-branch head, if it could be read. -/
  live : Option Nat
  /-- `job.head_sha`, else the last checked SHA, if either is readable
      (`"unknown"` counts as unreadable). -/
  fallback : Option Nat
  deriving DecidableEq, Repr

def declareFirst : Option Nat → Action
  | some s => .declareHealthy s
  | none => .nothing

/-- The original code: the first readable of the live head and the fallback. -/
def before (i : Input) : Action :=
  declareFirst (i.live.orElse (fun _ => i.fallback))

/-- The first fix: grade a moved head, but with an unreadable live head fall
    back past the landed commit to the repair branch head. -/
def afterHeadFallback (i : Input) : Action :=
  match i.landed, i.live with
  | some l, some v => if v == l then .declareHealthy v else .grade
  | _, _ => before i

/-- `repair_landed!` now: live head, then landed commit, then the fallback. -/
def after (i : Input) : Action :=
  match i.landed, i.live with
  | some l, some v => if v == l then .declareHealthy v else .grade
  | _, _ => declareFirst ((i.live.orElse (fun _ => i.landed)).orElse (fun _ => i.fallback))

/-- The commit a declaration is justified for: the landed one, when known. -/
def justified (i : Input) (sha : Nat) : Prop := ∀ l, i.landed = some l → sha = l

theorem later_commit_declared_healthy :
    before ⟨some 1, some 2, some 0⟩ = .declareHealthy 2 ∧ ¬ justified ⟨some 1, some 2, some 0⟩ 2 := by
  refine ⟨rfl, fun h => ?_⟩
  exact absurd (h 1 rfl) (by decide)

/-- With a known landed commit, the declared commit is the live head equal to
    it, or (live head unreadable) the landed commit itself. -/
theorem after_declares_live_landed_or_landed (i : Input) (l sha : Nat) (hl : i.landed = some l)
    (h : after i = .declareHealthy sha) :
    (i.live = some sha ∧ sha = l) ∨ (i.live = none ∧ sha = l) := by
  obtain ⟨landed, live, fb⟩ := i
  simp only at hl
  subst hl
  cases live with
  | none => simp [after, declareFirst, Option.orElse] at h; simp [h]
  | some v =>
    simp only [after] at h
    by_cases hc : v = l
    · subst hc; simp at h; simp [h]
    · simp [hc] at h

/-- Was stated for a readable head only: with a known landed commit, only
    that commit is ever declared healthy. -/
theorem after_declares_only_landed (i : Input) (sha : Nat)
    (h : after i = .declareHealthy sha) : justified i sha := by
  intro l hl
  rcases after_declares_live_landed_or_landed i l sha hl h with ⟨_, e⟩ | ⟨_, e⟩ <;> exact e

/-- Was: whatever `after` declares, `before` declared too. Now: or it is the
    landed commit (the fix only changes behaviour when that is known). -/
theorem after_declare_was_before (i : Input) (sha : Nat) (h : after i = .declareHealthy sha) :
    before i = .declareHealthy sha ∨ i.landed = some sha := by
  cases hl : i.landed with
  | some l =>
    right
    rw [after_declares_only_landed i sha h l hl]
  | none =>
    left
    obtain ⟨landed, live, fb⟩ := i
    simp only at hl
    subst hl
    cases live <;> simp_all [after, before, Option.orElse]

/-- Was: nothing readable (live head and fallback) declares nothing. Now the
    landed commit is readable too: nothing is declared exactly when none of
    the three is. -/
theorem unreadable_declares_nothing (i : Input) :
    after i = .nothing ↔ i.landed = none ∧ i.live = none ∧ i.fallback = none := by
  obtain ⟨landed, live, fb⟩ := i
  cases landed <;> cases live <;> cases fb <;>
    simp [after, declareFirst, Option.orElse] <;> split <;> simp

/-- Finding (first fix): a known landed commit and an unreadable live head
    declared the fallback SHA, which need not be the landed commit. -/
theorem unreadable_head_declares_fallback :
    afterHeadFallback ⟨some 1, none, some 2⟩ = .declareHealthy 2 ∧
      ¬ justified ⟨some 1, none, some 2⟩ 2 := by
  refine ⟨rfl, fun h => ?_⟩
  exact absurd (h 1 rfl) (by decide)

/-- After: the same input declares the landed commit. -/
theorem unreadable_head_declares_landed :
    after ⟨some 1, none, some 2⟩ = .declareHealthy 1 := rfl

end RepairLift
end MainBranchHealthModel
