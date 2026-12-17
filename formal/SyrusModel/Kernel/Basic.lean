/-!
# DOC-44 Phase 1 kernel: the world

The core execution graph from DOC-44, as one executable value:

```
WorkIntent → WorkUnit → Workflow → Step → Run
                ↓
              Locks
```

Unlike the earlier focused models (which index a fixed universe with `Fin n`
for proof convenience), entities here are lists keyed by logical ids, so the
same definitions run in the executable oracle on JSON input (DOC-44,
"Executable Lean oracle") and are reasoned about in proofs.

States mirror the AASM machines (`app/models/{work_intent,work_unit,workflow,
step,run}.rb`). The semantic distinction DOC-44 requires is kept explicit: a
`blocked` Workflow is terminal for the Workflow machine, while a `blocked`
WorkUnit is active and recoverable.

Steps and Runs also have `awaiting_answer` (parked on an operator question):
it is in neither `Step::ACTIVE_STATES`/`Run::ACTIVE_STATES` nor their
`TERMINAL_STATES`, so it is neither active nor terminal here either.

Two record attributes beyond ids and states matter to terminal cleanup:

* `Workflow.implementedStateCompatible`:
  `Workflow::TriggerKind.implemented_state_compatible?(trigger_kind)` -- an
  auxiliary Workflow (e.g. a visual diff) that does not hold its Job; when it
  ends `blocked` its unit is retired as failed (`TerminalWorkflowSync`);
* `Step.publication`: the Step's kind is one of its Workflow's
  `work_definition.review_publication_step_kinds`; on a failed Workflow such a
  Step that is still active but already has a failed Run is stale, and cleanup
  fails it rather than cancelling it, so a retry resumes from it.

Both default to `false`, which is the behaviour of the earlier kernel.
-/

namespace SyrusModel
namespace Kernel

abbrev Id := Nat

inductive IntentState where
  | requested | waiting | satisfied | failed | cancelled
  deriving DecidableEq, Repr, Inhabited

inductive UnitState where
  | queued | blocked | running | succeeded | failed | cancelled
  deriving DecidableEq, Repr, Inhabited

inductive WorkflowState where
  | queued | running | succeeded | failed | cancelled | blocked
  deriving DecidableEq, Repr, Inhabited

inductive StepState where
  | queued | running | awaitingAnswer | succeeded | failed | cancelled | skipped | blocked
  deriving DecidableEq, Repr, Inhabited

inductive RunState where
  | queued | running | awaitingAnswer | succeeded | failed | cancelled | skipped | blocked
  deriving DecidableEq, Repr, Inhabited

def UnitState.active : UnitState → Bool
  | .queued | .blocked | .running => true
  | _ => false

/-- `Workflow.terminal` in Ruby counts `blocked`. -/
def WorkflowState.terminal : WorkflowState → Bool
  | .queued | .running => false
  | _ => true

/-- `Step::ACTIVE_STATES` (not `awaiting_answer`). -/
def StepState.active : StepState → Bool
  | .queued | .running => true
  | _ => false

/-- `Step#terminal?` (`Step::TERMINAL_STATES`): neither active nor `awaiting_answer`. -/
def StepState.terminal : StepState → Bool
  | .queued | .running | .awaitingAnswer => false
  | _ => true

/-- `Run::ACTIVE_STATES` (not `awaiting_answer`). -/
def RunState.active : RunState → Bool
  | .queued | .running => true
  | _ => false

structure Intent where
  id : Id
  state : IntentState
  deriving DecidableEq, Repr

structure Unit where
  id : Id
  intent : Id
  workflow : Option Id
  state : UnitState
  deriving DecidableEq, Repr

structure Workflow where
  id : Id
  state : WorkflowState
  /-- `Workflow::TriggerKind.implemented_state_compatible?(trigger_kind)`. -/
  implementedStateCompatible : Bool := false
  deriving DecidableEq, Repr

structure Step where
  id : Id
  workflow : Id
  state : StepState
  /-- The Step's kind is a review-publication kind of its Workflow. -/
  publication : Bool := false
  deriving DecidableEq, Repr

