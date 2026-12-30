/-!
# Inline drive: every held Run is driven or handed back

While a RunJob drives a Workflow, `Run#enqueue_run_job` does not enqueue the
Runs the dispatcher creates for that Workflow: the driver is to run its
successor itself. The driver runs at most one of them. Before the fix the rest
had no queue job at all -- the reconciler re-enqueued ~15 a day, each about two
minutes late -- and a driver yielding on SIGTERM left even its chosen successor
"to be re-enqueued by the reaper".

The model: a driver step creates `held` Runs; the driver then picks at most one
(`pick`) and may be shutting down. A Run is *owned* when it has a queue job or
it is the Run this driver will run next. The pick abstracts all eligibility
checks, including local capability and storage. A rejected successor is
handed back immediately and removed from the held set, equivalent here to
a held Run with no pick. BreakGlass models the local eligibility guard.

At the failure boundary, candidate is the result of held_successor on a
stable snapshot. It is absent for a missing or terminal Workflow, an empty
held set or no matching successor. Otherwise it is the first non-distributed
Run found by walking the refreshed chain and considering the latest queued
held Run at each step. We abstract this database walk because the property
concerns what happens after discovery, for every possible result. Assume
successful queue writes and no concurrent changes between the failure
accounting and handoff reads. The local flag combines the placement and
other inline admission checks. Shutdown is checked separately.
-/

namespace SyrusModel
namespace InlineHandoff

structure StepEnd where
  held : List Nat
  pick : Option Nat
  shutdown : Bool
  deriving DecidableEq, Repr

/-- The Run the driver will run next. -/
def driven (s : StepEnd) : Option Nat := if s.shutdown then none else s.pick

/-- Before: nothing is enqueued at the step boundary. -/
def enqueuedBefore (_ : StepEnd) : List Nat := []

/-- After: every held Run except the one driven is handed back. -/
def enqueuedAfter (s : StepEnd) : List Nat := s.held.filter (fun r => some r ≠ driven s)

def owned (enqueued : StepEnd → List Nat) (s : StepEnd) (r : Nat) : Prop :=
  r ∈ enqueued s ∨ driven s = some r

/-- Every held Run is owned. -/
def AllOwned (enqueued : StepEnd → List Nat) : Prop :=
  ∀ s r, r ∈ s.held → owned enqueued s r

/-- No Run is both queued and driven (no duplicate execution). -/
def NoDouble (enqueued : StepEnd → List Nat) : Prop :=
  ∀ s r, r ∈ enqueued s → driven s ≠ some r

/-- Failure accounting observes the continuation before selecting a worker. -/
def continued (candidate : Option Nat) : Bool := candidate.isSome

def handoff (held : List Nat) (candidate : Option Nat) (canRunHere shutdown : Bool) : StepEnd :=
  ⟨held, if canRunHere then candidate else none, shutdown⟩

/-- A recovery handed back to the queue still counts as a continuation. -/
theorem remote_recovery (held : List Nat) (candidate : Option Nat) (shutdown : Bool)
    (r : Nat) (found : candidate = some r) (heldHere : r ∈ held) :
    continued candidate = true ∧
    driven (handoff held candidate false shutdown) = none ∧
    r ∈ enqueuedAfter (handoff held candidate false shutdown) := by
  subst candidate
  simp [continued, handoff, driven, enqueuedAfter, heldHere]

theorem before_loses : ¬ AllOwned enqueuedBefore := by
  intro h
  have := h ⟨[1, 2], some 1, false⟩ 2 (by decide)
  simp [owned, enqueuedBefore, driven] at this

theorem before_loses_on_shutdown : ¬ AllOwned enqueuedBefore := by
  intro h
  have := h ⟨[1], some 1, true⟩ 1 (by decide)
  simp [owned, enqueuedBefore, driven] at this

theorem after_all_owned : AllOwned enqueuedAfter := by
  intro s r hr
  unfold owned enqueuedAfter
  by_cases hd : driven s = some r
  · exact Or.inr hd
  · left
    exact List.mem_filter.mpr ⟨hr, by
      simp only [ne_eq, decide_not, Bool.not_eq_true', decide_eq_false_iff_not]
      exact fun h => hd h.symm⟩

theorem after_no_double : NoDouble enqueuedAfter := by
  intro s r hr hd
  unfold enqueuedAfter at hr
  have := (List.mem_filter.mp hr).2
  simp [hd] at this

end InlineHandoff
end SyrusModel
