import SyrusModel.AttemptSupersession
import SyrusModel.WorkspaceLoss
import SyrusModel.RetryTermination
import SyrusModel.StepReopen
import SyrusModel.Oracle.Protocol

/-!
# Retry and recovery decisions as oracle models (formal/ORACLE.md)

Conformance oracles for models whose Ruby decides whether a failed attempt is
still live, where a Run lands when its workspace is lost, where one automatic
step of the landing loop leaves a Job, and whether a cancelled Step may be
reopened. Each answer is the model's own definition (or a decidable form of
it, proved equal), each fixture is every small input, and field names are the
ones the specs under `spec/formal/` read.
-/

namespace SyrusModel
namespace Oracle

open Lean

/-! ## `attempt_supersession`: `Workflows::AutoRetrySupersession` -/

namespace AttemptSupersessionOracle

open AttemptSupersession

/-- `replaces`, decidably. -/
def replacesB (as : List A) (i j : Nat) : Bool :=
  decide (i < j) && match as[j]? with
    | some a => a.st != .cancelled && !(a.st == .inflight && a.answers == some i)
    | none => false

theorem replacesB_iff (as : List A) (i j : Nat) : replacesB as i j = true ↔ replaces as i j := by
  unfold replacesB replaces
  cases h : as[j]? with
  | none => simp
  | some a => by_cases hs : a.st = .inflight <;> simp [hs]

/-- The first attempt that replaces `i`: Ruby's `later_job_attempt_for`
orders by id, which is creation order. -/
def replacer (as : List A) (i : Nat) : Option Nat := (List.range as.length).find? (replacesB as i)

theorem replacer_sound (as : List A) (i j : Nat) (h : replacer as i = some j) : replaces as i j :=
  (replacesB_iff as i j).1 (List.find?_some h)

theorem replacer_none_iff (as : List A) (i : Nat) : replacer as i = none ↔ ∀ j, ¬ replaces as i j := by
  unfold replacer
  rw [List.find?_eq_none]
  constructor
  · intro h j hr
    obtain ⟨_, a, ha, _⟩ := id hr
    have hj : j < as.length := (List.getElem?_eq_some_iff.1 ha).1
    exact h j (List.mem_range.2 hj) ((replacesB_iff as i j).2 hr)
  · intro h j _ hb
    exact h j ((replacesB_iff as i j).1 hb)

/-- `live`, decidably. -/
def liveB (as : List A) (i : Nat) : Bool :=
  (as[i]?.map (·.st == .failed)).getD false && (replacer as i).isNone

theorem liveB_iff (as : List A) (i : Nat) : liveB as i = true ↔ live as i := by
  unfold liveB live
  rw [Bool.and_eq_true, Option.isNone_iff_eq_none, replacer_none_iff]
  apply and_congr_left'
  cases h : as[i]? with
  | none => simp
  | some a => simp

end AttemptSupersessionOracle

def attemptStTable : List (AttemptSupersession.St × String) :=
  [(.failed, "failed"), (.succeeded, "succeeded"), (.cancelled, "cancelled"), (.inflight, "in_flight")]
instance attemptStToJson : ToJson AttemptSupersession.St := ⟨enumToJson attemptStTable⟩
instance attemptStFromJson : FromJson AttemptSupersession.St := ⟨enumFromJson "attempt state" attemptStTable⟩

/-- One whole-Job attempt, in creation order. -/
structure SupersessionAttempt where
  state : AttemptSupersession.St
  /-- The index of the attempt this one is the auto-retry for. -/
  answers : Option Nat
  deriving ToJson, FromJson

structure AttemptSupersessionInput where
  attempts : List SupersessionAttempt
  deriving ToJson, FromJson

structure AttemptSupersessionOutput where
  /-- Per attempt: failed, and no attempt replaces it. -/
  live : List Bool
  /-- Per attempt: the first attempt that replaces it, for a failed one. -/
  replaced_by : List (Option Nat)
  deriving ToJson, FromJson, BEq

