import BuildCacheModel.ClearConfirm
import SyrusModel.Oracle.Protocol

/-!
# The build_cache decisions as oracle models (formal/ORACLE.md)

Served by `build_cache_oracle` (`BuildCacheModel.Oracle`). Each model's
answer is the model's own definition; `formal/regenerate-fixtures` writes
`plugins/build_cache/formal/fixtures/<name>.json`, which the specs under
`plugins/build_cache/spec/formal/` compare with the Ruby.
-/

namespace BuildCacheModel
namespace Conformance

open Lean SyrusModel.Oracle
open ClearConfirm

/-! ## `build_cache_clear_confirm`: `BuildCache::ClearRequest#confirm!` and `#cancel!` -/

def opTable : List (Op × String) :=
  [(.confirm false, "confirm"), (.confirm true, "confirm_failing"), (.cancel, "cancel")]

def stTable : List (St × String) :=
  [(.pending, "pending"), (.confirmed, "confirmed"), (.cancelled, "cancelled")]

/-- An event as `read_0`, `act_0`, `read_1` or `act_1`. -/
def evName : Ev → String
  | .read c => s!"read_{c.val}"
  | .act c => s!"act_{c.val}"

def evs : List Ev := [.read 0, .act 0, .read 1, .act 1]

structure ClearConfirmInput where
  /-- What caller 0 and caller 1 do: `confirm`, `confirm_failing` (the clear
  raises) or `cancel`. -/
  ops : List String
  /-- The interleaving: each caller loads its copy (`read_<c>`), then acts
  on it (`act_<c>`). -/
  order : List String
  deriving ToJson, FromJson

structure ClearConfirmOutput where
  state : String
  /-- Clears that ran, failed ones included. -/
  clears : Nat
  cleared_after_cancel : Bool
  deriving ToJson, FromJson

def clearConfirmAnswer (i : ClearConfirmInput) : Except String ClearConfirmOutput := do
  let ops ← i.ops.mapM fun o => enumFromJson "op" opTable (toJson o)
  let (a, b) ← match ops with
    | [a, b] => pure (a, b)
    | _ => throw "ops names exactly two callers"
  let order ← i.order.mapM fun e => match evs.find? (evName · == e) with
    | some ev => pure ev
    | none => throw s!"unknown event {e}"
  unless orders.contains order do throw "order is not an interleaving of the two callers"
  let s := run true (fun c => if c = 0 then a else b) init order
  match (enumToJson stTable s.st).getStr? with
  | .ok st => pure { state := st, clears := s.clears, cleared_after_cancel := s.clearedAfterCancel }
  | .error e => throw e

/-- The locked code (`run true`) over every pair of operations and every
interleaving: exactly `ClearConfirm.outcomes true`, 54 cases. -/
def clearConfirm : Model :=
  Model.ofPartial "build_cache_clear_confirm" .fixture clearConfirmAnswer
    (opsList.flatMap fun a => opsList.flatMap fun b => orders.map fun es =>
      ⟨[a, b].map fun o => (enumToJson opTable o).getStr?.toOption.getD "", es.map evName⟩)

/-- The build_cache models, in fixture order. -/
def models : List Model := [clearConfirm]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard clearConfirm.fixtureInputs.length == (outcomes true).length
-- The answers are the proved outcomes, in the same order.
#guard (clearConfirm.fixtureInputs.map clearConfirm.answer).map (·.toOption) ==
  (outcomes true).map fun (_, _, s) => some (toJson ({
    state := (enumToJson stTable s.st).getStr?.toOption.getD "", clears := s.clears,
    cleared_after_cancel := s.clearedAfterCancel } : ClearConfirmOutput))
#guard (clearConfirm.answer (toJson ({ ops := ["confirm", "cancel"], order := ["act_0", "read_0", "read_1", "act_1"] } : ClearConfirmInput))).toOption.isNone

end Conformance
end BuildCacheModel
