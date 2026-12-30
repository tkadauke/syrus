import SyrusModel.Kernel.Basic

/-!
# DOC-44 Phase 1 kernel: terminal cleanup, diagnose and reconcile

The terminal-cleanup family of the reconciler, as pure functions:

| issue | repair | Ruby |
| --- | --- | --- |
| `activeRunUnderTerminalWorkflow` | cancel the Run | `CancelTerminalWorkflowActiveDescendants` |
| `activeStepUnderTerminalWorkflow` | cancel the Step | same |
| `activeRunOnTerminalStep` | skip the Run | `classify_active_runs_on_terminal_steps` |
| `activeUnitBehindTerminalWorkflow` | the unit takes the Workflow's outcome | `WorkUnits::TerminalWorkflowSync` |
| `lockOfInactiveUnit` | release the lock | `classify_terminal_work_units_with_active_locks` |

A `blocked` Workflow is terminal, but a unit whose Workflow holds its Job
stays active (DOC-44): the unit-sync repair skips it. A `blocked` *auxiliary*
Workflow (an `implemented_state_compatible?` trigger kind, such as a visual
diff) does not hold its Job, so `TerminalWorkflowSync` retires its unit as
failed and its locks go with it (`unitOutcome`).

An active Run under a finished Workflow is cancelled; an active Run on a
finished Step of a live Workflow is skipped (`skip_obsolete_run`). Phase 2
differential testing found the second rule missing from the first kernel.

On a failed Workflow the stale Steps are the running ones plus any active
review-publication Step whose Run already failed; cleanup *fails* that
publication Step (so a retry resumes from it) and cancels the others
(`cancel_active_descendants!`, `preserve_publication_failure_during_terminal_cleanup?`).

Steps and Runs `awaiting_answer` are neither active nor terminal. They never
make cleanup fire, but when it fires for their Workflow (`wfCleanup`) it
cancels them too (`stepRetired`, `runRetired`) -- except a Run awaiting an
answer on a preserved publication Step, which the active-only compare-and-set
leaves alone. A terminal Workflow whose only leftovers await an answer is
therefore a fixed point of reconciliation (`Examples.awaitingAnswerOnlyIsFixedPoint`).

Proved here:

* `diagnose_reconcile`: reconciliation leaves none of its own issues behind;
* `reconcile_idem`: reconciling twice is reconciling once (DOC-44, "Applying
  the same repair twice is a no-op after the first successful application",
  "repeated reconciliation reaches a fixed point");
* `reconcile_workflows`, `reconcile_intents`: the repairs never touch Workflow
  or intent state (their scope);
* `wfCleanup_reconcile`: after reconciliation no Workflow has cleanup left to
  fire, which is what makes the conditional `awaiting_answer` retirement
  idempotent.
-/

namespace SyrusModel
namespace Kernel

/-- The unit outcome a finished Workflow implies (`TerminalWorkflowSync`); `none`
    for non-terminal Workflows and for a `blocked` Workflow that holds its Job
    (its unit stays active and recoverable). A `blocked` auxiliary Workflow
    (`implemented_state_compatible?` trigger kind) retires its unit as failed. -/
def unitOutcome (x : Workflow) : Option UnitState :=
  match x.state with
  | .succeeded => some .succeeded
  | .failed => some .failed
  | .cancelled => some .cancelled
  | .blocked => if x.implementedStateCompatible then some .failed else none
  | _ => none

namespace World

/-- The Run's Step has finished (`Step#terminal?`: not queued, running or
    awaiting an answer). -/
def runStepTerminal (w : World) (r : Run) : Bool :=
  match w.steps.find? (·.id == r.step) with
  | some s => s.state.terminal
  | none => false

/-- Terminal cleanup touches the Run: it is active and its Workflow or its Step
    has finished. -/
def runStale (w : World) (r : Run) : Bool :=
  r.state.active && (w.runWorkflowTerminal r || w.runStepTerminal r)

