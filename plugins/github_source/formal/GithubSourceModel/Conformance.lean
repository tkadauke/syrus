import GithubSourceModel.IssueIngestion
import SyrusModel.Oracle.Protocol

namespace GithubSourceModel
namespace Conformance

open Lean SyrusModel.Oracle SyrusModel.IssueIngestion

structure IngestionEvent where
  poll : Nat
  event : String
  deriving ToJson, FromJson

structure Input where
  events : List IngestionEvent
  deriving ToJson, FromJson

structure Output where
  jobs : Nat
  deriving ToJson, FromJson

def eventOf (e : IngestionEvent) : Except String Ev :=
  if h : e.poll < 2 then
    match e.event with
    | "snapshot" => pure (.snapshot ⟨e.poll, h⟩)
    | "create" => pure (.create ⟨e.poll, h⟩)
    | other => throw s!"unknown event {other.quote}"
  else throw s!"poll {e.poll} out of range"

def eventToJson : Ev → IngestionEvent
  | .snapshot p => ⟨p.val, "snapshot"⟩
  | .create p => ⟨p.val, "create"⟩

def answer (i : Input) : Except String Output := do
  let es ← i.events.mapM eventOf
  pure { jobs := (run true init es).jobs }

def issueIngestion : Model :=
  Model.ofPartial "issue_ingestion" .fixture answer
    (interleavings.map fun es => ⟨es.map eventToJson⟩)

def models : List Model := [issueIngestion]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome

end Conformance
end GithubSourceModel
