import AgentInsightsModel.AcceptOnce
import SyrusModel.Oracle.Protocol

/-!
# The agent_insights decisions as oracle models (formal/ORACLE.md)

Served by `agent_insights_oracle` (`AgentInsightsModel.Oracle`). Each model's
answer is the model's own definition; `formal/regenerate-fixtures` writes
`plugins/agent_insights/formal/fixtures/<name>.json`, which the specs under
`plugins/agent_insights/spec/formal/` compare with the Ruby.
-/

namespace AgentInsightsModel
namespace Conformance

open Lean SyrusModel.Oracle
open AcceptOnce

/-! ## `agent_insights_accept_once`: `Proposals::SaveMemory#accept!` and `Suggestion#dismiss!` -/

def opTable : List (Op × String) := [(.accept, "accept"), (.dismiss, "dismiss")]

def stTable : List (St × String) :=
  [(.pending, "pending"), (.accepted, "accepted"), (.dismissed, "dismissed")]

structure AcceptOnceInput where
  /-- The suggestion's state before any caller reads it: `pending` or
  `dismissed` (`AcceptOnce.starts`). -/
  start : String
  /-- One caller per entry, in the order their requests take the lock. -/
  ops : List String
  deriving ToJson, FromJson

structure AcceptOnceOutput where
  state : String
  /-- Memories (or Jobs) created. -/
  effects : Nat
  /-- Per caller: whether its request changed the suggestion (an accept or
  dismiss that succeeded rather than being refused). -/
  changed : List Bool
  deriving ToJson, FromJson

/-- The state after each caller under the locked code. -/
def trace (s : S) : List Op → List S
  | [] => []
  | o :: os => let s' := act true s o; s' :: trace s' os

def stName (s : S) : String := (enumToJson stTable s.st).getStr?.toOption.getD ""
def opName (o : Op) : String := (enumToJson opTable o).getStr?.toOption.getD ""

def acceptOnceAnswer (i : AcceptOnceInput) : Except String AcceptOnceOutput := do
  let st ← enumFromJson "start state" stTable (toJson i.start)
  let s ← match starts.find? (·.st == st) with
    | some s => pure s
    | none => throw s!"start {i.start} is not one of the model's starts"
  let ops ← i.ops.mapM fun o => enumFromJson "op" opTable (toJson o)
  let r := run true s ops
  let after := trace s ops
  pure {
    state := stName r, effects := r.effects,
    changed := ((s :: after).zip after).map fun (a, b) => a != b }

/-- The locked code (`run true`) from each of `AcceptOnce.starts` over
`AcceptOnce.seqs`, every sequence of up to three accepts and dismisses: the
inputs the three theorems quantify over, 30 cases. -/
def acceptOnce : Model :=
  Model.ofPartial "agent_insights_accept_once" .fixture acceptOnceAnswer
    (starts.flatMap fun s => seqs.map fun os => ⟨stName s, os.map opName⟩)

/-- The agent_insights models, in fixture order. -/
def models : List Model := [acceptOnce]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard acceptOnce.fixtureInputs.length == starts.length * seqs.length
-- The answers are `run true`, whose final states the theorems are about.
#guard (starts.flatMap fun s => seqs.map fun os => (s, os)).all fun (s, os) =>
  let r := run true s os
  (acceptOnceAnswer { start := stName s, ops := os.map opName }).toOption.map
      (fun o => o.state == stName r && o.effects == r.effects) == some true
-- Two accepts of a pending suggestion: the first saves, the second is refused.
#guard (acceptOnce.answer (toJson ({ start := "pending", ops := ["accept", "accept"] } : AcceptOnceInput))).toOption ==
  some (toJson ({ state := "accepted", effects := 1, changed := [true, false] } : AcceptOnceOutput))
#guard (acceptOnce.answer (toJson ({ start := "accepted", ops := [] } : AcceptOnceInput))).toOption.isNone
#guard (acceptOnce.answer (toJson ({ start := "pending", ops := ["retry"] } : AcceptOnceInput))).toOption.isNone

end Conformance
end AgentInsightsModel