def attemptSupersessionAnswer (i : AttemptSupersessionInput) : AttemptSupersessionOutput :=
  let as : List AttemptSupersession.A := i.attempts.map fun a => ⟨a.state, a.answers, true⟩
  let idx := List.range as.length
  { live := idx.map (AttemptSupersessionOracle.liveB as)
    replaced_by := idx.map fun k =>
      if (as[k]?.map (·.st == .failed)).getD false then AttemptSupersessionOracle.replacer as k else none }

/-- Every attempt list of length one to three, each attempt in every state,
answering nothing or an earlier attempt no other attempt answers: a source has
at most one launched `retry_workflow` AutoRetryAttempt
(`idx_auto_retry_attempts_unique_retry_workflow`), so at most one Workflow
carries an `auto_retry_attempt_id` for it. -/
def attemptSupersessionInputs : List AttemptSupersessionInput :=
  let states : List AttemptSupersession.St := [.failed, .succeeded, .cancelled, .inflight]
  let attemptsAfter (pre : List SupersessionAttempt) : List SupersessionAttempt :=
    let free := (List.range pre.length).filter fun k => !pre.any (·.answers == some k)
    states.flatMap fun s => (none :: free.map some).map fun ans => ⟨s, ans⟩
  let rec lists : Nat → List (List SupersessionAttempt)
    | 0 => [[]]
    | n + 1 => (lists n).flatMap fun pre => (attemptsAfter pre).map fun a => pre ++ [a]
  ([1, 2, 3].flatMap lists).map fun as => ⟨as⟩

def attemptSupersession : Model :=
  Model.ofFn "attempt_supersession" .fixture attemptSupersessionAnswer attemptSupersessionInputs

#guard attemptSupersessionInputs.length == 4 + 32 + 320
-- The production shape: retry 0 failed, retry 1 failed answering it, a
-- non-validating resume succeeded. Retry 0 is replaced by retry 1.
#guard attemptSupersessionAnswer ⟨[⟨.failed, none⟩, ⟨.failed, some 0⟩, ⟨.succeeded, none⟩]⟩ ==
  { live := [false, false, false], replaced_by := [some 1, some 2, none] }
-- The in-flight answer to a source does not replace it.
#guard (attemptSupersessionAnswer ⟨[⟨.failed, none⟩, ⟨.inflight, some 0⟩]⟩).live == [true, false]

/-! ## `workspace_loss`: `WorkflowWorkspaceRecovery.call` -/

def runClassTable : List (WorkspaceLoss.RunClass × String) :=
  [(.live, "live"), (.graderStranded, "grader_stranded"), (.controlQueued, "control_queued"),
   (.controlReplaySafe, "control_replay_safe"), (.controlUnsafe, "control_unsafe")]
instance runClassToJson : ToJson WorkspaceLoss.RunClass := ⟨enumToJson runClassTable⟩
instance runClassFromJson : FromJson WorkspaceLoss.RunClass := ⟨enumFromJson "run class" runClassTable⟩

def placementTable : List (WorkspaceLoss.Placement × String) :=
  [(.untouchedLive, "untouched_live"), (.rebuilt, "rebuilt"), (.anywhere, "anywhere"), (.failed, "failed"),
   (.lostStorage, "lost_storage")]
instance placementToJson : ToJson WorkspaceLoss.Placement := ⟨enumToJson placementTable⟩
instance placementFromJson : FromJson WorkspaceLoss.Placement := ⟨enumFromJson "placement" placementTable⟩

structure WorkspaceLossInput where
  /-- The Workflow's active Runs, in creation order. -/
  runs : List WorkspaceLoss.RunClass
  /-- A durable head exists and the workspace was rebuilt from it. -/
  reconstructed : Bool
  /-- `no_live_run_uses_workspace?`. -/
  workspace_free : Bool
  deriving ToJson, FromJson

