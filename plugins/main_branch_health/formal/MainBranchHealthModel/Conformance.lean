import MainBranchHealthModel.Verdict
import MainBranchHealthModel.RepairApproval
import MainBranchHealthModel.QueuedBlockRelease
import MainBranchHealthModel.PreflightVerdict
import SyrusModel.Oracle.Protocol

/-!
# The main_branch_health decisions as oracle models (formal/ORACLE.md)

Served by `main_branch_health_oracle` (`MainBranchHealthModel.Oracle`). Each
model's answer is the model's own definition; `formal/regenerate-fixtures`
writes `plugins/main_branch_health/formal/fixtures/<name>.json`, which the
specs under `plugins/main_branch_health/spec/formal/` compare with the Ruby.
-/

namespace MainBranchHealthModel
namespace Conformance

open Lean SyrusModel.Oracle

/-! ## `main_branch_verdict`: `MainBranchHealth::HealthCheck#health` -/

/-- The stored `ci_health` strings, `Repository::CI_HEALTH_STATES`. -/
def ciTable : List (Verdict.Ci × String) :=
  [(.healthy, "healthy"), (.broken, "broken"), (.notConfigured, "not_configured"),
   (.inconclusive, "inconclusive"), (.unknown, "unknown")]

/-- The stored `grader_health` strings, `Repository::GRADER_HEALTH_STATES`. -/
def graderTable : List (Verdict.Grader × String) :=
  [(.healthy, "healthy"), (.broken, "broken"), (.inconclusive, "inconclusive"), (.unknown, "unknown")]

def healthTable : List (Verdict.Health × String) :=
  [(.healthy, "healthy"), (.broken, "broken"), (.inconclusive, "inconclusive"), (.unknown, "unknown")]

structure VerdictInput where
  ci_health : String
  grader_health : String
  deriving ToJson, FromJson

structure VerdictOutput where
  health : String
  deriving ToJson, FromJson

def verdictAnswer (i : VerdictInput) : Except String VerdictOutput := do
  let ci ← enumFromJson "ci health" ciTable (toJson i.ci_health)
  let g ← enumFromJson "grader health" graderTable (toJson i.grader_health)
  match (enumToJson healthTable (Verdict.health ci g)).getStr? with
  | .ok h => pure { health := h }
  | .error e => throw e

/-- As `Verdict.health` over every pair of signals (`Verdict.cis` ×
`Verdict.graders`): 20 cases. -/
def verdict : Model :=
  Model.ofPartial "main_branch_verdict" .fixture verdictAnswer
    (Verdict.cis.flatMap fun c => Verdict.graders.map fun g =>
      ⟨(enumToJson ciTable c).getStr?.toOption.getD "", (enumToJson graderTable g).getStr?.toOption.getD ""⟩)

/-! ## `repair_approval`: `MainBranchRepairAutoApprover#call` -/

structure RepairInput where
  repair : Bool
  enabled : Bool
  implemented : Bool
  approvable : Bool
  warning_pending : Bool
  deriving ToJson, FromJson

structure RepairOutput where
  /-- The skip reason, or `approved`. -/
  result : String
  deriving ToJson, FromJson

def repairAnswer (i : RepairInput) : RepairOutput :=
  { result := (RepairApproval.decide ⟨i.repair, i.enabled, i.implemented, i.approvable, i.warning_pending⟩).getD "approved" }

/-- As `RepairApproval.decide` over every combination of its inputs
(`RepairApproval.ins`): 32 cases. -/
def repairApproval : Model :=
  Model.ofFn "repair_approval" .fixture repairAnswer
    (RepairApproval.ins.map fun i => ⟨i.repair, i.enabled, i.implemented, i.approvable, i.warningPending⟩)

/-! ## `queued_main_health_block`: placement and release triggers -/

def triggerTable : List (QueuedBlockRelease.Trigger × String) :=
  [(.admission, "admission"), (.recovery, "recovery"), (.abandonment, "abandonment")]

structure QueuedBlockInput where
  queued : Bool
  has_run : Bool
  gate : Bool
  trigger : String
  deriving ToJson, FromJson

