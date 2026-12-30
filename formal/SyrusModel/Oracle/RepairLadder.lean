import SyrusModel.RepairSelection
import SyrusModel.RepairScope
import SyrusModel.Oracle.Protocol

/-!
# Conformance: the repair ladder's rung cursor

Fixture models for spec/formal/repair_ladder_conformance_spec.rb.
The repair_selection fixture compares historyUsed, choose and surface.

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

structure SelectionInput where
  positions : List Nat
  states : List Nat
  deriving ToJson, FromJson

structure SelectionOutput where
  used : Nat
  selected : Nat
  waiting : Bool
  surfaced : Bool
  deriving ToJson, FromJson

/-- Three automatic rungs followed by the first operator decision. Enumerate
all 27 availability vectors and histories of up to two charges, including
unpositioned queue replacements and jumps over unavailable rungs. -/
def selection : Model :=
  Model.ofFn "repair_selection" .fixture (fun (i : SelectionInput) =>
    let states := i.states.map fun n => match n with
      | 0 => RepairLadder.Availability.skip
      | 1 => .wait
      | _ => .run
    let used := RepairLadder.historyUsed i.positions
    let chosen := RepairLadder.choose states used
    let selected := (chosen.map (·.op)).getD (states.length + 1)
    ({ used, selected, waiting := states[selected]? == some .wait,
       surfaced := RepairLadder.surface chosen } : SelectionOutput))
    (let ps := List.range 4
     let histories := [[]] ++ ps.map (fun x => [x]) ++ ps.flatMap fun x => ps.map fun y => [x, y]
     let choices := List.range 3
     histories.flatMap fun history => choices.flatMap fun a => choices.flatMap fun b =>
       choices.map fun c => (⟨history, [a, b, c]⟩ : SelectionInput))

structure ScopeInput where
  events : List Nat
  deriving ToJson, FromJson

structure ScopeOutput where
  exhausted : Bool
  deriving ToJson, FromJson

/-- Three terminal Workflows, each a success or failure in the target or
another definition. Both definitions share the same trigger in Ruby. -/
def repairScope : Model :=
  Model.ofFn "repair_scope" .fixture (fun (i : ScopeInput) =>
    let rows := i.events.map fun e => (⟨e / 2, e % 2 == 1⟩ : RepairScope.Terminal)
    ({ exhausted := RepairScope.exhausted 0 1 rows } : ScopeOutput))
    (let events := List.range 4
     events.flatMap fun a => events.flatMap fun b =>
       events.map fun c => (⟨[a, b, c]⟩ : ScopeInput))

structure DeployInput where
  failed : Option String
  current : Option String
  spent : Bool
  deriving ToJson, FromJson

structure DeployOutput where
  changed : Bool
  eligible : Bool
  after : Nat
  deriving ToJson, FromJson

/-- Cross missing, blank, development and two build identifiers with
    empty history or one previously charged deploy attempt. -/
def deployFix : Model :=
  Model.ofFn "deploy_fix" .fixture (fun (i : DeployInput) =>
    let failed := RepairLadder.deployRevision i.failed
    let current := RepairLadder.deployRevision i.current
    let used := RepairLadder.historyUsed (if i.spent then [1] else [])
    ({ changed := RepairLadder.deployEligible 0 failed current,
       eligible := RepairLadder.deployEligible used failed current,
       after := RepairLadder.deployCharge used failed current } : DeployOutput))
    (let revisions := [none, some " ", some "dev", some "abc1234", some "def5678"]
     revisions.flatMap fun f => revisions.flatMap fun c =>
       [false, true].map fun spent => (⟨f, c, spent⟩ : DeployInput))

/-- This module's models, in fixture order. -/
def repairLadderModels : List Model := [repairLadder, selection, repairScope, deployFix]

#guard repairLadderModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome

end Oracle
end SyrusModel