/-- Cancelled under a finished Workflow, otherwise skipped as obsolete. -/
def runTarget (w : World) (r : Run) : RunState :=
  if w.runWorkflowTerminal r then .cancelled else .skipped

/-- The Workflow a Run belongs to, through its Step. -/
def runWorkflow? (w : World) (r : Run) : Option Id :=
  (w.steps.find? (·.id == r.step)).map (·.workflow)

/-- Live Runs on a terminal Workflow, through the same Step join as Workflow#runs.
    Only terminal Workflows can supply a unit outcome. -/
def busyTerminal (w : World) (wf : Id) : Bool :=
  w.runs.any fun r => r.state.active && w.runWorkflowTerminal r && w.runWorkflow? r == some wf

/-- The terminal Workflow has descendants cleanup must retire
    (`classify_terminal_workflows_with_active_descendants`: a stale Step or an
    active Run), so `CancelTerminalWorkflowActiveDescendants` fires for it. -/
def wfCleanup (w : World) (wf : Id) : Bool :=
  w.steps.any (fun s => s.workflow == wf && w.stepStale s) ||
  w.busyTerminal wf

/-- Cleanup of a failed Workflow fails a stale publication Step instead of
    cancelling it (`preserve_publication_failure_during_terminal_cleanup?`). -/
def preservedPublication (w : World) (s : Step) : Bool :=
  w.workflowState? s.workflow == some .failed && w.stepPublicationFailure s

def stepTarget (w : World) (s : Step) : StepState :=
  if w.preservedPublication s then .failed else .cancelled

/-- When cleanup fires for a Workflow it also cancels its Steps parked on an
    operator question (`cancel_active_descendants!` adds `awaiting_answer`
    Steps to its scope), though it never fires for them alone. -/
def stepRetired (w : World) (s : Step) : Bool :=
  s.state == .awaitingAnswer && w.wfCleanup s.workflow

/-- Likewise for Runs awaiting an answer, except on a preserved publication
    Step: those Runs are cancelled by a compare-and-set that only matches
    queued or running rows (`cancel_columns_if_active!`), so they stay. -/
def runRetired (w : World) (r : Run) : Bool :=
  r.state == .awaitingAnswer &&
  match w.steps.find? (·.id == r.step) with
  | some s => w.wfCleanup s.workflow && !w.preservedPublication s
  | none => false

def fixRun (w : World) (r : Run) : Run :=
  if w.runStale r then { r with state := w.runTarget r }
  else if w.runRetired r then { r with state := .cancelled }
  else r

def fixStep (w : World) (s : Step) : Step :=
  if w.stepStale s then { s with state := w.stepTarget s }
  else if w.stepRetired s then { s with state := .cancelled }
  else s

/-- Outcome after descendant cleanup. The fixed point combines two Ruby passes.
    The snapshot checks below model the first pass, and
    `unitTarget_after_cleanup` justifies using this outcome in the second. -/
def settledTarget (w : World) (u : Unit) : Option UnitState :=
  if u.state.active then
    match u.workflow with
    | some wf => (w.workflow? wf).bind unitOutcome
    | none => none
  else none

def fixUnit (w : World) (u : Unit) : Unit :=
  match w.settledTarget u with
  | some st => { u with state := st }
  | none => u

/-- A lock survives if its holder is active after the unit sync. -/
def settledLockKeep (w : World) (l : Lock) : Bool :=
  match w.units.find? (·.id == l.unit) with
  | some u => (w.fixUnit u).state.active
  | none => false

def unitBusy (w : World) (u : Unit) : Bool :=
  u.workflow.any w.busyTerminal

def unitTarget (w : World) (u : Unit) : Option UnitState :=
  if w.unitBusy u then none else w.settledTarget u

/-- A read-side sync leaves active ownership intact while descendants run. -/
def lockKeep (w : World) (l : Lock) : Bool :=
  w.settledLockKeep l ||
    (w.units.find? (·.id == l.unit)).any (fun u => u.state.active && w.unitBusy u)

