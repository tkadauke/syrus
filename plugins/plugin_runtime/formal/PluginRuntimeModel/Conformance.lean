import PluginRuntimeModel.OperatorHold
import SyrusModel.Oracle.Protocol

/-!
# The plugin_runtime decisions as oracle models (formal/ORACLE.md)

Served by `plugin_runtime_oracle` (`PluginRuntimeModel.Oracle`). Each model's
answer is the model's own definition; `formal/regenerate-fixtures` writes
`plugins/plugin_runtime/formal/fixtures/<name>.json`, which the specs under
`plugins/plugin_runtime/spec/formal/` compare with the Ruby.
-/

namespace PluginRuntimeModel
namespace Conformance

open Lean SyrusModel.Oracle

/-! ## `operator_hold`: `ManagedDriver#reconcile` against `Controls#stop!` / `#start!` -/

def eventTable : List (OperatorHold.Ev × String) :=
  [(.readHolds, "read_holds"), (.tickEnsure, "tick_ensure"), (.tickCheck, "tick_check"),
   (.tickStop, "tick_stop"), (.hold, "hold"), (.stop, "stop"), (.release, "release"),
   (.startEnsure, "start_ensure")]

def eventName (e : OperatorHold.Ev) : String :=
  ((eventTable.find? (·.1 == e)).map (·.2)).getD "?"

structure OperatorHoldInput where
  start_running : Bool
  start_held : Bool
  /-- One tick interleaved with the operator's Stop and Start calls. -/
  events : List String
  deriving ToJson, FromJson

structure OperatorHoldOutput where
  running : Bool
  held : Bool
  /-- After one more tick on its own (`nextTick`). -/
  next_running : Bool
  next_held : Bool
  deriving ToJson, FromJson

def operatorHoldAnswer (i : OperatorHoldInput) : Except String OperatorHoldOutput := do
  let events ← i.events.mapM fun e => enumFromJson "event" eventTable (toJson e)
  let s := OperatorHold.run true ⟨i.start_running, i.start_held, none, false⟩ events
  let n := OperatorHold.nextTick s
  pure { running := s.running, held := s.held, next_running := n.running, next_held := n.held }

/-- `OperatorHold.outcomes true`'s inputs: every start, operator sequence and
interleaving with one tick. -/
def operatorHoldCases : List OperatorHoldInput :=
  OperatorHold.starts.flatMap fun s0 => OperatorHold.operators.flatMap fun ops =>
    (OperatorHold.merge OperatorHold.tick ops).map fun l => ⟨s0.running, s0.held, l.map eventName⟩

def operatorHold : Model :=
  Model.ofPartial "operator_hold" .fixture operatorHoldAnswer operatorHoldCases

/-- The plugin_runtime models, in fixture order. -/
def models : List Model := [operatorHold]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard operatorHoldCases.length == (OperatorHold.outcomes true).length
#guard operatorHoldCases.length == 680
-- The answers are `outcomes true`, the states the theorems are about, in order.
#guard (operatorHoldCases.filterMap fun i => (operatorHoldAnswer i).toOption.map fun o => (o.running, o.held)) ==
  (OperatorHold.outcomes true).map fun s => (s.running, s.held)
#guard (operatorHoldAnswer ⟨true, false, ["nope"]⟩).toOption.isNone

end Conformance
end PluginRuntimeModel
