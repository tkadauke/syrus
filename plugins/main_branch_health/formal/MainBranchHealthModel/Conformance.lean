import MainBranchHealthModel.Verdict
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

/-- The main_branch_health models, in fixture order. -/
def models : List Model := [verdict]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard models.map (·.fixtureInputs.length) == [20]
-- Every signal has its stored name, so no case is built from a missing one.
#guard Verdict.cis.all (fun c => (enumToJson ciTable c) != Json.null) &&
  Verdict.graders.all (fun g => (enumToJson graderTable g) != Json.null)
-- A pending (unknown) CI under passing graders is not healthy.
#guard (verdict.answer (toJson ({ ci_health := "unknown", grader_health := "healthy" } : VerdictInput))).toOption ==
  some (toJson ({ health := "unknown" } : VerdictOutput))
#guard (verdict.answer (toJson ({ ci_health := "pending", grader_health := "healthy" } : VerdictInput))).toOption.isNone

end Conformance
end MainBranchHealthModel
