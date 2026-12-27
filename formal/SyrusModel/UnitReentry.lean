/-!
# Re-entering a finished WorkUnit keeps "running holds its locks"

Finished WorkUnits are re-entrant by design: a same-attempt retry reuses the
unit (decision D1). The paths back are not uniform. `WorkUnit#block!` and
`#unblock!` set an active state (`blocked`, `queued`) on a unit of any state
without touching its locks, so a finished unit whose locks `mark_terminal!`
released can be active again without them. `AutoRetryBackoff#record!` blocks a
*failed* unit on purpose, but it first takes the definition's lock keys
(`ensure_locks!`) and does not block at all when another unit holds one; it
skips that step when the unit already holds some active lock, which the
one-bit `locked` here treats as holding all of them.

That does not break lock safety, because the only writer of `state: "running"`
on a WorkUnit is `WorkUnit#mark_running!`, and it runs `ensure_active_locks!`
first: every runtime lock key is held or the call raises `LockConflict`
(`LockAcquire.lean`). Lock-free re-entry stops short of `running`.

**Invariant `RunningHoldsLocks`:** a running unit holds every lock key it
needs. It holds initially and every transition preserves it, from *any* state,
including a re-entered terminal unit (`step_preserves`). Exceptions the code
makes on purpose and this model leaves out: definitions with
`lock_conflicts_enforced?` false, a second unit on the same Workflow (excluded
by `spec/architecture/work_unit_workflow_ownership_spec.rb`), and the
non-blocking main-branch-repair repository lock.
-/

namespace SyrusModel
namespace UnitReentry

inductive US where | queued | blocked | running | terminal deriving DecidableEq, Repr

structure Unit where
  st : US
  /-- Holds every runtime lock key it needs. -/
  locked : Bool
  deriving DecidableEq, Repr

inductive Op where
  /-- `mark_running!`; `free` = no other owner holds a key (else `LockConflict`). -/
  | markRunning (free : Bool)
  /-- `block!`; `releasesLanding` = an externally cleared reason or any block before
      the first Run (`prestart_landing_block?`, `PrestartSlot.lean`). -/
  | block (releasesLanding : Bool)
  /-- `AutoRetryBackoff#record!` on a failed unit: `ensure_locks!` then `block!`;
      `free` = no other unit holds one of its keys (else it returns without blocking). -/
  | autoRetryBackoff (free : Bool)
  | unblock
  | markTerminal
  /-- `resume_for_workflow!`: under the lineage lock, a unit that has ended is
      left ended; otherwise `mark_running!` for a running Workflow (`free` as
      there), else `ensure_active_locks!` then `unblock!`. -/
  | resumeForWorkflow (wfRunning free : Bool)
  deriving DecidableEq, Repr

def step (u : Unit) : Op → Unit
  | .markRunning free => if free then { st := .running, locked := true } else u
  | .block rel => { st := .blocked, locked := if rel then false else u.locked }
  | .autoRetryBackoff free => if free then { st := .blocked, locked := true } else u
  | .unblock => { u with st := .queued }
  | .markTerminal => { st := .terminal, locked := false }
  | .resumeForWorkflow wfRunning free =>
    if u.st = .terminal then u
    else if wfRunning then (if free then { st := .running, locked := true } else u)
    else if free then { st := .queued, locked := true } else u

def RunningHoldsLocks (u : Unit) : Prop := u.st = .running → u.locked = true

theorem step_preserves (u : Unit) (o : Op) (h : RunningHoldsLocks u) :
    RunningHoldsLocks (step u o) := by
  cases o with
  | markRunning free =>
    cases free
    · exact h
    · intro _; rfl
  | block rel => intro hs; simp [step] at hs
  | autoRetryBackoff free =>
    cases free
    · exact h
    · intro hs; simp [step] at hs
  | unblock => intro hs; simp [step] at hs
  | markTerminal => intro hs; simp [step] at hs
  | resumeForWorkflow wfRunning free =>
    intro hs
    by_cases ht : u.st = .terminal
    · simp [step, ht] at hs
    · cases wfRunning <;> cases free <;> simp_all [step, RunningHoldsLocks]

