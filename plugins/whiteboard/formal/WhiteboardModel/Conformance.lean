import WhiteboardModel.NoLostEdit
import SyrusModel.Oracle.Protocol

/-!
# The whiteboard decisions as oracle models (formal/ORACLE.md)

Served by `whiteboard_oracle` (`WhiteboardModel.Oracle`). Each model's answer
is the model's own definition; `formal/regenerate-fixtures` writes
`plugins/whiteboard/formal/fixtures/<name>.json`, which the specs under
`plugins/whiteboard/spec/formal/` compare with the Ruby.
-/

namespace WhiteboardModel
namespace Conformance

open Lean SyrusModel.Oracle
open NoLostEdit (Ev)

/-! ## `no_lost_edit`: `ChatWhiteboardsController#update` against `Canvas.mutate` -/

def evTable : List (Ev × String) := [(.agent, "agent"), (.uiRead, "ui_read"), (.uiWrite, "ui_write")]

structure NoLostEditInput where
  /-- One interleaving of the agent's edit and the save's read and write. -/
  events : List String
  /-- The version the UI sends as `expected_version`. -/
  expected : Nat
  deriving ToJson, FromJson

structure NoLostEditOutput where
  version : Nat
  /-- The agent's element is in the stored scene. -/
  agent_shape : Bool
  /-- The UI's scene is stored. -/
  ui_scene : Bool
  /-- The save answered 409. -/
  conflict : Bool
  /-- Committed writes. -/
  writes : Nat
  deriving ToJson, FromJson

/-- The model's state after running the fixed code (`locked`) from `init`. -/
def noLostEditAnswer (i : NoLostEditInput) : Except String NoLostEditOutput := do
  let es ← i.events.mapM fun e => enumFromJson "event" evTable (toJson e)
  let r := NoLostEdit.run true i.expected NoLostEdit.init es
  pure ⟨r.version, r.agentShape, r.uiScene, r.conflict, r.writes⟩

/-- Every interleaving in `NoLostEdit.orders`, with the UI sending the
version it started from (0, the proofs' case), the one after the agent's
edit (1), and one no write produces (2). -/
def noLostEdit : Model :=
  Model.ofPartial "no_lost_edit" .fixture noLostEditAnswer
    (NoLostEdit.orders.flatMap fun es => [0, 1, 2].map fun expected =>
      ⟨es.map fun e => (evTable.find? (·.1 == e)).map (·.2) |>.getD "", expected⟩)

/-- The whiteboard models, in fixture order. -/
def models : List Model := [noLostEdit]

#guard models.map (·.fixtureInputs.length) == [9]
#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
-- The proofs' case: the save that started before the agent's edit is refused.
#guard (noLostEdit.answer (toJson ({ events := ["ui_read", "agent", "ui_write"], expected := 0 } : NoLostEditInput))).toOption ==
  some (toJson ({ version := 1, agent_shape := true, ui_scene := false, conflict := true, writes := 1 } : NoLostEditOutput))
#guard (noLostEdit.answer (toJson ({ events := ["ui_save"], expected := 0 } : NoLostEditInput))).toOption.isNone

end Conformance
end WhiteboardModel
