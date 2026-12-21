import SyrusModel.WorkflowSuccess
import SyrusModel.Oracle.Protocol

namespace SyrusModel
namespace Oracle
namespace WorkflowSuccessOracle

open Lean
open WorkflowSuccess

def stateTable : List (State × String) :=
  [(.succeeded, "succeeded"), (.failed, "failed"), (.cancelled, "cancelled"),
   (.skipped, "skipped"), (.other, "other")]
instance : ToJson State := ⟨enumToJson stateTable⟩
instance : FromJson State := ⟨enumFromJson "step state" stateTable⟩

inductive Publication
  | noKinds | noStep | succeeded | ownClosure | existingPr | infrastructure | preflight | missing
  deriving DecidableEq, Repr

def publicationTable : List (Publication × String) :=
  [(.noKinds, "no_kinds"), (.noStep, "no_step"), (.succeeded, "succeeded"),
   (.ownClosure, "own_closure"), (.existingPr, "existing_pr"),
   (.infrastructure, "infrastructure"), (.preflight, "preflight"), (.missing, "missing")]
instance : ToJson Publication := ⟨enumToJson publicationTable⟩
instance : FromJson Publication := ⟨enumFromJson "publication case" publicationTable⟩

inductive FinishJson | wait | hardFail | succeed | unchanged
  deriving DecidableEq, Repr
def finishTable : List (FinishJson × String) :=
  [(.wait, "wait"), (.hardFail, "hard_fail"), (.succeed, "succeed"), (.unchanged, "unchanged")]
instance : ToJson FinishJson := ⟨enumToJson finishTable⟩

structure StepJson where
  state : State
  terminal_superseded : Bool
  barrier_superseded : Bool
  barrier : Bool
  advances_on_failure : Bool
  handled_by_try_branch : Bool
  deriving ToJson, FromJson

structure Input where
  steps : List StepJson
  publication : Publication
  live_descendants : Bool
  may_succeed : Bool
  deriving ToJson, FromJson

structure Output where
  uncleared_barrier : Bool
  terminal_outcome : String
  publication_missing : Bool
  finish : FinishJson
  deriving ToJson

def publicationMissing : Publication → Bool | .missing => true | _ => false
def finishJson : Finish → FinishJson
  | .wait => .wait | .hardFail => .hardFail | .succeed => .succeed | .unchanged => .unchanged
def outcomeJson : Outcome → String
  | .succeeded => "succeeded" | .failed => "failed" | .unfinished => "unfinished"

def answer (i : Input) : Output :=
  let steps := i.steps.map fun s =>
    ⟨s.state, s.terminal_superseded, s.barrier_superseded, s.barrier,
      s.advances_on_failure, s.handled_by_try_branch⟩
  { uncleared_barrier := unclearedBarrier steps
    terminal_outcome := outcomeJson (terminalOutcome steps)
    publication_missing := publicationMissing i.publication
    finish := finishJson (finish i.live_descendants (publicationMissing i.publication) i.may_succeed steps) }

def variants : List StepJson :=
  [⟨.succeeded, false, false, false, false, false⟩,
   ⟨.failed, false, false, false, false, false⟩,
   ⟨.failed, false, false, false, true, false⟩,
   ⟨.failed, false, false, true, true, false⟩,
   ⟨.failed, false, false, false, false, true⟩,
   ⟨.cancelled, false, false, false, false, false⟩,
   ⟨.skipped, false, false, false, true, false⟩,
   ⟨.other, false, false, false, false, false⟩,
   ⟨.failed, true, true, false, false, false⟩,
   -- A manual grade-loop restart supersedes terminal selection but not the barrier.
   ⟨.failed, true, false, true, true, false⟩]

def stepLists : List (List StepJson) :=
  [[]] ++ variants.map (fun a => [a]) ++ variants.flatMap fun a => variants.map fun b => [a, b]

def cases : List Input :=
  (stepLists.map fun steps =>
    ({ steps := steps, publication := .noKinds, live_descendants := false, may_succeed := true } : Input))
  ++ [⟨[], .noKinds, false, false⟩, ⟨[], .noKinds, true, false⟩, ⟨[], .noKinds, true, true⟩]
  ++ publicationTable.map fun (publication, _) =>
    ({ steps := [], publication := publication, live_descendants := false, may_succeed := true } : Input)

def model : Model := Model.ofFn "workflow_success" .fixture answer cases

#guard cases.length == 122

end WorkflowSuccessOracle

def workflowSuccessModels : List Model := [WorkflowSuccessOracle.model]

end Oracle
end SyrusModel
