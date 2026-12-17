/-!
# DOC-44 plugin host: disabling a plugin never strands its active work

DOC-44: "Disabling a plugin never leaves work that cannot be finished or
cancelled."

A plugin's `:workflow_kinds` contributions (trigger kinds, step kinds, Job
kinds) are installed into the kind registries while it is enabled and torn
down when it is not. Two things went wrong when an operator disabled a plugin
with work of its kinds in flight:

* `Job`, `Workflow`, `Step` and `Run` validated their unchanged kind against
  the *current* registry on every save, so every save of an existing row,
  cancellation included, raised `RecordInvalid` (`stranded_before`).
* `Admin::PluginDisableGuard` had no blocker for that work, so nothing stopped
  the disable. Even with saves fixed, `Workflow#work_definition` and the step
  handler resolve through the registry and are gone with the plugin.

After the fix:

* kind inclusion is checked only on create and on a kind change
  (`existing_saves`), while a new row or a changed kind still has to name an
  installed kind (`new_rows_checked`);
* `PluginDisableGuard#workflow_kind_blockers` refuses to disable a plugin
  while an open Job (`Job.open_threads`) has one of its Job kinds, or a
  Workflow in `ACTIVE_WORKFLOW_STATES` (`queued`, `blocked`, `running`) has one
  of its trigger kinds or contains a Step of one of its step kinds
  (`rubyGuard`).

So in every reachable state, every active row's kinds are installed, also
after a blocked Workflow is resumed by `AgentQuestions::Resume` (which does
not recheck kinds): `active_kinds_installed`. The proof is a saturating
breadth-first exploration from an empty start with all plugins enabled (two
plugins, two kinds, at most two rows).

The guard first shipped counting only `queued`/`running` Workflows and no
Jobs (`guardBefore`). Under it an open Job of a plugin's Job kind did not
block the disable (`job_kind_counterexample`), and a Workflow parked
`blocked` on an agent question did not either, so answering the question
resumed it to `running` with its kinds uninstalled
(`blocked_resume_counterexample`). Without resumes that guard did keep
queued/running Workflows' kinds installed
(`runnable_workflow_kinds_installed_before`).

Cancellation works regardless: saves no longer recheck the kind, and
`WorkDefinitions.for_existing` answers for existing rows
(`ExistingKindDefinition.lean`).

Health degradation also withholds a plugin's providers, kinds included, and no
operator action is there to guard; that path is NY14 (`ExistingKindDefinition`).
-/

namespace SyrusModel
namespace PluginDisableRecovery

/-- A Job (kind = Job kind) or a Workflow (kind = trigger kind, `step` = the
    kind of a Step it contains). -/
inductive Tag where
  | job
  | workflow
deriving DecidableEq, Repr

/-- `done`: terminal (or a closed Job). `runnable`: `queued`/`running` (an open
    Job). `blocked`: a Workflow parked in `blocked`. -/
inductive Status where
  | done
  | runnable
  | blocked
deriving DecidableEq, Repr

/-- Kinds are owned by plugins `0..n-1`; kind `k` belongs to plugin `k % n`. -/
structure Row where
  tag : Tag
  kind : Nat
  step : Nat
  status : Status
deriving DecidableEq, Repr

structure State where
  enabled : List Bool
  rows : List Row
deriving DecidableEq, Repr

def owner (n k : Nat) : Nat := k % n

def installed (n : Nat) (s : State) (k : Nat) : Bool := s.enabled.getD (owner n k) false

/-- The registry kinds a row depends on. -/
def kindsOf (r : Row) : List Nat :=
  match r.tag with
  | .job => [r.kind]
  | .workflow => [r.kind, r.step]

def active (r : Row) : Bool := r.status != .done

/-- Before: validation ran against the live registry on every save. -/
def saveOkBefore (n : Nat) (s : State) (r : Row) : Bool := installed n s r.kind

