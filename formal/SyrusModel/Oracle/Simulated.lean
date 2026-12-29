import SyrusModel.CascadeReplay
import SyrusModel.ReopenedStepLiveness
import SyrusModel.ApprovedProgress
import SyrusModel.BranchBound
import SyrusModel.LockOrder
import SyrusModel.Oracle.Sampled
import SyrusModel.Oracle.Protocol

/-!
# Simulator oracle models (formal/ORACLE.md, the `simulator` row)

Decisions over database state. A `simulator` model has no committed fixture:
its spec replays the work-engine simulation scenarios, and wherever the
Ruby takes the decision it exports the records the decision reads into the
model's input, records what the Ruby decided, and asks the oracle for every
exported input at once (`answers <name>`). Each answer is the model's own
definition, the one its theorems are about.
-/

namespace SyrusModel
namespace Oracle

open Lean

/-! ## `cascade_replay`: `StepDispatcher#fail!` -/

section CascadeReplayJson
open CascadeReplay

def remediationTable : List (Remediation × String) :=
  [(.advance, "advance"), (.retryStep, "retry_step"), (.none, "none")]
instance cascadeRemediationToJson : ToJson Remediation := ⟨enumToJson remediationTable⟩
instance cascadeRemediationFromJson : FromJson Remediation := ⟨enumFromJson "remediation" remediationTable⟩

def cascadeOutcomeTable : List (Outcome × String) :=
  [(.advance, "advance"), (.loopIteration, "loop_iteration"), (.infraRetry, "infra_retry"),
   (.tryBranch, "try_branch"), (.hardFail, "hard_fail")]
instance cascadeOutcomeToJson : ToJson Outcome := ⟨enumToJson cascadeOutcomeTable⟩
instance cascadeOutcomeFromJson : FromJson Outcome := ⟨enumFromJson "cascade outcome" cascadeOutcomeTable⟩

end CascadeReplayJson

structure CascadeReplayInput where
  /-- The failed Step's kind's remediation (`Step::Kind.remediation_for`). -/
  remediation : CascadeReplay.Remediation
  /-- Its latest Run was classified retryable infrastructure. -/
  retryable : Bool
  /-- How many Runs it has. -/
  runs : Nat
  /-- A Try of its kind has a branch for its failure code. -/
  try_branch : Bool
  /-- `Runs::RepeatedFailure.stop_in_place?` on its latest Run. -/
  repeated : Bool
  deriving ToJson, FromJson

structure CascadeReplayOutput where
  outcome : CascadeReplay.Outcome
  deriving ToJson, FromJson

def cascadeReplayAnswer (i : CascadeReplayInput) : CascadeReplayOutput :=
  { outcome := CascadeReplay.dispatch ⟨i.remediation, i.retryable, i.runs, i.try_branch, i.repeated⟩ }

def cascadeReplay : Model := Model.ofFn "cascade_replay" .simulator cascadeReplayAnswer

/-! ## `reopened_step_liveness`: `Reconciler#classify_queued_steps_without_runs` and `#classify_active_steps_with_terminal_runs` -/

structure ReopenedStepInput where
  has_runs : Bool
  reopened_since : Bool
  grace_elapsed : Bool
  handoff_ready : Bool
  held : Bool
  deriving ToJson, FromJson

structure ReopenedStepOutput where
  /-- `queued_step_without_run` flags it. -/
  without_run : Bool
  /-- `running_step_with_terminal_runs` flags it. -/
  terminal_runs : Bool
  deriving ToJson, FromJson

def reopenedStepAnswer (i : ReopenedStepInput) : ReopenedStepOutput :=
  let s : ReopenedStepLiveness.QueuedStep := ⟨i.has_runs, i.reopened_since, i.grace_elapsed, i.handoff_ready, i.held⟩
  { without_run := ReopenedStepLiveness.withoutRunAfter s, terminal_runs := ReopenedStepLiveness.terminalRuns s }

def reopenedStepLiveness : Model := Model.ofFn "reopened_step_liveness" .simulator reopenedStepAnswer

/-! ## `approved_progress`: what names an approved Job (`LandingQueueProcessor#blockage_for`) -/

structure ApprovedProgressInput where
  /-- `blockage_for` names a reason other than the Job's own rebase and the
  rebase-slot wait. -/
  blocker : Bool
  /-- GitHub reports the PR `behind` or `dirty`. -/
  needs_rebase : Bool
  /-- The state of the Job's own active rebase unit, if any. -/
  own : Option SlotCapacity.UState
  /-- The states of the repository's other active rebase units. -/
  others : List SlotCapacity.UState
  deriving ToJson, FromJson

structure ApprovedProgressOutput where
  /-- `Named`, with no landing lanes (`blockage_for` does not read them). -/
  named : Bool
  /-- The Job is named by the rebase-slot wait: `slotWait`, when nothing else
  names it (`blockage_for` checks the wait last). -/
  slot_wait : Bool
  deriving ToJson, FromJson

