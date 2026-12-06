import CognitionMemoryModel.RememberOutcome
import SyrusModel.Oracle.Protocol

/-!
# The cognition_memory decisions as oracle models (formal/ORACLE.md)

Served by `cognition_memory_oracle` (`CognitionMemoryModel.Oracle`). Each
model's answer is the model's own definition; `formal/regenerate-fixtures`
writes `plugins/cognition_memory/formal/fixtures/<name>.json`, which the specs
under `plugins/cognition_memory/spec/formal/` compare with the Ruby.
-/

namespace CognitionMemoryModel
namespace Conformance

open Lean SyrusModel.Oracle RememberOutcome

/-! ## `remember_outcome`: `CognitionMemory::WriteMemoryTool.call` over a message-only answer -/

/-- Which of `normalize_remember`'s message patterns Cognition's message
matches. -/
structure OutcomeInput where
  confirm : Bool
  draft : Bool
  reject : Bool
  negation : Bool
  save_word : Bool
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

/-- `classify true`: the message branch with the negation rule. -/
def outcome (i : OutcomeInput) : OutcomeOutput :=
  let st := classify true ⟨i.confirm, i.draft, i.reject, i.negation, i.save_word⟩
  { status := statusName st, claims_save := claimsSave st }

/-- Every combination of message features (`msgs`, 32 of them). -/
def rememberOutcome : Model :=
  Model.ofFn "remember_outcome" .fixture outcome
    (msgs.map fun m => ⟨m.confirm, m.draft, m.reject, m.negation, m.saveWord⟩)

/-- The cognition_memory models, in fixture order. -/
def models : List Model := [rememberOutcome]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard rememberOutcome.fixtureInputs.length == 32
-- Exactly one message is a save: save wording and nothing else
-- (`saved_only_when_affirmed`), and only it claims one.
#guard (msgs.filter fun m => (outcome ⟨m.confirm, m.draft, m.reject, m.negation, m.saveWord⟩).claims_save) ==
  [⟨false, false, false, false, true⟩]

end Conformance
end CognitionMemoryModel
