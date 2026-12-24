import MonitorsModel.ScriptOutcome

/-!
# Teardown runs on every path out of a run and never decides it

A monitor definition may declare teardown steps (DOC-49 4). The runner
(`executeRun`, runner/lib/execute_run.mjs) runs the main steps, then the
teardown steps whatever happened to the main ones, in a `try`/`finally`: they
passed, one failed or timed out, a script crashed, or the run was asked to
stop. Teardown results are recorded in their own phase. `RunnerApi#finish`
decides the run from the main phase alone (`Run#no_failing_results?`), so a
failing teardown is recorded but never changes the outcome of the run.

The model runs the same loop over the outcome each main step would produce, and
the point at which the run is asked to stop (`cancelAt`: the reply to the
recording of step `i` says so). A step after a failure or a stop request is
`skipped`.

Proved here:

* every teardown step is recorded, on every path (`teardown_always_runs`),
  including a run that is stopped (`teardown_runs_after_cancel`) and one whose
  main steps failed (`teardown_runs_after_failure`);
* the decision of the run does not depend on the outcomes of its teardown steps
  (`teardown_never_changes_outcome`), so a failing teardown never fails a
  passing run (`failing_teardown_keeps_pass`) and a passing one never rescues
  a failed run (`passing_teardown_keeps_failure`);
* a main step that fails is recorded as it is, and nothing after it runs
  (`steps_after_failure_skipped`).
-/

namespace MonitorsModel
namespace Teardown

open ScriptOutcome

/-- How a run ends, as `RunnerApi#finish` records it. -/
inductive Decision where
  | passed | failed | cancelled
  deriving DecidableEq, Repr

/-- The runner's state while it works through the main steps. -/
structure Progress where
  failed : Bool
  cancel : Bool
  recorded : List Outcome
  index : Nat

/-- One main step: skipped once an earlier step failed or the run was asked to
stop, otherwise it produces `o`. Recording it may carry the request to stop. -/
def stepMain (cancelAt : Option Nat) (p : Progress) (o : Outcome) : Progress :=
  let r := if p.cancel || p.failed then Outcome.skipped else o
  { failed := p.failed || isFailing r
    cancel := p.cancel || (cancelAt == some p.index)
    recorded := p.recorded ++ [r]
    index := p.index + 1 }

/-- The main loop of `executeRun`. -/
def runMain (cancelAt : Option Nat) (mains : List Outcome) : Progress :=
  mains.foldl (stepMain cancelAt) ⟨false, false, [], 0⟩

/-- What a run records: the main results, the teardown results and whether it
finishes as `cancelled`. -/
structure Recorded where
  main : List Outcome
  teardown : List Outcome
  cancelled : Bool

/-- `executeRun`: the main steps, then every teardown step, whatever happened. -/
def execute (mains tds : List Outcome) (cancelAt : Option Nat) : Recorded :=
  let p := runMain cancelAt mains
  { main := p.recorded, teardown := tds, cancelled := p.cancel }

/-- `RunnerApi#finish`: a stopped run is cancelled, otherwise it is failed when
a main result fails and passed when none does. Only the main phase counts. -/
def decide (r : Recorded) : Decision :=
  if r.cancelled then .cancelled
  else if r.main.any isFailing then .failed
  else .passed

theorem teardown_always_runs (mains tds : List Outcome) (cancelAt : Option Nat) :
    (execute mains tds cancelAt).teardown.length = tds.length := by
  simp [execute]

theorem teardown_runs_after_cancel (mains tds : List Outcome) (n : Nat)
    (_h : (execute mains tds (some n)).cancelled = true) :
    (execute mains tds (some n)).teardown = tds := by
  simp [execute]

theorem teardown_runs_after_failure (mains tds : List Outcome) (cancelAt : Option Nat)
    (_h : (execute mains tds cancelAt).main.any isFailing = true) :
    (execute mains tds cancelAt).teardown = tds := by
  simp [execute]

/-- The outcome of the run is the same whatever the teardown steps did. -/
theorem teardown_never_changes_outcome (mains tds₁ tds₂ : List Outcome) (cancelAt : Option Nat) :
    decide (execute mains tds₁ cancelAt) = decide (execute mains tds₂ cancelAt) := by
  simp [decide, execute]

theorem failing_teardown_keeps_pass (mains tds : List Outcome) (cancelAt : Option Nat)
    (h : decide (execute mains [] cancelAt) = .passed) :
    decide (execute mains tds cancelAt) = .passed := by
  rw [teardown_never_changes_outcome mains tds [] cancelAt]
  exact h

theorem passing_teardown_keeps_failure (mains tds : List Outcome) (cancelAt : Option Nat)
    (h : decide (execute mains [] cancelAt) = .failed) :
    decide (execute mains tds cancelAt) = .failed := by
  rw [teardown_never_changes_outcome mains tds [] cancelAt]
  exact h

/-- Once a step has failed, every later step is recorded as skipped. -/
theorem steps_after_failure_skipped (cancelAt : Option Nat) (p : Progress) (o : Outcome)
    (h : p.failed = true) : (stepMain cancelAt p o).recorded = p.recorded ++ [Outcome.skipped] := by
  simp [stepMain, h]

end Teardown
end MonitorsModel