structure WorkspaceLossOutput where
  placements : List WorkspaceLoss.Placement
  deriving ToJson, FromJson, BEq

/-- The fixed recovery (`lastOnly := false`). -/
def workspaceLossAnswer (i : WorkspaceLossInput) : WorkspaceLossOutput :=
  { placements := WorkspaceLoss.placements false i.runs i.reconstructed i.workspace_free }

/-- `no_live_run_uses_workspace?` is true only for a non-empty Run list whose
every Step is placed outside the workspace, and a Step that may mutate the
workspace is never placed outside it (such a placement makes it replay-safe).
So `workspace_free` is realizable only without a `controlUnsafe` Run and with
at least one Run. -/
def workspaceLossRealizable (i : WorkspaceLossInput) : Bool :=
  !i.workspace_free || (!i.runs.isEmpty && !i.runs.contains .controlUnsafe)

/-- Every Run list of length zero to three, every reconstruction result and
every realizable workspace-free answer. -/
def workspaceLossInputs : List WorkspaceLossInput :=
  let classes : List WorkspaceLoss.RunClass := [.live, .graderStranded, .controlQueued, .controlReplaySafe, .controlUnsafe]
  let rec lists : Nat → List (List WorkspaceLoss.RunClass)
    | 0 => [[]]
    | n + 1 => (lists n).flatMap fun pre => classes.map fun c => pre ++ [c]
  let runLists := [0, 1, 2, 3].flatMap lists
  (runLists.flatMap fun runs => [true, false].flatMap fun r => [true, false].map fun w => ⟨runs, r, w⟩).filter
    workspaceLossRealizable

def workspaceLoss : Model :=
  Model.ofFn "workspace_loss" .fixture workspaceLossAnswer workspaceLossInputs

-- 156 Run lists × 2 reconstruction results, plus the workspace-free answer
-- for the 1 + 4 + 16 + 64 non-empty lists without an unsafe Run.
#guard workspaceLossInputs.length == 156 * 2 + 2 * (4 + 16 + 64)
-- The fixed recovery never leaves a Run on the lost storage (`after_no_pinned`).
#guard workspaceLossInputs.all fun i => !(workspaceLossAnswer i).placements.contains .lostStorage
#guard workspaceLossAnswer ⟨[.controlQueued, .controlQueued], true, false⟩ == { placements := [.rebuilt, .rebuilt] }

/-! ## `landing_deferral`: one automatic step of the landing loop

`RetryTermination.auto true`: an approved Job's landing is launched
(`LandingQueueProcessor#land`, whose Workflow create runs
`Job#enforce_workflow_runaway_limits!`), or a landing Job's Workflow fails
with a transient blocker (the failed Workflow runs the limits, then
`LandingFailureHandler#call` defers, or fails the landing of a
runaway-protected Job). -/

def landingJobTable : List (RetryTermination.JS × String) :=
  [(.approved, "approved"), (.landing, "landing"), (.implemented, "implemented"), (.failed, "failed")]
instance landingJobToJson : ToJson RetryTermination.JS := ⟨enumToJson landingJobTable⟩
instance landingJobFromJson : FromJson RetryTermination.JS := ⟨enumFromJson "job state" landingJobTable⟩

structure LandingDeferralInput where
  job : RetryTermination.JS
  /-- Failed Workflows in a row, newest first, before any running landing. -/
  streak : Nat
  /-- Workflows since the latest reopen, a running landing included. -/
  total : Nat
  runaway : Bool
  deriving ToJson, FromJson

structure LandingDeferralOutput where
  /-- The Job's state after the step. -/
  next_job : RetryTermination.JS
  next_runaway : Bool
  next_total : Nat
  deriving ToJson, FromJson, BEq