def approvedProgressAnswer (i : ApprovedProgressInput) : ApprovedProgressOutput :=
  let s : ApprovedProgress.S := ⟨false, i.blocker, i.needs_rebase, i.own, i.others, []⟩
  let slot := ApprovedProgress.slotWait s
  { named := i.blocker || i.own.isSome || slot, slot_wait := !i.blocker && slot }

/-- `named` is the model's `Named` with no lanes. -/
theorem approvedProgressAnswer_named (i : ApprovedProgressInput) :
    (approvedProgressAnswer i).named = true ↔ ApprovedProgress.Named ⟨false, i.blocker, i.needs_rebase, i.own, i.others, []⟩ := by
  cases hb : i.blocker <;> cases ho : i.own <;>
    simp [approvedProgressAnswer, ApprovedProgress.Named, ApprovedProgress.NamedBefore, ApprovedProgress.lanesFull,
      ApprovedProgress.laneCount, hb, ho]

def approvedProgress : Model := Model.ofFn "approved_progress" .simulator approvedProgressAnswer

/-! ## `branch_bound`: `StepDispatcher#try_node_for` -/

structure BranchBoundInput where
  /-- The depth of the Try the Step belongs to (its `try_id`), or none for a
  plain Step. -/
  try_depth : Option Nat
  /-- A plain Step that is not marked as a branch's: the old fallback lets it
  match any Try of its kind. -/
  matches_any_try : Bool
  /-- How many Trys of the Step's kind the template nests. -/
  k : Nat
  deriving ToJson, FromJson

structure BranchBoundOutput where
  /-- The depth of the Try whose branch the Step's failure expands. -/
  expands : Option Nat
  deriving ToJson, FromJson

def branchBoundAnswer (i : BranchBoundInput) : BranchBoundOutput :=
  let node : BranchBound.StepNode := match i.try_depth with
    | some d => .tryAt d
    | none => .plain
  { expands := BranchBound.expands i.matches_any_try i.k node }

def branchBound : Model := Model.ofFn "branch_bound" .simulator branchBoundAnswer

/-! ## `lock_order`: `Syrus::LockOrder::Checker`, every transaction's row locks

One input is one transaction's lock requests, in the order it took them: the
model and rows of each, whether each row is one the transaction inserted
itself, and whether the request was NOWAIT. The answer says, per request,
whether it inverts the hierarchical order (`hierRank`).

A request adds an edge to the wait-for graph only if it can wait: not NOWAIT
(`nowait_never_waits`), and on at least one row the transaction did not create
(`self_created_never_waits`; a request that returned no rows still counts).
Such a request inverts when a request taken before it, that could also wait,
ranks higher, unless every row it asks for is one the transaction already
holds: locking a held row again never waits. -/

section LockOrderJson
open LockOrder

def lockModelTable : List (LockOrder.Model × String) :=
  [(.appSetting, "AppSetting"), (.user, "User"), (.epic, "Epic"), (.job, "Job"), (.workIntent, "WorkIntent"),
   (.workUnit, "WorkUnit"), (.workflow, "Workflow"), (.step, "Step"), (.run, "Run")]
instance lockModelToJson : ToJson LockOrder.Model := ⟨enumToJson lockModelTable⟩
instance lockModelFromJson : FromJson LockOrder.Model := ⟨enumFromJson "lock model" lockModelTable⟩

end LockOrderJson

structure LockRow where
  id : Nat
  /-- The transaction inserted this row itself. -/
  created : Bool
  deriving ToJson, FromJson

structure LockRequest where
  model : LockOrder.Model
  /-- The rows the locking query (or the write) touched. -/
  rows : List LockRow
  /-- Taken with NOWAIT. -/
  nowait : Bool
  deriving ToJson, FromJson

structure LockOrderInput where
  locks : List LockRequest
  deriving ToJson, FromJson

structure LockOrderOutput where
  /-- Per request, in order: it runs against the hierarchy. -/
  inverts : List Bool
  deriving ToJson, FromJson

def LockRow.origin (r : LockRow) : LockOrder.RowOrigin :=
  if r.created then .createdBy .t1 else .committed

/-- Whether the request can wait on another transaction, from the model's
`waitsForReq`: some row it asks for is one another transaction could hold. -/
def LockRequest.canWait (r : LockRequest) : Bool :=
  !r.nowait && (r.rows.isEmpty || r.rows.any (fun row => LockOrder.waitsForReq r.nowait .t1 row.origin true))

/-- The requests so far that could wait: the highest-ranked model, and every
row they asked for. -/
structure LockHeld where
  top : Option LockOrder.Model := none
  rows : List (LockOrder.Model × Nat) := []

def lockStep (s : LockHeld) (r : LockRequest) : LockHeld × Bool :=
  if !r.canWait then (s, false) else
  let keys := (r.rows.filter (fun row => !row.created)).map (fun row => (r.model, row.id))
  let relock := !keys.isEmpty && keys.all (fun k => s.rows.contains k)
  match s.top with
  | none => ({ top := some r.model, rows := s.rows ++ keys }, false)
  | some t =>
    let inverts := LockOrder.hierRank r.model < LockOrder.hierRank t && !relock
    let top := if LockOrder.hierRank r.model ≤ LockOrder.hierRank t then t else r.model
    ({ top := some top, rows := s.rows ++ keys }, inverts)

