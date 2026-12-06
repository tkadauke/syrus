import SdlcPipelineModel.StagePlacement
import SdlcPipelineModel.HistoryPlacement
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

/-! ## `history_placement`: `SdlcPipeline::History#stage_at` -/

open HistoryPlacement in
/-- Timeline events as the spec records them. -/
def evTable : List (Ev × String) :=
  [(.deployed 0, "deployed:staging"), (.deployed 1, "deployed:production"), (.reopened, "reopened"),
   (.moved, "moved"), (.reclosed, "reclosed")]

structure HistoryPlacementInput where
  /-- The Job's state before the events. -/
  state : String
  /-- In order: a status reached for a deployment stage, a recorded reopen
  (to triaging), a recorded move between active states, a recorded re-close
  (to closed). -/
  events : List String
  deriving ToJson, FromJson

/-- The state after one event, as the spec records it: a reopen goes to
triaging, a move from running to implemented and from any other active state
to running, a re-close to closed. -/
def stateAfter (st : St) : HistoryPlacement.Ev → St
  | .deployed _ => st
  | .reopened => .triaging
  | .moved => if st == .running then .implemented else .running
  | .reclosed => .closed

/-- The column after the events. With no events the Job is placed by its
state (`historyKey`). Events start from a closed Job without landing
evidence: `placeAfter .now` names the deployment stage, and `none` places the
Job by the state the events leave it in. A move needs an active Job, so a
move while the Job is closed is outside the model, as is any start other
than closed. -/
def historyPlacementAnswer (i : HistoryPlacementInput) : Except String Json := do
  let st ← enumFromJson "job state" stateTable (toJson i.state)
  let es ← i.events.mapM fun e => enumFromJson "event" evTable (toJson e)
  if es.isEmpty then
    return Json.mkObj [("stage", stageJson (HistoryPlacement.historyKey true st))]
  if st != .closed then
    throw s!"events start from a closed Job, not {i.state}"
  let some final := es.foldlM (init := St.closed) (fun s e =>
      if e == .moved && s == .closed then none else some (stateAfter s e))
    | throw "a move needs an active Job"
  let col := match HistoryPlacement.placeAfter .now es with
    | some k => some (Col.deploy k)
    | none => HistoryPlacement.historyKey true final
  return Json.mkObj [("stage", stageJson col)]

def stateName (s : St) : String := ((stateTable.find? (·.1 == s)).map (·.2)).getD "?"

def evName (e : HistoryPlacement.Ev) : String := ((evTable.find? (·.1 == e)).map (·.2)).getD "?"

/-- A move before any reopen, or right after a re-close, finds the Job closed. -/
def moveWhileClosed (es : List HistoryPlacement.Ev) : Bool :=
  (es.foldl (fun (s : Option St) e => s.bind fun s =>
    if e == .moved && s == .closed then none else some (stateAfter s e)) (some .closed)).isNone

/-- Every state with no events, then every nonempty order of up to three
events (`HistoryPlacement.orders`) from a closed Job that never moves while
closed. -/
def historyPlacement : Model :=
  Model.ofPartial "history_placement" .fixture historyPlacementAnswer
    (states.map (fun s => ⟨stateName s, []⟩) ++
      (HistoryPlacement.orders.filter fun es => es != [] && !moveWhileClosed es).map fun es =>
        ⟨"closed", es.map evName⟩)

/-- The sdlc_pipeline models, in fixture order. -/
def models : List Model := [stagePlacement, historyPlacement]

-- The state table names every state the model enumerates, once.
#guard states.all fun s => (stateTable.filter (·.1 == s)).length == 1
#guard stateTable.length == states.length
#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard evTable.length == HistoryPlacement.evs.length
#guard HistoryPlacement.evs.all fun e => (evTable.filter (·.1 == e)).length == 1
#guard models.map (·.fixtureInputs.length) ==
  [208, 13 + (HistoryPlacement.orders.filter fun es => es != [] && !moveWhileClosed es).length]
-- A deployment then a reopen: Triaging; closed again: back in the deployment column.
#guard (historyPlacement.answer (toJson ({ state := "closed", events := ["deployed:staging", "reopened"] } : HistoryPlacementInput))).toOption ==
  some (Json.mkObj [("stage", toJson "triaging")])
#guard (historyPlacement.answer (toJson ({ state := "closed", events := ["deployed:staging", "reopened", "reclosed"] } : HistoryPlacementInput))).toOption ==
  some (Json.mkObj [("stage", toJson "deployment:staging")])
-- A stage reached after the reopen leaves the active Job where its state is.
#guard (historyPlacement.answer (toJson ({ state := "closed", events := ["reopened", "deployed:production", "moved"] } : HistoryPlacementInput))).toOption ==
  some (Json.mkObj [("stage", toJson "implementing")])
#guard (historyPlacement.answer (toJson ({ state := "triaging", events := ["deployed:staging"] } : HistoryPlacementInput))).toOption.isNone
#guard (historyPlacement.answer (toJson ({ state := "closed", events := ["moved"] } : HistoryPlacementInput))).toOption.isNone
-- The fixture's answer is the proved placement: each input decodes back to its Job.
#guard jobs.all fun j =>
  (stagePlacement.answer (toJson (ofJob j))).toOption == some (Json.mkObj [("stage", stageJson (place true j))])
-- A reopened Job in triage with an earlier landing sits in Triaging.
#guard (stagePlacement.answer (toJson (ofJob ⟨.triaging, true, true, (true, true)⟩))).toOption ==
  some (Json.mkObj [("stage", toJson "triaging")])
#guard (stagePlacement.answer (toJson { ofJob ⟨.closed, false, false, (false, false)⟩ with state := "nope" })).toOption.isNone

end Conformance
end SdlcPipelineModel