/-- `none` only for a Job no automatic step moves, which no input is. The
step's streak is not an output: after a trip the cancelled Workflow ends the
Ruby streak, and in `landing` the model counts failures before the running
Workflow; neither matters once runaway protection is set. -/
def landingDeferralAnswer (i : LandingDeferralInput) : LandingDeferralOutput :=
  let s : RetryTermination.L := ⟨i.job, i.streak, i.total, i.runaway⟩
  let t := (RetryTermination.auto true s).getD s
  { next_job := t.job, next_runaway := t.runaway, next_total := t.total }

/-- A state the loop can be in: the streak is part of the history (a running
landing is not failed), and without runaway protection neither limit has been
reached yet, or `enforce_workflow_runaway_limits!` would already have set it. -/
def landingDeferralReachable (i : LandingDeferralInput) : Bool :=
  let history := if i.job == .landing then i.total - 1 else i.total
  (i.job != .landing || 1 ≤ i.total) && i.streak ≤ history &&
    (i.runaway || (i.streak < RetryTermination.maxStreak && i.total < RetryTermination.maxTotal))

/-- Both automatic states, the streak and the total on both sides of their
limits, with and without runaway protection. -/
def landingDeferralInputs : List LandingDeferralInput :=
  ([RetryTermination.JS.approved, .landing].flatMap fun job => [0, 1, 8, 9, 10, 11].flatMap fun streak =>
    [1, 11, 12, 48, 49, 50, 51].flatMap fun total => [false, true].map fun runaway =>
      ({ job, streak, total, runaway } : LandingDeferralInput)).filter landingDeferralReachable

def landingDeferral : Model :=
  Model.ofFn "landing_deferral" .fixture landingDeferralAnswer landingDeferralInputs

-- Every input is a state some automatic step moves. A runaway-protected
-- Job's transient failure stops at `implemented`, not `approved`.
#guard landingDeferralInputs.all fun i =>
  match RetryTermination.auto true ⟨i.job, i.streak, i.total, i.runaway⟩ with
  | some _ => true
  | none => false
#guard landingDeferralAnswer ⟨.landing, 11, 60, true⟩ == ⟨.implemented, true, 60⟩
#guard landingDeferralAnswer ⟨.landing, 9, 20, false⟩ == ⟨.failed, true, 20⟩
#guard landingDeferralAnswer ⟨.approved, 0, 49, false⟩ == ⟨.failed, true, 50⟩
#guard landingDeferralAnswer ⟨.landing, 0, 20, false⟩ == ⟨.approved, false, 20⟩

/-! ## `step_reopen`: the four paths that reopen a cancelled Step -/

def reopenStepStateTable : List (StepReopen.StepState × String) :=
  [(.queued, "queued"), (.running, "running"), (.succeeded, "succeeded"), (.failed, "failed"),
   (.cancelled, "cancelled"), (.skipped, "skipped")]
instance reopenStepStateToJson : ToJson StepReopen.StepState := ⟨enumToJson reopenStepStateTable⟩
instance reopenStepStateFromJson : FromJson StepReopen.StepState := ⟨enumFromJson "step state" reopenStepStateTable⟩

def reopenWorkflowStateTable : List (StepReopen.WorkflowState × String) :=
  [(.queued, "queued"), (.running, "running"), (.succeeded, "succeeded"), (.failed, "failed"),
   (.cancelled, "cancelled"), (.blocked, "blocked")]
instance reopenWorkflowStateToJson : ToJson StepReopen.WorkflowState := ⟨enumToJson reopenWorkflowStateTable⟩
instance reopenWorkflowStateFromJson : FromJson StepReopen.WorkflowState :=
  ⟨enumFromJson "workflow state" reopenWorkflowStateTable⟩

def reopenCauseTable : List (StepReopen.Cause × String) :=
  [(.cleanupThisWorkflow, "terminal_workflow_cleanup"), (.cleanupOtherWorkflow, "other_workflow_cleanup"),
   (.loopRestart, "manual_grade_loop_restart"), (.other, "other")]
