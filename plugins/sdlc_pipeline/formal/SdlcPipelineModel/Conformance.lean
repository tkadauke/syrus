import SdlcPipelineModel.StagePlacement
import SyrusModel.Oracle.Protocol

/-!
# The sdlc_pipeline decisions as oracle models (formal/ORACLE.md, step 5)

Served by `sdlc_pipeline_oracle` (`SdlcPipelineModel.Oracle`). Each model's
answer is the model's own definition; `formal/regenerate-fixtures` writes
`plugins/sdlc_pipeline/formal/fixtures/<name>.json`, which the specs under
`plugins/sdlc_pipeline/spec/formal/` compare with the Ruby.
-/

namespace SdlcPipelineModel
namespace Conformance

open Lean SyrusModel.Oracle StagePlacement

/-! ## `stage_placement`: `SdlcPipeline::Stage.for` over `Stage.entries` -/

/-- Job states as `Job`'s AASM names them. -/
def stateTable : List (St × String) :=
  [(.backlog, "backlog"), (.needsTriage, "needs_triage"), (.triaging, "triaging"),
   (.blockedByEpic, "blocked_by_epic"), (.queued, "queued"), (.running, "running"),
   (.implemented, "implemented"), (.coding, "coding"), (.failed, "failed"),
   (.noChangeNeeded, "no_change_needed"), (.approved, "approved"), (.landing, "landing"),
   (.closed, "closed")]

/-- The two deployment stages, in `.syrus.yml` order. -/
def deploymentNames : List String := ["staging", "production"]

/-- A column as its `Stage::Entry#key`. -/
def colKey : Col → String
  | .triaging => "triaging"
  | .ready => "ready"
  | .implementing => "implementing"
  | .review => "review"
  | .landing => "landing"
  | .landed => "landed"
  | .deploy i => "deployment:" ++ (deploymentNames[i]?.getD "?")

structure StagePlacementInput where
  state : String
  landed_sha : Bool
  /-- `closure_reason` is one of `Epic::SUCCESSFUL_JOB_CLOSURE_REASONS`. -/
  successful_closure : Bool
  /-- Deployment statuses for the configured stages, in order. -/
  staging : Bool
  production : Bool
  deriving ToJson, FromJson

def toJob (i : StagePlacementInput) : Except String J := do
  let st ← enumFromJson "job state" stateTable (toJson i.state)
  pure ⟨st, i.landed_sha, i.successful_closure, (i.staging, i.production)⟩

def ofJob (j : J) : StagePlacementInput :=
  { state := ((stateTable.find? (·.1 == j.st)).map (·.2)).getD "?", landed_sha := j.landedSha,
    successful_closure := j.successfulClosure, staging := j.reached.1, production := j.reached.2 }

/-- The column key, or `null` when no entry matches (the pipeline omits the Job). -/
def stageJson : Option Col → Json
  | some c => toJson (colKey c)
  | none => Json.null

def stagePlacementAnswer (i : StagePlacementInput) : Except String Json := do
  let j ← toJob i
  pure <| Json.mkObj [("stage", stageJson (place true j))]

/-- As `StagePlacement.place true` over `StagePlacement.jobs`: every state,
landed commit, closure outcome and pair of deployment statuses. -/
def stagePlacement : Model :=
  Model.ofPartial "stage_placement" .fixture stagePlacementAnswer (jobs.map ofJob)

/-- The sdlc_pipeline models, in fixture order. -/
def models : List Model := [stagePlacement]

-- The state table names every state the model enumerates, once.
#guard states.all fun s => (stateTable.filter (·.1 == s)).length == 1
#guard stateTable.length == states.length
#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard models.map (·.fixtureInputs.length) == [208]
-- The fixture's answer is the proved placement: each input decodes back to its Job.
#guard jobs.all fun j =>
  (stagePlacement.answer (toJson (ofJob j))).toOption == some (Json.mkObj [("stage", stageJson (place true j))])
-- A reopened Job in triage with an earlier landing sits in Triaging.
#guard (stagePlacement.answer (toJson (ofJob ⟨.triaging, true, true, (true, true)⟩))).toOption ==
  some (Json.mkObj [("stage", toJson "triaging")])
#guard (stagePlacement.answer (toJson { ofJob ⟨.closed, false, false, (false, false)⟩ with state := "nope" })).toOption.isNone

end Conformance
end SdlcPipelineModel
