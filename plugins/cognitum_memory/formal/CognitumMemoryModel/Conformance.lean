import CognitumMemoryModel.RememberOutcome
import SyrusModel.Oracle.Protocol

/-!
# The cognitum_memory decisions as oracle models (formal/ORACLE.md)

Served by `cognitum_memory_oracle` (`CognitumMemoryModel.Oracle`). Each
model's answer is the model's own definition; `formal/regenerate-fixtures`
writes `plugins/cognitum_memory/formal/fixtures/<name>.json`, which the specs
under `plugins/cognitum_memory/spec/formal/` compare with the Ruby.
-/

namespace CognitumMemoryModel
namespace Conformance

open Lean SyrusModel.Oracle RememberOutcome

/-! ## `remember_outcome`: `CognitumMemory::WriteMemoryTool.call` over a status-bearing answer -/

/-- The raw `status` string of Cognitum's answer, empty when it has none. -/
structure OutcomeInput where
  raw_status : String
  deriving ToJson, FromJson

structure OutcomeOutput where
  /-- The status the tool reports, `Client`'s names. -/
  status : String
  /-- The tool's reply claims the memory was saved. -/
  claims_save : Bool
  deriving ToJson, FromJson

def statusName : St → String
  | .saved => "saved" | .pending => "pending_confirmation" | .drafted => "drafted"
  | .rejected => "rejected" | .unknown => "unknown"

def rawOf : String → Raw
  | "saved" => .saved
  | "pending" => .pending
  | "draft" => .draft
  | "declined" => .rejected
  | "" => .absent
  | _ => .other

def outcome (i : OutcomeInput) : OutcomeOutput :=
  let st := classify (rawOf i.raw_status)
  { status := statusName st, claims_save := claimsSave st }

/-- One representative status per kind. -/
def rememberOutcome : Model :=
  Model.ofFn "remember_outcome" .fixture outcome
    (["saved", "pending", "draft", "declined", "", "bogus"].map fun s => ⟨s⟩)

/-- The cognitum_memory models, in fixture order. -/
def models : List Model := [rememberOutcome]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard rememberOutcome.fixtureInputs.length == 6
-- Only a saved status claims a save (`saved_only_when_structured`).
#guard (["saved", "pending", "draft", "declined", "", "bogus"].filter fun s => (outcome ⟨s⟩).claims_save) == ["saved"]

end Conformance
end CognitumMemoryModel