theorem live_holder_retained (w : World) (u : Unit) (l : Lock)
    (owner : w.units.find? (·.id == l.unit) = some u)
    (active : u.state.active = true) (busy : w.unitBusy u = true) :
    w.unitTarget u = none ∧ w.lockKeep l = true := by
  simp [unitTarget, lockKeep, owner, active, busy, Option.any]

def afterDescendants (w : World) : World :=
  { w with runs := w.runs.map w.fixRun, steps := w.steps.map w.fixStep }

def reconcile (w : World) : World :=
  { w with
    runs := w.runs.map w.fixRun
    steps := w.steps.map w.fixStep
    units := w.units.map w.fixUnit
    locks := w.locks.filter w.settledLockKeep }

/-! ## Issues -/

inductive Issue where
  | activeRunUnderTerminalWorkflow (run : Id)
  | activeRunOnTerminalStep (run : Id)
  | activeStepUnderTerminalWorkflow (step : Id)
  | activeUnitBehindTerminalWorkflow (unit : Id) (target : UnitState)
  | lockOfInactiveUnit (key : String)
  deriving DecidableEq, Repr

def runIssue (w : World) (r : Run) : Option Issue :=
  if w.runStale r then
    some (if w.runWorkflowTerminal r then .activeRunUnderTerminalWorkflow r.id else .activeRunOnTerminalStep r.id)
  else none

def diagnose (w : World) : List Issue :=
  w.runs.filterMap w.runIssue ++
  (w.steps.filter (fun s => w.stepStale s)).map (Issue.activeStepUnderTerminalWorkflow ·.id) ++
  w.units.filterMap (fun u => (w.unitTarget u).map (Issue.activeUnitBehindTerminalWorkflow u.id)) ++
  (w.locks.filter (fun l => !w.lockKeep l)).map (Issue.lockOfInactiveUnit ·.key)

/-! ## What reconcile preserves -/

@[simp] theorem reconcile_workflows (w : World) : w.reconcile.workflows = w.workflows := rfl
@[simp] theorem reconcile_intents (w : World) : w.reconcile.intents = w.intents := rfl

theorem reconcile_workflowState? (w : World) (id : Id) :
    w.reconcile.workflowState? id = w.workflowState? id := rfl

theorem reconcile_workflow? (w : World) (id : Id) :
    w.reconcile.workflow? id = w.workflow? id := rfl

theorem fixStep_id (w : World) (s : Step) : (w.fixStep s).id = s.id := by
  unfold fixStep; split <;> (try split) <;> rfl

theorem fixStep_workflow (w : World) (s : Step) : (w.fixStep s).workflow = s.workflow := by
  unfold fixStep; split <;> (try split) <;> rfl

theorem fixStep_publication (w : World) (s : Step) : (w.fixStep s).publication = s.publication := by
  unfold fixStep; split <;> (try split) <;> rfl

theorem fixRun_step (w : World) (r : Run) : (w.fixRun r).step = r.step := by
  unfold fixRun; split <;> (try split) <;> rfl

theorem fixUnit_id (w : World) (u : Unit) : (w.fixUnit u).id = u.id := by
  unfold fixUnit; split <;> rfl

theorem fixUnit_workflow (w : World) (u : Unit) : (w.fixUnit u).workflow = u.workflow := by
  unfold fixUnit; split <;> rfl

theorem runTarget_inactive (w : World) (r : Run) : (w.runTarget r).active = false := by
  unfold runTarget; split <;> rfl

theorem runTarget_ne_failed (w : World) (r : Run) : (w.runTarget r == .failed) = false := by
  unfold runTarget; split <;> rfl

/-- Cleanup neither creates nor removes failed Runs. -/
theorem fixRun_failed (w : World) (r : Run) : ((w.fixRun r).state == .failed) = (r.state == .failed) := by
  unfold fixRun
  by_cases h1 : w.runStale r = true
  · simp only [h1, ite_true]
    have ha : r.state.active = true := by unfold runStale at h1; simp_all
    rw [runTarget_ne_failed]
    cases hs : r.state <;> simp_all [RunState.active]
  · simp only [h1, ite_false, Bool.false_eq_true]
    by_cases h2 : w.runRetired r = true
    · simp only [h2, ite_true]
      have : r.state = .awaitingAnswer := by unfold runRetired at h2; simp_all
      rw [this]; rfl
    · simp [h2]