structure Run where
  id : Id
  step : Id
  state : RunState
  deriving DecidableEq, Repr

/-- An active lock row: `key` is held by `unit`. -/
structure Lock where
  key : String
  unit : Id
  deriving DecidableEq, Repr

structure World where
  intents : List Intent := []
  units : List Unit := []
  workflows : List Workflow := []
  steps : List Step := []
  runs : List Run := []
  locks : List Lock := []
  deriving DecidableEq, Repr

namespace World

def workflowState? (w : World) (id : Id) : Option WorkflowState :=
  (w.workflows.find? (·.id == id)).map (·.state)

def workflow? (w : World) (id : Id) : Option Workflow :=
  w.workflows.find? (·.id == id)

def unitState? (w : World) (id : Id) : Option UnitState :=
  (w.units.find? (·.id == id)).map (·.state)

/-- The Workflow a Step belongs to has finished (including `blocked`). -/
def stepWorkflowTerminal (w : World) (s : Step) : Bool :=
  match w.workflowState? s.workflow with
  | some st => st.terminal
  | none => false

/-- Some Run of the Step has failed (`Run.where(state: "failed").select(:step_id)`). -/
def stepHasFailedRun (w : World) (s : Step) : Bool :=
  w.runs.any (fun r => r.step == s.id && r.state == .failed)

/-- An active review-publication Step whose Run already failed. -/
def stepPublicationFailure (w : World) (s : Step) : Bool :=
  s.publication && s.state.active && w.stepHasFailedRun s

/-- A Step terminal cleanup must retire (`Workflow#stale_terminal_steps`). A
    *failed* Workflow keeps its queued tail on purpose -- retrying from the
    failed Step continues through it (decision NY4) -- so only its running
    Steps are stale, plus an active publication Step whose Run already failed;
    any other finished Workflow leaves no Step active.
    Found by Phase 2 conformance: the first kernel cancelled the tail. -/
def stepStale (w : World) (s : Step) : Bool :=
  match w.workflowState? s.workflow with
  | some .failed => s.state == .running || w.stepPublicationFailure s
  | some st => st.terminal && s.state.active
  | none => false

/-- The Workflow a Run belongs to (through its Step) has finished. -/
def runWorkflowTerminal (w : World) (r : Run) : Bool :=
  match w.steps.find? (·.id == r.step) with
  | some s => w.stepWorkflowTerminal s
  | none => false

/-- The unit holding a lock is active. -/
def lockHolderActive (w : World) (l : Lock) : Bool :=
  match w.unitState? l.unit with
  | some st => st.active
  | none => false

/-! ## Validity

`valid` is referential integrity plus the invariants the database enforces
(unique ids, one active holder per lock key). It is the precondition every
kernel function assumes and every transition must preserve; drift that the
reconciler repairs is *not* invalidity. -/

def idsUnique {α : Type} (ids : α → Id) (xs : List α) : Prop := (xs.map ids).Nodup

structure Valid (w : World) : Prop where
  intentsUnique : idsUnique Intent.id w.intents
  unitsUnique : idsUnique Unit.id w.units
  workflowsUnique : idsUnique Workflow.id w.workflows
  stepsUnique : idsUnique Step.id w.steps
  runsUnique : idsUnique Run.id w.runs
  /-- `idx_work_unit_locks_active_key_unique` -/
  lockKeysUnique : (w.locks.map Lock.key).Nodup
  unitIntent : ∀ u ∈ w.units, ∃ i ∈ w.intents, i.id = u.intent
  unitWorkflow : ∀ u ∈ w.units, ∀ wf, u.workflow = some wf → ∃ x ∈ w.workflows, x.id = wf
  stepWorkflow : ∀ s ∈ w.steps, ∃ x ∈ w.workflows, x.id = s.workflow
  runStep : ∀ r ∈ w.runs, ∃ s ∈ w.steps, s.id = r.step
  lockUnit : ∀ l ∈ w.locks, ∃ u ∈ w.units, u.id = l.unit

end World
end Kernel
end SyrusModel