structure QueuedBlockOutput where
  placed : Bool
  wake_scheduled : Bool
  released : Bool
  deriving ToJson, FromJson

def queuedBlockAnswer (i : QueuedBlockInput) : Except String QueuedBlockOutput := do
  let trigger ← enumFromJson "release trigger" triggerTable (toJson i.trigger)
  let input : QueuedBlockRelease.In := ⟨i.queued, i.has_run, i.gate, trigger⟩
  let placed := QueuedBlockRelease.place input
  let after := QueuedBlockRelease.release trigger placed
  pure ⟨placed.blocked, placed.wakeScheduled, QueuedBlockRelease.released after⟩

def queuedMainHealthBlock : Model :=
  Model.ofPartial "queued_main_health_block" .fixture queuedBlockAnswer
    (QueuedBlockRelease.inputs.map fun i =>
      ⟨i.queued, i.hasRun, i.gate,
        (enumToJson triggerTable i.trigger).getStr?.toOption.getD ""⟩)

/-! ## `main_repair_preflight_verdict` -/

def statusTable : List (PreflightVerdict.Status × String) :=
  [(.succeeded, "succeeded"), (.testFailed, "test_failed"),
   (.infrastructureFailed, "infrastructure_failed"), (.skipped, "skipped")]

def collectTable : List (PreflightVerdict.Collect × String) :=
  [(.pass, "pass"), (.repair, "repair"), (.retry, "retry"), (.inconclusive, "inconclusive")]

structure PreflightInput where
  required : Bool
  status : String
  attempt : Nat
  source_evidence : String
  evidence_current : Bool
  deriving ToJson, FromJson

structure PreflightOutput where
  verdict : String
  healthy : Bool
  deriving ToJson, FromJson

def preflightAnswer (i : PreflightInput) : Except String PreflightOutput := do
  let status ← enumFromJson "preflight status" statusTable (toJson i.status)
  let sourceEvidenceComplete ← match i.source_evidence with
    | "complete" => pure true
    | "missing" | "disagreeing" => pure false
    | other => throw s!"unknown source evidence: {other}"
  let verdict := PreflightVerdict.collect [⟨i.required, status, i.attempt⟩] sourceEvidenceComplete
  let verdictName ← (enumToJson collectTable verdict).getStr?
  let completion := PreflightVerdict.afterSuccess verdict i.evidence_current i.evidence_current
  pure ⟨verdictName, completion == .healthy⟩

def preflightInputs : List PreflightInput :=
  [true, false].flatMap fun required =>
    statusTable.flatMap fun (_, status) =>
      [0, 2].flatMap fun attempt =>
        ["complete", "missing", "disagreeing"].flatMap fun sourceEvidence =>
          [true, false].map fun current => ⟨required, status, attempt, sourceEvidence, current⟩

def mainRepairPreflightVerdict : Model :=
  Model.ofPartial "main_repair_preflight_verdict" .fixture preflightAnswer preflightInputs

/-- The main_branch_health models, in fixture order. -/
def models : List Model := [verdict, repairApproval, queuedMainHealthBlock, mainRepairPreflightVerdict]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard models.map (·.fixtureInputs.length) == [20, 32, 24, 96]
-- The warning holds an otherwise approvable repair.
#guard (repairAnswer ⟨true, true, true, true, true⟩).result == "evidence_warning_pending"
#guard (repairAnswer ⟨true, true, true, true, false⟩).result == "approved"
-- Every signal has its stored name, so no case is built from a missing one.
#guard Verdict.cis.all (fun c => (enumToJson ciTable c) != Json.null) &&
  Verdict.graders.all (fun g => (enumToJson graderTable g) != Json.null)
-- A pending (unknown) CI under passing graders is not healthy.
#guard (verdict.answer (toJson ({ ci_health := "unknown", grader_health := "healthy" } : VerdictInput))).toOption ==
  some (toJson ({ health := "unknown" } : VerdictOutput))
#guard (verdict.answer (toJson ({ ci_health := "pending", grader_health := "healthy" } : VerdictInput))).toOption.isNone

end Conformance
end MainBranchHealthModel