instance reopenCauseToJson : ToJson StepReopen.Cause := ⟨enumToJson reopenCauseTable⟩
instance reopenCauseFromJson : FromJson StepReopen.Cause := ⟨enumFromJson "cancel cause" reopenCauseTable⟩

/-- The Step's Runs, as far as the guards can tell. -/
inductive ReopenRuns | none | finishedOnly | liveOrSucceeded
  deriving DecidableEq, Repr

def reopenRunsTable : List (ReopenRuns × String) :=
  [(.none, "none"), (.finishedOnly, "failed_only"), (.liveOrSucceeded, "succeeded")]
instance reopenRunsToJson : ToJson ReopenRuns := ⟨enumToJson reopenRunsTable⟩
instance reopenRunsFromJson : FromJson ReopenRuns := ⟨enumFromJson "step runs" reopenRunsTable⟩

structure StepReopenInput where
  state : StepReopen.StepState
  cause : StepReopen.Cause
  /-- Only the coherent Run facts: a queued, running or succeeded Run is a Run. -/
  runs : ReopenRuns
  barrier : Bool
  superseded : Bool
  workflow : StepReopen.WorkflowState
  deriving ToJson, FromJson

structure StepReopenOutput where
  /-- Whether each path reopens the Step, in the model's `after` order:
  the terminal-race revival, the cleanup repair, the barrier repair and the
  deferred-phase tail walk. -/
  reopened : List Bool
  deriving ToJson, FromJson, BEq

def StepReopenInput.candidate (i : StepReopenInput) : StepReopen.Candidate :=
  ⟨i.state, i.cause, i.runs != .none, i.runs == .liveOrSucceeded, i.barrier, i.superseded, i.workflow⟩

theorem stepReopen_candidate_coherent (i : StepReopenInput) : StepReopen.coherent i.candidate = true := by
  cases h : i.runs <;> simp [StepReopenInput.candidate, StepReopen.coherent, h]

def stepReopenAnswer (i : StepReopenInput) : StepReopenOutput :=
  { reopened := StepReopen.after.map (· i.candidate) }

/-- Three Step states (the one the paths reopen and two finished ones), every
reachable cause, every coherent Run fact, barrier or not, superseded or not,
and a running, a queued and a cancelled Workflow. `cleanupOtherWorkflow` is
left out: only `Workflow#active_descendant_cancellation_details` writes the
marker, always with its own Workflow's id. -/
def stepReopenInputs : List StepReopenInput :=
  [StepReopen.StepState.cancelled, .failed, .succeeded].flatMap fun state =>
    [StepReopen.Cause.cleanupThisWorkflow, .loopRestart, .other].flatMap fun cause =>
      [ReopenRuns.none, .finishedOnly, .liveOrSucceeded].flatMap fun runs =>
        [false, true].flatMap fun barrier => [false, true].flatMap fun superseded =>
          [StepReopen.WorkflowState.running, .queued, .cancelled].map fun workflow =>
            { state, cause, runs, barrier, superseded, workflow }

def stepReopen : Model :=
  Model.ofFn "step_reopen" .fixture stepReopenAnswer stepReopenInputs

#guard stepReopenInputs.length == 324
-- Every answer reopens only a Step that `restores` (`after_safe`).
#guard stepReopenInputs.all fun i =>
  StepReopen.after.all fun path => !path i.candidate || StepReopen.restores i.candidate
-- The unsuperseded cleanup-cancelled collector is reopened by every path (`after_live`).
#guard stepReopenAnswer ⟨.cancelled, .cleanupThisWorkflow, .none, true, false, .running⟩ ==
  { reopened := [true, true, true, true] }
#guard stepReopenAnswer ⟨.cancelled, .cleanupThisWorkflow, .none, true, true, .running⟩ ==
  { reopened := [false, false, false, false] }

/-- The models this module serves, in fixture order. -/
def backfillEModels : List Model := [attemptSupersession, workspaceLoss, landingDeferral, stepReopen]

#guard backfillEModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome

end Oracle
end SyrusModel
