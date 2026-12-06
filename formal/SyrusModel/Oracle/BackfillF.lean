import SyrusModel.IntentWaitExclusive
import SyrusModel.Oracle.Protocol

/-!
# Conformance backfill: stale waits, bundle caps, closure renames

Oracle models for decisions whose models had no conformance check. Each
answer is the model's own definition, each fixture is every small input, and
field names are the ones the specs under `spec/formal/` read.
-/

namespace SyrusModel
namespace Oracle

open Lean

/-! ## `intent_wait_exclusive`: the reconciler's two stale-wait checks and their repairs -/

structure IntentWaitInput where
  /-- `intent.waiting?`. -/
  waiting : Bool
  /-- `intent_gates_pass?`: every intent gate of the intent's definition passes. -/
  gates_pass : Bool
  /-- The intent has a WorkUnit in an active state. -/
  active_unit : Bool
  /-- The wait reason is one a gate of the definition manages. -/
  managed_reason : Bool
  deriving ToJson, FromJson

structure IntentWaitOutput where
  /-- `classify_waiting_work_intents_ready_for_recheck` reports the intent. -/
  ready_for_recheck : Bool
  /-- `classify_waiting_work_intents_with_active_units` reports the intent. -/
  with_active_unit : Bool
  /-- `RecheckWaitingWorkIntent#perform` moves the intent from waiting to requested. -/
  recheck_clears : Bool
  /-- `ClearWaitingWorkIntentActiveUnit#perform` moves the intent from waiting to requested. -/
  active_unit_repair_clears : Bool
  deriving ToJson, FromJson

def intentWaitAnswer (j : IntentWaitInput) : IntentWaitOutput :=
  let i : IntentWaitExclusive.Intent := ⟨j.waiting, j.gates_pass, j.active_unit, j.managed_reason⟩
  { ready_for_recheck := IntentWaitExclusive.recheckAfter i
    with_active_unit := IntentWaitExclusive.withActiveUnit i
    recheck_clears := IntentWaitExclusive.recheckClears i
    active_unit_repair_clears := IntentWaitExclusive.clearClears i }

def intentWaitExclusive : Model :=
  Model.ofFn "intent_wait_exclusive" .fixture intentWaitAnswer
    (IntentWaitExclusive.all.map fun i => ⟨i.waiting, i.gatesPass, i.activeUnit, i.managed⟩)

-- The production case: a stale wait with an active unit is the active-unit
-- check's alone.
#guard !(intentWaitAnswer ⟨true, true, true, true⟩).ready_for_recheck
#guard (intentWaitAnswer ⟨true, true, true, true⟩).with_active_unit
-- Exclusive and complete over every input, as the model proves.
#guard IntentWaitExclusive.all.all fun i =>
  let o := intentWaitAnswer ⟨i.waiting, i.gatesPass, i.activeUnit, i.managed⟩
  !(o.ready_for_recheck && o.with_active_unit) &&
    (!IntentWaitExclusive.stale i || o.ready_for_recheck || o.with_active_unit)

/-- The backfill's models, in fixture order. -/
def backfillFModels : List Model := [intentWaitExclusive]

#guard backfillFModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard backfillFModels.map (·.fixtureInputs.length) == [16]

end Oracle
end SyrusModel