/-- After: an unchanged kind is not rechecked. -/
def saveOk (_n : Nat) (_s : State) (_r : Row) (kindChanged : Bool) (newKindInstalled : Bool) : Bool :=
  !kindChanged || newKindInstalled

/-- `PluginDisableGuard#workflow_kind_blockers`: open Jobs of the plugin's Job
    kinds, and Workflows in `queued`, `blocked` or `running` by trigger kind or
    by a contained step kind. -/
def rubyGuard (n : Nat) (s : State) (p : Nat) : Bool :=
  s.rows.all (fun r => !(active r && (kindsOf r).any (fun k => owner n k == p)))

/-- The guard as first shipped: only `queued`/`running` Workflows, no Jobs. -/
def guardBefore (n : Nat) (s : State) (p : Nat) : Bool :=
  s.rows.all (fun r => !(r.tag == .workflow && r.status == .runnable &&
    (owner n r.kind == p || owner n r.step == p)))

inductive Action where
  | disable (p : Nat)
  | enable (p : Nat)
  | createJob (k : Nat)
  | createWorkflow (k st : Nat)
  /-- Cancel / dismiss / finish: always possible (`existing_saves`). -/
  | finish (i : Nat)
  /-- `Workflow#block`: queued/running → blocked. -/
  | block (i : Nat)
  /-- `AgentQuestions::Resume`: blocked → running, with no kind check. -/
  | resume (i : Nat)
deriving Repr

def setAt (l : List Bool) (i : Nat) (v : Bool) : List Bool :=
  (List.range l.length).map (fun j => if j = i then v else l.getD j false)

def updateRow (s : State) (i : Nat) (f : Row → Row) : State :=
  { s with rows := (List.range s.rows.length).map (fun j =>
      let r := s.rows.getD j ⟨.job, 0, 0, .done⟩; if j = i then f r else r) }

/-- One transition under `guard` (a refused action leaves the state unchanged). -/
def apply (guard : Nat → State → Nat → Bool) (n : Nat) (s : State) : Action → State
  | .disable p => if guard n s p then { s with enabled := setAt s.enabled p false } else s
  | .enable p => { s with enabled := setAt s.enabled p true }
  | .createJob k =>
      if installed n s k then { s with rows := s.rows ++ [⟨.job, k, k, .runnable⟩] } else s
  | .createWorkflow k st =>
      if installed n s k && installed n s st then
        { s with rows := s.rows ++ [⟨.workflow, k, st, .runnable⟩] } else s
  | .finish i => updateRow s i (fun r => { r with status := .done })
  | .block i => updateRow s i (fun r =>
      if r.tag == .workflow && r.status == .runnable then { r with status := .blocked } else r)
  | .resume i => updateRow s i (fun r =>
      if r.status == .blocked then { r with status := .runnable } else r)

/-- The intended property: every active row's kinds are installed. -/
def invariant (n : Nat) (s : State) : Bool :=
  s.rows.all (fun r => !active r || (kindsOf r).all (installed n s))

/-- What the guard as written protects: queued/running Workflows. -/
def runnableWorkflowInvariant (n : Nat) (s : State) : Bool :=
  s.rows.all (fun r => !(r.tag == .workflow && r.status == .runnable) || (kindsOf r).all (installed n s))

def actions (n kinds rows : Nat) (withResume : Bool) : List Action :=
  (List.range n).map .disable ++ (List.range n).map .enable ++
  (List.range kinds).map .createJob ++
  (List.range kinds).flatMap (fun k => (List.range kinds).map (.createWorkflow k)) ++
  (List.range rows).map .finish ++ (List.range rows).map .block ++
  (if withResume then (List.range rows).map .resume else [])

def run (guard : Nat → State → Nat → Bool) (n : Nat) (s : State) : List Action → State
  | [] => s
  | a :: as => run guard n (apply guard n s a) as

def successors (guard : Nat → State → Nat → Bool) (n maxRows : Nat) (as : List Action) (s : State) :
    List State :=
  (as.map (apply guard n s)).filter (fun t => t.rows.length ≤ maxRows)

