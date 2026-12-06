import LinearSourceModel.LinearIngestion
import SyrusModel.Oracle.Protocol

/-!
# The linear_source decisions as oracle models (formal/ORACLE.md)

Served by `linear_source_oracle` (`LinearSourceModel.Oracle`);
`formal/regenerate-fixtures` writes
`plugins/linear_source/formal/fixtures/<name>.json`, which the specs under
`plugins/linear_source/spec/formal/` compare with the Ruby.

* `linear_ingestion`: `IssueIngestion.run true` (the model
  `LinearIngestion` restates) over each of the six interleavings of two
  polls of one new Linear issue, once for a plain issue and once for an
  issue carrying a child-of-Epic marker. Both creation paths go through
  `create_issue_job_once`, so the model's answer does not depend on which.
-/

namespace LinearSourceModel
namespace Conformance

open Lean SyrusModel.Oracle SyrusModel.IssueIngestion

/-! ## `linear_ingestion`: `InputSources::Linear#poll!` (`ingest`, `create_issue_job_once`) -/

structure IngestionEvent where
  /-- Which of the two polls, 0 or 1. -/
  poll : Nat
  /-- `"check"`: the poll looks up an existing Job (`existing_job_for_issue`).
  `"create"`: it ingests the issue. -/
  event : String
  deriving ToJson, FromJson

structure LinearIngestionInput where
  events : List IngestionEvent
  /-- The issue carries a child-of-Epic marker (`ingest_with_epic_marker!`). -/
  epic_child : Bool
  deriving ToJson, FromJson

structure LinearIngestionOutput where
  /-- Jobs for the issue after both polls. -/
  jobs : Nat
  deriving ToJson, FromJson

def eventOf (e : IngestionEvent) : Except String Ev :=
  if h : e.poll < 2 then
    match e.event with
    | "check" => pure (.snapshot ⟨e.poll, h⟩)
    | "create" => pure (.create ⟨e.poll, h⟩)
    | other => throw s!"unknown event {other.quote}"
  else throw s!"poll {e.poll} out of range"

def eventToJson : Ev → IngestionEvent
  | .snapshot p => ⟨p.val, "check"⟩
  | .create p => ⟨p.val, "create"⟩

def linearIngestionAnswer (i : LinearIngestionInput) : Except String LinearIngestionOutput := do
  let es ← i.events.mapM eventOf
  pure { jobs := (run true init es).jobs }

def linearIngestion : Model :=
  Model.ofPartial "linear_ingestion" .fixture linearIngestionAnswer
    ([false, true].flatMap fun child => interleavings.map fun es => ⟨es.map eventToJson, child⟩)

/-- The linear_source models, in fixture order. -/
def models : List Model := [linearIngestion]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard linearIngestion.fixtureInputs.length == 12
-- `linear_at_most_one_job` and `linear_issue_gets_a_job`: every interleaving ends with one Job.
#guard [false, true].all fun child => interleavings.all fun es =>
  (linearIngestionAnswer ⟨es.map eventToJson, child⟩).toOption.map (·.jobs) == some 1
#guard (linearIngestionAnswer ⟨[⟨2, "check"⟩], false⟩).toOption.isNone

end Conformance
end LinearSourceModel