theorem run_preserves (u : Unit) (ops : List Op) (h : RunningHoldsLocks u) :
    RunningHoldsLocks (ops.foldl step u) := by
  induction ops generalizing u with
  | nil => exact h
  | cons o os ih => exact ih (step u o) (step_preserves u o h)

/-- Re-entry without locks is reachable: a finished unit passed to a plain
    `block!` (which takes no locks) is active and holds nothing... -/
theorem lockless_reentry :
    step { st := .terminal, locked := false } (.block false) = { st := .blocked, locked := false } := rfl

/-- `AutoRetryBackoff#record!` re-enters a failed unit only with its locks, and
    leaves it finished when another unit holds one. -/
theorem backoff_reentry_locked :
    step { st := .terminal, locked := false } (.autoRetryBackoff true) = { st := .blocked, locked := true } ∧
    step { st := .terminal, locked := false } (.autoRetryBackoff false) = { st := .terminal, locked := false } :=
  ⟨rfl, rfl⟩

/-- ...but no re-entered unit can reach `running` without acquiring every key. -/
theorem reentry_runs_only_locked (ops : List Op) :
    RunningHoldsLocks (ops.foldl step { st := .terminal, locked := false }) :=
  run_preserves _ ops (by intro h; cases h)

/-! ## Clearing a backoff must not end the unit under a live Workflow (F38)

`AutoRetryBackoff.record!` blocks the Workflow's unit while an auto-retry
waits; for an *in-place* step retry that Workflow is still running. When the
attempt is skipped, `clear!` defaulted to `mark_terminal!("failed")`: the unit
ended and released its locks while its Workflow kept running (parallel Steps
included), and the next `TerminalWorkflowSync` failed the Workflow — also when
the skip meant the Workflow had moved on ("source step already recovered").

**Invariant `LiveWorkflowOwned`:** while the Workflow is active, its unit is
active, and holds its locks once the Workflow runs. -/

structure WU where
  wfActive : Bool
  unit : Unit
  deriving DecidableEq, Repr

def LiveWorkflowOwned (s : WU) : Prop :=
  s.wfActive = true → s.unit.st ≠ .terminal ∧ s.unit.locked = true

/-- `clear!` before: always the terminal state. -/
def clearBefore (s : WU) : WU := { s with unit := step s.unit .markTerminal }

/-- After: terminal only once the Workflow itself is terminal; otherwise the
    unit resumes for its Workflow (`resume_for_workflow!`, which re-acquires). -/
def clearAfter (s : WU) : WU :=
  if s.wfActive then { s with unit := step s.unit (.markRunning true) } else clearBefore s

theorem clear_before_breaks :
    ¬ LiveWorkflowOwned (clearBefore ⟨true, ⟨.blocked, true⟩⟩) := by
  intro h; have := (h rfl).1; simp [clearBefore, step] at this

theorem clear_after_keeps (s : WU) : LiveWorkflowOwned (clearAfter s) := by
  cases s with
  | mk wfActive unit =>
    cases wfActive
    · intro h; simp [clearAfter, clearBefore] at h
    · intro _; simp [clearAfter, step]

/-! ## Resuming never revives a unit that ended

A caller resumed a unit from a copy read while it was blocked, after waiting
on a lock while the unit was cancelled with its Workflow: the write put the
cancelled unit back to running under a cancelled parent, a state the
reconciler repairs as `terminal_work_unit_active_children`. Deciding under the
lineage lock, from the committed row, leaves an ended unit ended. -/

theorem resume_keeps_ended (wfRunning free : Bool) (locked : Bool) :
    step { st := .terminal, locked := locked } (.resumeForWorkflow wfRunning free) =
      { st := .terminal, locked := locked } := by
  simp [step]

end UnitReentry
end SyrusModel