/-- Breadth-first exploration; returns every state reached within `fuel`
    layers, and whether the last layer was empty (the space is saturated). -/
def explore (guard : Nat → State → Nat → Bool) (n maxRows : Nat) (as : List Action) :
    Nat → List State → List State → List State × Bool
  | 0, seen, frontier => (seen, frontier.isEmpty)
  | f + 1, seen, frontier =>
      let next := ((frontier.flatMap (successors guard n maxRows as)).eraseDups).filter
        (fun t => !seen.contains t)
      if next.isEmpty then (seen, true) else explore guard n maxRows as f (seen ++ next) next

def start : State := ⟨[true, true], []⟩

def reachable (guard : Nat → State → Nat → Bool) (withResume : Bool) : List State × Bool :=
  explore guard 2 2 (actions 2 2 2 withResume) 40 [start] [start]

/-- Every active row's kinds stay installed under the guard, resumes
    included, over the whole (saturated) reachable space. -/
def check : Bool :=
  let (states, saturated) := reachable rubyGuard true
  saturated && states.all (invariant 2)

theorem active_kinds_installed : check = true := by native_decide

/-- The old guard, without resumes, did keep queued/running Workflows' kinds
    installed. -/
def checkBefore : Bool :=
  let (states, saturated) := reachable guardBefore false
  saturated && states.all (runnableWorkflowInvariant 2)

theorem runnable_workflow_kinds_installed_before : checkBefore = true := by native_decide

/-- The old bug: an open Job of plugin 1's Job kind did not block disabling
    plugin 1, leaving an active Job of an uninstalled kind. The guard now
    refuses. -/
theorem job_kind_counterexample :
    let s := run guardBefore 2 start [.createJob 1, .disable 1]
    s.enabled = [true, false] ∧ invariant 2 s = false ∧
      (run rubyGuard 2 start [.createJob 1, .disable 1]).enabled = [true, true] := by
  decide

/-- The old bug: a Workflow of plugin 1's kinds parked in `blocked` did not
    block the disable; answering its question resumed it to `running` with
    its trigger and step kinds uninstalled. The guard now refuses. -/
theorem blocked_resume_counterexample :
    let s := run guardBefore 2 start [.createWorkflow 1 1, .block 0, .disable 1, .resume 0]
    s.enabled = [true, false] ∧ s.rows = [⟨.workflow, 1, 1, .runnable⟩] ∧
      runnableWorkflowInvariant 2 s = false ∧
      (run rubyGuard 2 start [.createWorkflow 1 1, .block 0, .disable 1, .resume 0]).enabled =
        [true, true] := by
  decide

/-- The guard is what holds it: an unguarded disable with a running Workflow of
    the plugin's kind breaks the invariant, and the guard refuses it. -/
theorem unguarded_disable_strands :
    let s : State := ⟨[true, true], [⟨.workflow, 1, 1, .runnable⟩]⟩
    invariant 2 s = true ∧ invariant 2 { s with enabled := setAt s.enabled 1 false } = false ∧
      apply rubyGuard 2 s (.disable 1) = s := by
  decide

/-- Before: a disabled plugin's running row could not even be cancelled. -/
theorem stranded_before :
    saveOkBefore 2 ⟨[true, false], [⟨.workflow, 1, 1, .runnable⟩]⟩ ⟨.workflow, 1, 1, .runnable⟩ = false := by
  decide

/-- After: saving an existing row with its kind unchanged always succeeds. -/
theorem existing_saves (n : Nat) (s : State) (r : Row) (b : Bool) : saveOk n s r false b = true := by
  simp [saveOk]

/-- After: a new or changed kind still has to be installed. -/
theorem new_rows_checked (n : Nat) (s : State) (r : Row) : saveOk n s r true false = false := by
  simp [saveOk]

end PluginDisableRecovery
end SyrusModel
