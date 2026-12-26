import AchievementsModel.UnlockOnce
import AchievementsModel.CounterOnce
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

structure CounterActionJson where
  kind : String
  events : List Nat
  deriving ToJson, FromJson

structure CounterInput where
  threshold : Nat
  actions : List CounterActionJson
  deriving ToJson, FromJson

structure CounterOutput where
  value : Nat
  observations : List Nat
  deriving ToJson, FromJson

def decodeCounterAction (action : CounterActionJson) : Except String CounterOnce.Action :=
  match action.kind, action.events with
  | "observe", [event] => pure (.observe event)
  | "seed", events => pure (.seed events)
  | "observe", _ => throw "observe requires exactly one event"
  | kind, _ => throw s!"unknown action {kind.quote}"

def counterAnswer (input : CounterInput) : Except String CounterOutput := do
  let actions ← input.actions.mapM decodeCounterAction
  let state := CounterOnce.run input.threshold CounterOnce.init actions
  pure { value := state.value, observations := state.observations.eraseDups.mergeSort }

def counterInputs : List CounterInput :=
  [ ⟨3, [⟨"observe", [1]⟩, ⟨"seed", [1, 2]⟩]⟩
  , ⟨3, [⟨"seed", [1, 2]⟩, ⟨"observe", [1]⟩]⟩
  , ⟨3, [⟨"observe", [2]⟩, ⟨"seed", [1, 2, 2]⟩, ⟨"observe", [3]⟩]⟩
  , ⟨2, [⟨"seed", [1, 1, 2]⟩]⟩
  , ⟨2, [⟨"seed", [1, 2, 3]⟩, ⟨"observe", [3]⟩]⟩
  , ⟨2, [⟨"observe", [3]⟩, ⟨"seed", [1, 2, 3]⟩]⟩ ]

def counterOnce : Model := Model.ofPartial "counter_once" .fixture counterAnswer counterInputs

/-- The achievements models, in fixture order. -/
def models : List Model := [unlockOnce, counterOnce]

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
