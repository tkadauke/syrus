import SyrusModel.RepairLadder
import SyrusModel.Oracle.Protocol

/-!
# Conformance: the repair ladder's rung cursor

One `fixture` model (formal/ORACLE.md). The answer is `RepairLadder.run` on
decoded input; the fixture is every small input; the field names are the ones
`spec/formal/repair_ladder_conformance_spec.rb` reads.

* `repair_ladder`: a ladder with `n` automatic rungs and a wait bound of `w`,
  and up to five attempt outcomes (`fail`, `wait`, `success`) offered in order.
  The answer is how many attempts the ladder admitted, the cursor's rung index
  and waits used after them, and whether the reconciler has no rung left
  (`exhausted`).
-/

namespace SyrusModel
namespace Oracle

open Lean

structure RepairLadderInput where
  /-- Automatic rungs before the first operator rung (`RepairLadder#automatic_limit`). -/
  rungs : Nat
  /-- Waits one cursor admits (`RepairLadder::MAX_WAITS`). -/
  max_waits : Nat
  /-- Attempt outcomes in order: `"fail"`, `"wait"` or `"success"`. -/
  outcomes : List String
  deriving ToJson, FromJson

structure RepairLadderOutput where
  admitted : Nat
  rung_index : Nat
  waits_used : Nat
  exhausted : Bool
  deriving ToJson, FromJson

def repairLadderOutcomeOf (name : String) : Except String RepairLadder.Outcome :=
  match name with
  | "fail" => pure .fail
  | "wait" => pure .wait
  | "success" => pure .success
  | _ => throw s!"unknown repair ladder outcome {name.quote}"

def repairLadderAnswer (i : RepairLadderInput) : Except String RepairLadderOutput := do
  let os ← i.outcomes.mapM repairLadderOutcomeOf
  let (admitted, c) := RepairLadder.run i.max_waits i.rungs { idx := 0, waits := 0 } os
  pure { admitted := admitted, rung_index := c.idx, waits_used := c.waits, exhausted := decide (i.rungs ≤ c.idx) }

/-- Every outcome sequence of exactly `n` outcomes. -/
def repairLadderSeqs : Nat → List (List String)
  | 0 => [[]]
  | n + 1 => (repairLadderSeqs n).flatMap fun rest => ["fail", "wait", "success"].map fun name => name :: rest

/-- Two to three rungs, one or two waits, up to five outcomes. -/
def repairLadderInputs : List RepairLadderInput :=
  [(2, 1), (3, 2)].flatMap fun (n, w) =>
    (List.range 6).flatMap fun len => (repairLadderSeqs len).map fun os => ⟨n, w, os⟩

def repairLadder : Model :=
  Model.ofPartial "repair_ladder" .fixture repairLadderAnswer repairLadderInputs

#guard repairLadderInputs.length == 728
-- `ladder_terminates`: never more than rungs + waits attempts.
#guard repairLadderInputs.all fun i =>
  ((repairLadderAnswer i).toOption.map fun o => decide (o.admitted ≤ i.rungs + i.max_waits)) == some true
-- A permanent wait is charged after the bound: two waits are free, the third spends a rung.
#guard ((repairLadderAnswer ⟨3, 2, ["wait", "wait", "wait"]⟩).toOption.map
  fun o => (o.admitted, o.rung_index, o.waits_used)) == some (3, 1, 2)

/-- This module's models, in fixture order. -/
def repairLadderModels : List Model := [repairLadder]

#guard repairLadderModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome

end Oracle
end SyrusModel
