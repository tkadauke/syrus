import AchievementsModel.UnlockOnce
import SyrusModel.Oracle.Protocol

/-!
# The achievements decisions as oracle models (formal/ORACLE.md)

Served by `achievements_oracle` (`AchievementsModel.Oracle`). Each model's
answer is the model's own definition; `formal/regenerate-fixtures` writes
`plugins/achievements/formal/fixtures/<name>.json`, which the specs under
`plugins/achievements/spec/formal/` compare with the Ruby.
-/

namespace AchievementsModel
namespace Conformance

open Lean SyrusModel.Oracle UnlockOnce

/-! ## `unlock_once`: two deliveries of one event through `Achievements::Evaluation` -/

structure EventJson where
  delivery : Nat
  /-- `lookup` (`Unlock.record!`'s `find_by`), `validate` (`save!`'s
  validations, including the uniqueness check), `insert` (the INSERT). -/
  event : String
  deriving ToJson, FromJson

structure UnlockOnceInput where
  events : List EventJson
  deriving ToJson, FromJson

structure UnlockOnceOutput where
  /-- Unlock rows for the (definition, owner) after both deliveries. -/
  rows : Nat
  /-- Per delivery: `created`, `existing`, `invalid` or `pending`. -/
  outcomes : List String
  deriving ToJson, FromJson

def outName : Out → String
  | .pending => "pending" | .created => "created" | .existing => "existing" | .invalid => "invalid"

def evJson : Ev → EventJson
  | .lookup d => ⟨d.val, "lookup"⟩
  | .validate d => ⟨d.val, "validate"⟩
  | .insert d => ⟨d.val, "insert"⟩

def decodeEv (e : EventJson) : Except String Ev := do
  if h : e.delivery < 2 then
    let d : Fin 2 := ⟨e.delivery, h⟩
    match e.event with
    | "lookup" => pure (.lookup d)
    | "validate" => pure (.validate d)
    | "insert" => pure (.insert d)
    | other => throw s!"unknown event {other.quote}"
  else throw s!"delivery {e.delivery} out of range"

/-- `run true init`: the unique index is present, as in the schema. -/
def unlockOnceAnswer (i : UnlockOnceInput) : Except String UnlockOnceOutput := do
  let es ← i.events.mapM decodeEv
  let s := run true init es
  pure { rows := s.rows, outcomes := [outName (s.out 0), outName (s.out 1)] }

/-- Every interleaving of the two deliveries (`orders`, 20 of them). -/
def unlockOnce : Model :=
  Model.ofPartial "unlock_once" .fixture unlockOnceAnswer
    (orders.map fun es => ⟨es.map evJson⟩)

/-- The achievements models, in fixture order. -/
def models : List Model := [unlockOnce]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard unlockOnce.fixtureInputs.length == 20
-- Every case answers one row and one `created`, as the theorems say.
#guard orders.all fun es =>
  match unlockOnceAnswer ⟨es.map evJson⟩ with
  | .ok o => o.rows == 1 && (o.outcomes.filter (· == "created")).length == 1 && !o.outcomes.contains "pending"
  | .error _ => false
#guard (unlockOnce.answer (toJson ({ events := [⟨2, "lookup"⟩] } : UnlockOnceInput))).toOption.isNone

end Conformance
end AchievementsModel