theorem stepHasFailedRun_reconcile (w : World) (s : Step) :
    w.reconcile.stepHasFailedRun s = w.stepHasFailedRun s := by
  show (w.runs.map w.fixRun).any _ = w.runs.any _
  rw [List.any_map]
  congr 1; funext r
  simp only [Function.comp, fixRun_step, fixRun_failed]

theorem stepStale_reconcile (w : World) (s : Step) : w.reconcile.stepStale s = w.stepStale s := by
  simp only [stepStale, stepPublicationFailure, stepHasFailedRun_reconcile, reconcile_workflowState?]

theorem preservedPublication_reconcile (w : World) (s : Step) :
    w.reconcile.preservedPublication s = w.preservedPublication s := by
  simp only [preservedPublication, stepPublicationFailure, stepHasFailedRun_reconcile,
    reconcile_workflowState?]

theorem stepWorkflowTerminal_reconcile (w : World) (s : Step) :
    w.reconcile.stepWorkflowTerminal s = w.stepWorkflowTerminal s := rfl

theorem stepWorkflowTerminal_fixStep (w w' : World) (s : Step) :
    w'.stepWorkflowTerminal (w.fixStep s) = w'.stepWorkflowTerminal s := by
  simp [stepWorkflowTerminal, fixStep_workflow]

theorem find?_fixStep (w : World) (id : Id) :
    (w.steps.map w.fixStep).find? (·.id == id) = (w.steps.find? (·.id == id)).map w.fixStep := by
  have hp : ((fun x : Step => x.id == id) ∘ w.fixStep) = (fun x => x.id == id) := by
    funext s; simp [Function.comp, fixStep_id]
  rw [List.find?_map, hp]

theorem runWorkflowTerminal_reconcile (w : World) (r : Run) :
    w.reconcile.runWorkflowTerminal r = w.runWorkflowTerminal r := by
  unfold runWorkflowTerminal
  show (match (w.steps.map w.fixStep).find? (·.id == r.step) with
    | some s => w.reconcile.stepWorkflowTerminal s | none => false) = _
  rw [find?_fixStep]
  cases w.steps.find? (·.id == r.step) with
  | none => rfl
  | some s =>
    show w.reconcile.stepWorkflowTerminal (w.fixStep s) = w.stepWorkflowTerminal s
    rw [stepWorkflowTerminal_fixStep, stepWorkflowTerminal_reconcile]

theorem runWorkflowTerminal_fixRun (w w' : World) (r : Run) :
    w'.runWorkflowTerminal (w.fixRun r) = w'.runWorkflowTerminal r := by
  simp [runWorkflowTerminal, fixRun_step]

/-! ## Each fix is idempotent against the reconciled world -/

/-- Only an active Step can be stale. -/
theorem stepStale_inactive (w : World) (s : Step) (h : s.state.active = false) : w.stepStale s = false := by
  unfold stepStale stepPublicationFailure
  have hr : (s.state == .running) = false := by
    cases hs : s.state <;> simp_all [StepState.active]
  cases w.workflowState? s.workflow with
  | none => rfl
  | some st => cases st <;> simp [h, hr]

theorem stepStale_fixStep_workflow (w w' : World) (s : Step) (st : StepState) :
    w'.stepStale { w.fixStep s with state := st } = w'.stepStale { s with state := st } := by
  simp [stepStale, stepPublicationFailure, stepHasFailedRun, fixStep_workflow, fixStep_id,
    fixStep_publication]

theorem stepStale_cancelled (w : World) (s : Step) : w.stepStale { s with state := .cancelled } = false :=
  stepStale_inactive w _ rfl

theorem stepTarget_inactive (w : World) (s : Step) : (w.stepTarget s).active = false := by
  unfold stepTarget; split <;> rfl

theorem fixStep_pos (w : World) {s : Step} (h : w.stepStale s = true) :
    w.fixStep s = { s with state := w.stepTarget s } := by simp [fixStep, h]

theorem fixStep_neg (w : World) {s : Step} (h : ¬ w.stepStale s = true) (h' : ¬ w.stepRetired s = true) :
    w.fixStep s = s := by simp [fixStep, h, h']

theorem fixRun_pos (w : World) {r : Run} (h : w.runStale r = true) :
    w.fixRun r = { r with state := w.runTarget r } := by simp [fixRun, h]

theorem fixRun_neg (w : World) {r : Run} (h : ¬ w.runStale r = true) (h' : ¬ w.runRetired r = true) :
    w.fixRun r = r := by simp [fixRun, h, h']

theorem stepStale_terminal (w : World) (s : Step) (h : w.stepStale s = true) : w.stepWorkflowTerminal s = true := by
  unfold stepStale at h
  unfold stepWorkflowTerminal
  cases hw : w.workflowState? s.workflow with
  | none => simp [hw] at h
  | some st => cases st <;> simp_all [WorkflowState.terminal]

/-- Cleanup only fires for a finished Workflow. -/
theorem wfCleanup_terminal (w : World) (wf : Id) (h : w.wfCleanup wf = true) :
    (match w.workflowState? wf with | some st => st.terminal | none => false) = true := by
  unfold wfCleanup busyTerminal at h
  rcases Bool.or_eq_true_iff.mp h with h | h
  · obtain ⟨s, _, hs⟩ := List.any_eq_true.mp h
    simp only [Bool.and_eq_true, beq_iff_eq] at hs
    have := stepStale_terminal w s hs.2
    unfold stepWorkflowTerminal at this
    rw [← hs.1]; exact this
  · obtain ⟨r, _, hr⟩ := List.any_eq_true.mp h
    simp only [Bool.and_eq_true, beq_iff_eq] at hr
    obtain ⟨⟨_, ht⟩, hwf⟩ := hr
    unfold runWorkflowTerminal at ht
    unfold runWorkflow? at hwf
    cases hf : w.steps.find? (·.id == r.step) with
    | none => simp [hf] at ht
    | some s =>
      simp only [hf, Option.map_some, Option.some.injEq] at ht hwf
      unfold stepWorkflowTerminal at ht
      rw [← hwf]; exact ht

theorem stepRetired_terminal (w : World) (s : Step) (h : w.stepRetired s = true) :
    w.stepWorkflowTerminal s = true := by
  unfold stepRetired at h
  simp only [Bool.and_eq_true] at h
  exact wfCleanup_terminal w s.workflow h.2

theorem runRetired_terminal (w : World) (r : Run) (h : w.runRetired r = true) :
    w.runWorkflowTerminal r = true := by
  unfold runRetired at h
  unfold runWorkflowTerminal
  simp only [Bool.and_eq_true] at h
  obtain ⟨_, h⟩ := h
  cases hf : w.steps.find? (·.id == r.step) with
  | none => simp [hf] at h
  | some s =>
    simp only [hf, Bool.and_eq_true] at h
    exact wfCleanup_terminal w s.workflow h.1

/-- While the Run's Workflow is live, cleanup leaves its Step alone, so whether
    the Step has finished is the same before and after. -/
theorem runStepTerminal_reconcile_of_live (w : World) {r : Run} (h : w.runWorkflowTerminal r = false) :
    w.reconcile.runStepTerminal r = w.runStepTerminal r := by
  unfold runStepTerminal
  show (match (w.steps.map w.fixStep).find? (·.id == r.step) with
    | some s => s.state.terminal | none => false) = _
  rw [find?_fixStep]
  unfold runWorkflowTerminal at h
  cases hf : w.steps.find? (·.id == r.step) with
  | none => rfl
  | some s =>
    simp only [hf] at h
    have hs : ¬ w.stepStale s = true := fun hc => by
      rw [stepStale_terminal w s hc] at h; exact Bool.noConfusion h
    have hs' : ¬ w.stepRetired s = true := fun hc => by
      rw [stepRetired_terminal w s hc] at h; exact Bool.noConfusion h
    simp only [Option.map_some]
    rw [fixStep_neg w hs hs']

theorem runStale_reconcile_neg (w : World) {r : Run} (h : ¬ w.runStale r = true) :
    w.reconcile.runStale r = false := by
  unfold runStale at h ⊢
  cases ha : r.state.active with
  | false => rfl
  | true =>
    rw [ha] at h
    have hw : w.runWorkflowTerminal r = false := by
      cases hw : w.runWorkflowTerminal r <;> simp_all
    have hs : w.runStepTerminal r = false := by
      cases hs : w.runStepTerminal r <;> simp_all
    rw [runWorkflowTerminal_reconcile, hw, runStepTerminal_reconcile_of_live w hw, hs]; rfl

theorem runStale_target (w w' : World) (r : Run) : w'.runStale { r with state := w.runTarget r } = false := by
  simp [runStale, runTarget_inactive]

theorem fixRun_clean (w : World) (r : Run) : ¬ w.reconcile.runStale (w.fixRun r) = true := by
  by_cases h : w.runStale r = true
  · rw [fixRun_pos w h, runStale_target]; simp
  · by_cases h' : w.runRetired r = true
    · have he : w.fixRun r = { r with state := .cancelled } := by simp [fixRun, h, h']
      rw [he]; simp [runStale, RunState.active]
    · rw [fixRun_neg w h h', runStale_reconcile_neg w h]; simp

theorem fixStep_clean (w : World) (s : Step) : ¬ w.reconcile.stepStale (w.fixStep s) = true := by
  rw [stepStale_reconcile]
  by_cases h : w.stepStale s = true
  · rw [fixStep_pos w h, stepStale_inactive w _ (stepTarget_inactive w s)]; simp
  · by_cases h' : w.stepRetired s = true
    · simp only [fixStep, h, h', ite_true, ite_false, Bool.false_eq_true]
      rw [stepStale_cancelled]; simp
    · rw [fixStep_neg w h h']; exact h

/-- After reconciliation no Workflow has cleanup left to fire. -/
theorem wfCleanup_reconcile (w : World) (wf : Id) : w.reconcile.wfCleanup wf = false := by
  unfold wfCleanup busyTerminal
  have hs : (w.steps.map w.fixStep).any (fun s => s.workflow == wf && w.reconcile.stepStale s) = false := by
    rw [List.any_eq_false]
    intro s hs
    obtain ⟨s0, _, rfl⟩ := List.mem_map.mp hs
    have := fixStep_clean w s0
    simp_all
  have hr : (w.runs.map w.fixRun).any (fun r => r.state.active && w.reconcile.runWorkflowTerminal r &&
      w.reconcile.runWorkflow? r == some wf) = false := by
    rw [List.any_eq_false]
    intro r hr
    obtain ⟨r0, _, rfl⟩ := List.mem_map.mp hr
    have := fixRun_clean w r0
    unfold runStale at this
    simp only [Bool.and_eq_true, Bool.or_eq_true, not_and, not_or] at this ⊢
    intro ⟨ha, ht⟩ _
    exact (this ha).1 ht
  show ((w.steps.map w.fixStep).any _ || (w.runs.map w.fixRun).any _) = false
  rw [hs, hr]; rfl

theorem busyTerminal_reconcile (w : World) (wf : Id) :
    w.reconcile.busyTerminal wf = false := by
  have h := wfCleanup_reconcile w wf
  unfold wfCleanup at h
  exact (Bool.or_eq_false_iff.mp h).2

theorem unitBusy_reconcile (w : World) (u : Unit) : w.reconcile.unitBusy u = false := by
  unfold unitBusy
  cases u.workflow <;> simp [Option.any, busyTerminal_reconcile]

theorem unitTarget_after_cleanup (w : World) (u : Unit) :
    w.afterDescendants.unitTarget u = w.settledTarget u := by
  have h : w.afterDescendants.unitBusy u = false := unitBusy_reconcile w u
  simp [unitTarget, h]
  rfl

theorem lockKeep_after_cleanup (w : World) (l : Lock) :
    w.afterDescendants.lockKeep l = w.settledLockKeep l := by
  have h : w.afterDescendants.unitBusy = fun _ => false := funext (unitBusy_reconcile w)
  unfold lockKeep
  rw [h]
  cases w.afterDescendants.units.find? (·.id == l.unit) <;> simp [Option.any] <;> rfl

theorem fixStep_idem (w : World) (s : Step) : w.reconcile.fixStep (w.fixStep s) = w.fixStep s := by
  apply fixStep_neg _ (fixStep_clean w s)
  simp [stepRetired, wfCleanup_reconcile]

theorem fixRun_idem (w : World) (r : Run) : w.reconcile.fixRun (w.fixRun r) = w.fixRun r := by
  apply fixRun_neg _ (fixRun_clean w r)
  unfold runRetired
  cases w.reconcile.steps.find? (·.id == (w.fixRun r).step) <;> simp [wfCleanup_reconcile]

theorem unitOutcome_inactive {x : Workflow} {u : UnitState} (h : unitOutcome x = some u) :
    u.active = false := by
  unfold unitOutcome at h
  cases hs : x.state <;> simp only [hs] at h <;> (try split at h) <;> simp at h <;> subst h <;> rfl

theorem settledTarget_fixUnit (w : World) (u : Unit) : w.reconcile.settledTarget (w.fixUnit u) = none := by
  unfold fixUnit
  cases ht : w.settledTarget u with
  | none =>
    simp only
    unfold settledTarget at ht ⊢
    by_cases ha : u.state.active = true
    · simp only [ha, ite_true] at ht ⊢
      rw [show w.reconcile.workflow? = w.workflow? from rfl]
      exact ht
    · simp [ha]
  | some st =>
    simp only
    unfold settledTarget at ht ⊢
    by_cases ha : u.state.active = true
    · simp only [ha, ite_true] at ht
      have hin : st.active = false := by
        cases hwf : u.workflow with
        | none => simp [hwf] at ht
        | some wf =>
          simp only [hwf, Option.bind_eq_some_iff] at ht
          obtain ⟨ws, _, hu⟩ := ht
          exact unitOutcome_inactive hu
      simp [hin]
    · simp [ha] at ht

theorem fixUnit_idem (w : World) (u : Unit) : w.reconcile.fixUnit (w.fixUnit u) = w.fixUnit u := by
  have h := settledTarget_fixUnit w u
  show (match w.reconcile.settledTarget (w.fixUnit u) with
    | some st => { w.fixUnit u with state := st }
    | none => w.fixUnit u) = w.fixUnit u
  rw [h]

theorem find?_fixUnit (w : World) (id : Id) :
    (w.units.map w.fixUnit).find? (·.id == id) = (w.units.find? (·.id == id)).map w.fixUnit := by
  have hp : ((fun x : Unit => x.id == id) ∘ w.fixUnit) = (fun x => x.id == id) := by
    funext u; simp [Function.comp, fixUnit_id]
  rw [List.find?_map, hp]

theorem settledLockKeep_reconcile (w : World) (l : Lock) : w.reconcile.settledLockKeep l = w.settledLockKeep l := by
  unfold settledLockKeep
  show (match (w.units.map w.fixUnit).find? (·.id == l.unit) with
    | some u => (w.reconcile.fixUnit u).state.active | none => false) = _
  rw [find?_fixUnit]
  cases w.units.find? (·.id == l.unit) with
  | none => rfl
  | some u => simp only [Option.map_some]; rw [fixUnit_idem]

/-! ## The theorems -/

/-- Reconciling twice is reconciling once. -/
theorem reconcile_idem (w : World) : w.reconcile.reconcile = w.reconcile := by
  have hr : w.reconcile.runs.map w.reconcile.fixRun = w.reconcile.runs := by
    show (w.runs.map w.fixRun).map w.reconcile.fixRun = w.runs.map w.fixRun
    rw [List.map_map]; congr 1; funext r; exact fixRun_idem w r
  have hs : w.reconcile.steps.map w.reconcile.fixStep = w.reconcile.steps := by
    show (w.steps.map w.fixStep).map w.reconcile.fixStep = w.steps.map w.fixStep
    rw [List.map_map]; congr 1; funext s; exact fixStep_idem w s
  have hu : w.reconcile.units.map w.reconcile.fixUnit = w.reconcile.units := by
    show (w.units.map w.fixUnit).map w.reconcile.fixUnit = w.units.map w.fixUnit
    rw [List.map_map]; congr 1; funext u; exact fixUnit_idem w u
  have hl : w.reconcile.locks.filter w.reconcile.settledLockKeep = w.reconcile.locks := by
    show (w.locks.filter w.settledLockKeep).filter w.reconcile.settledLockKeep = w.locks.filter w.settledLockKeep
    rw [List.filter_filter]; congr 1; funext l; rw [settledLockKeep_reconcile]; simp
  unfold reconcile at hr hs hu hl ⊢
  simp only at hr hs hu hl ⊢
  rw [hr, hs, hu, hl]

/-- Reconciliation leaves none of its own issues behind. -/
theorem diagnose_reconcile (w : World) : w.reconcile.diagnose = [] := by
  have hr : w.reconcile.runs.filterMap w.reconcile.runIssue = [] := by
    rw [List.filterMap_eq_nil_iff]
    intro r hr
    obtain ⟨r0, _, rfl⟩ := List.mem_map.mp hr
    have hc := fixRun_clean w r0
    simp [runIssue, hc]
  have hs : w.reconcile.steps.filter (fun s => w.reconcile.stepStale s) = [] := by
    rw [List.filter_eq_nil_iff]
    intro s hs
    obtain ⟨s0, _, rfl⟩ := List.mem_map.mp hs
    exact fixStep_clean w s0
  have hu : w.reconcile.units.filterMap (fun u => (w.reconcile.unitTarget u).map (Issue.activeUnitBehindTerminalWorkflow u.id)) = [] := by
    rw [List.filterMap_eq_nil_iff]
    intro u hu
    obtain ⟨u0, _, rfl⟩ := List.mem_map.mp hu
    simp [unitTarget, unitBusy_reconcile, settledTarget_fixUnit]
  have hl : w.reconcile.locks.filter (fun l => !w.reconcile.lockKeep l) = [] := by
    rw [List.filter_eq_nil_iff]
    intro l hl
    have hk : w.settledLockKeep l = true := (List.mem_filter.mp hl).2
    simp [lockKeep, settledLockKeep_reconcile, hk]
  unfold diagnose
  rw [hr, hs, hu, hl]
  rfl

/-- A detection is recorded only if the preceding pass did not report
the same decision. The full implementation compares target, rung and outcome. -/
def changedIssues (previous current : List Issue) : List Issue :=
  current.filter fun issue => !previous.contains issue

theorem unchanged_silent (issues : List Issue) : changedIssues issues issues = [] := by
  apply List.filter_eq_nil_iff.mpr
  intro issue h
  simp [h]

theorem diagnose_reconcile_silent (w : World) (previous : List Issue) :
    changedIssues previous w.reconcile.diagnose = [] := by
  simp [changedIssues, diagnose_reconcile]

/-- Validation observes the fixed point without applying reconciliation. -/
def validationClean (w : World) : Bool := w.diagnose.isEmpty

theorem validationClean_iff (w : World) :
    w.validationClean = true ↔ w.diagnose = [] := by
  simp [validationClean]

theorem validationClean_reconcile (w : World) : w.reconcile.validationClean = true :=
  (validationClean_iff _).mpr (diagnose_reconcile w)

end World
end Kernel
end SyrusModel