def lockInversions : LockHeld → List LockRequest → List Bool
  | _, [] => []
  | s, r :: rest =>
    let (s', b) := lockStep s r
    b :: lockInversions s' rest

def lockOrderAnswer (i : LockOrderInput) : LockOrderOutput :=
  { inverts := lockInversions {} i.locks }

def lockOrder : Model := Model.ofFn "lock_order" .simulator lockOrderAnswer

/-- Ordinary locks, one committed row each, distinct rows. -/
def plainLocks (ms : List LockOrder.Model) : LockOrderInput :=
  { locks := (ms.zip (List.range ms.length)).map (fun (m, i) => ⟨m, [⟨i, false⟩], false⟩) }

/-- Every model, in the hierarchy's order. -/
def hierModels : List LockOrder.Model :=
  [.appSetting, .user, .epic, .job, .workIntent, .workUnit, .workflow, .step, .run]

/-- Two ordinary locks: the second inverts exactly when it ranks below the
first, which is the model's `monotoneH` for the pair. -/
theorem lockOrderAnswer_pair :
    ∀ a ∈ hierModels, ∀ b ∈ hierModels,
      (lockOrderAnswer (plainLocks [a, b])).inverts = [false, !LockOrder.monotoneH [a, b]] := by
  native_decide

/-- Every sequence `Lineage.lock_all!` can take (`lock_all_in_order`) has no
inversion in the answer, and neither does any in-order sequence of all nine. -/
theorem lockOrderAnswer_lock_all :
    ∀ s ∈ LockOrder.subs LockOrder.lineageModels, (lockOrderAnswer (plainLocks s)).inverts.all (· == false) := by
  native_decide

theorem lockOrderAnswer_monotone :
    ∀ s ∈ LockOrder.subs hierModels,
      ((lockOrderAnswer (plainLocks s)).inverts.all (· == false)) = LockOrder.monotoneH s := by
  native_decide

/-- The simulator models. -/
def simulatedModels : List Model := [cascadeReplay, reopenedStepLiveness, approvedProgress, branchBound, lockOrder]

#guard (cascadeReplayAnswer ⟨.none, true, 1, false, false⟩).outcome == .infraRetry
#guard (cascadeReplayAnswer ⟨.none, true, 3, true, false⟩).outcome == .tryBranch
#guard (cascadeReplayAnswer ⟨.none, true, 1, false, true⟩).outcome == .hardFail
-- The stranded Step is the resume repair's.
#guard reopenedStepAnswer ⟨true, true, true, true, false⟩ |>.without_run
-- The incident: three paused rebases name nothing; three running ones name the wait.
#guard !(approvedProgressAnswer ⟨false, true, none, [.blocked, .blocked, .blocked]⟩).named
#guard (approvedProgressAnswer ⟨false, true, none, [.running, .running, .queued]⟩).slot_wait
-- A marked plain Step never expands; a Try expands its own branch.
#guard (branchBoundAnswer ⟨none, false, 3⟩).expands == none
#guard (branchBoundAnswer ⟨some 1, false, 3⟩).expands == some 1
-- The pending-closure cascade before NY40 inverts at its Job; after, nothing does.
#guard (lockOrderAnswer (plainLocks LockOrder.closureLineageBefore)).inverts == [false, false, true, true, true]
#guard (lockOrderAnswer (plainLocks LockOrder.closureLineageAfter)).inverts.all (· == false)
-- A row the transaction created, a NOWAIT lock and a relock never invert.
#guard (lockOrderAnswer ⟨[⟨.workflow, [⟨1, false⟩], false⟩, ⟨.job, [⟨2, true⟩], false⟩]⟩).inverts == [false, false]
#guard (lockOrderAnswer ⟨[⟨.workflow, [⟨1, false⟩], false⟩, ⟨.user, [⟨2, false⟩], true⟩]⟩).inverts == [false, false]
#guard (lockOrderAnswer ⟨[⟨.job, [⟨1, false⟩], false⟩, ⟨.workflow, [⟨2, false⟩], false⟩,
    ⟨.job, [⟨1, false⟩], false⟩]⟩).inverts == [false, false, false]
#guard (lockOrderAnswer ⟨[⟨.workflow, [⟨2, false⟩], false⟩, ⟨.job, [⟨1, false⟩, ⟨3, false⟩], false⟩]⟩).inverts == [false, true]
-- A mixed batch only inverts when it adds a previously unheld committed row.
#guard (lockOrderAnswer ⟨[⟨.job, [⟨1, false⟩], false⟩, ⟨.workflow, [⟨2, false⟩], false⟩,
    ⟨.job, [⟨1, false⟩, ⟨3, true⟩], false⟩,
    ⟨.job, [⟨1, false⟩, ⟨3, true⟩, ⟨4, false⟩], false⟩]⟩).inverts == [false, false, false, true]

end Oracle
end SyrusModel
