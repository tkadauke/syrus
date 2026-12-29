/-!
# An iOS runtime session is routed only to a fully equipped worker

The provider starts both `idb` and `idb_companion`. Its placement requirement
therefore contains both tokens advertised by the plugin's two capability
probes. Core's worker selector requires every token in a dimension and keeps a
preferred worker only when it still satisfies the complete requirement.
Both chat startup and visual review use this selection. A new review
session has no preference and must fail before source delivery if neither
worker qualifies.

`old_idb_only_routes_to_incomplete_worker` preserves the pre-fix behaviour: a
connected macOS simulator worker advertising `idb` but not `idb_companion`
passed placement even though provider startup needed the missing companion.
-/

namespace IosModel
namespace RuntimeWorkerRouting

structure Worker where
  idb : Bool
  idbCompanion : Bool
  deriving DecidableEq, Repr

inductive Preferred where
  | none
  | first
  | second
  deriving DecidableEq, Repr

/-- The tokens returned by the plugin's two capability probes. -/
def advertisedTools (worker : Worker) : List String :=
  (if worker.idb then ["idb"] else []) ++
    (if worker.idbCompanion then ["idb_companion"] else [])

/-- `RuntimeSessionProvider.worker_requirements` after the fix. -/
def requiredTools : List String := ["idb", "idb_companion"]

/-- `WorkerSelector.satisfies?` for the iOS provider's toolchain dimension. -/
def qualifies (worker : Worker) : Bool :=
  requiredTools.all fun tool => tool ∈ advertisedTools worker

/-- Selection for the fixture's two connected, otherwise matching workers. -/
def select (first second : Worker) : Preferred → Option Nat
  | .first => if qualifies first then some 0 else if qualifies second then some 1 else none
  | .second => if qualifies second then some 1 else if qualifies first then some 0 else none
  | .none => if qualifies first then some 0 else if qualifies second then some 1 else none

def selectedQualifies (first second : Worker) : Option Nat → Bool
  | some 0 => qualifies first
  | some 1 => qualifies second
  | _ => true

/-- Every selected worker advertises both tools needed by provider startup. -/
theorem selected_worker_has_every_required_tool
    (first second : Worker) (preferred : Preferred) :
    selectedQualifies first second (select first second preferred) = true := by
  rcases first with ⟨idb₁, companion₁⟩
  rcases second with ⟨idb₂, companion₂⟩
  cases idb₁ <;> cases companion₁ <;> cases idb₂ <;> cases companion₂ <;>
    cases preferred <;> decide

/-- A preferred worker is retained exactly while it still fully qualifies. -/
theorem preferred_worker_is_kept_only_while_qualified
    (first second : Worker) :
    (select first second .first = some 0 ↔ qualifies first = true) ∧
      (select first second .second = some 1 ↔ qualifies second = true) := by
  rcases first with ⟨idb₁, companion₁⟩
  rcases second with ⟨idb₂, companion₂⟩
  cases idb₁ <;> cases companion₁ <;> cases idb₂ <;> cases companion₂ <;> decide

/-- A fresh visual review can start exactly when a complete worker exists. -/
theorem visual_review_placement (first second : Worker) :
    (select first second .none).isSome = (qualifies first || qualifies second) := by
  unfold select
  cases qualifies first <;> cases qualifies second <;> decide

def oldQualifies (worker : Worker) : Bool := worker.idb

theorem old_idb_only_routes_to_incomplete_worker :
    let worker : Worker := ⟨true, false⟩
    oldQualifies worker = true ∧ qualifies worker = false := by
  decide

end RuntimeWorkerRouting
end IosModel
