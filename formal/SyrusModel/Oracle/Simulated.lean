import SyrusModel.CascadeReplay
import SyrusModel.ReopenedStepLiveness
import SyrusModel.ApprovedProgress
import SyrusModel.BranchBound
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

/-- The simulator models. -/
def simulatedModels : List Model := [cascadeReplay, reopenedStepLiveness, approvedProgress, branchBound]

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

end Oracle
end SyrusModel
