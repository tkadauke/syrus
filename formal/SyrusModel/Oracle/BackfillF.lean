import SyrusModel.IntentWaitExclusive
import SyrusModel.ClosureRename
import SyrusModel.BundleSelection
import SyrusModel.EnablementRead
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

/-! ## `closure_rename`: `Job#normalized_closure_reason` and the landed dependency reader -/

/-- Ruby's closure reason names. -/
def closureReasonTable : List (ClosureRename.R × String) :=
  [(.noChanges, "no_changes"), (.notNeeded, "not_needed"), (.promotionLanded, "promotion_landed"),
   (.prMerged, "pr_merged"), (.replaced, "replaced"), (.superseded, "superseded"),
   (.operatorCancelled, "operator_cancelled"), (.cancelled, "cancelled"), (.preempted, "preempted"),
   (.externalPrClosed, "external_pr_closed"), (.externalPrMerged, "external_pr_merged")]
instance : ToJson ClosureRename.R := ⟨enumToJson closureReasonTable⟩
instance : FromJson ClosureRename.R := ⟨enumFromJson "closure reason" closureReasonTable⟩

structure ClosureRenameInput where
  /-- The reason as stored, possibly a name from before the rename. -/
  reason : ClosureRename.R
  deriving ToJson, FromJson

structure ClosureRenameOutput where
  /-- `ClosureRename.normalize`. -/
  normalized : ClosureRename.R
  /-- The fixed reader's success verdict for a stored close with this reason. -/
  succeeded : Bool
  deriving ToJson, FromJson

def closureRenameAnswer (i : ClosureRenameInput) : ClosureRenameOutput :=
  { normalized := ClosureRename.normalize i.reason, succeeded := ClosureRename.fixedReader i.reason }

def closureRename : Model :=
  Model.ofFn "closure_rename" .fixture closureRenameAnswer (closureReasonTable.map fun (r, _) => ⟨r⟩)

-- A stored no_changes close is the not_needed success it now means.
#guard (closureRenameAnswer ⟨.noChanges⟩).succeeded
-- Every stored name reads as the name the backfill rewrites it to.
#guard closureReasonTable.all fun (r, _) =>
  (closureRenameAnswer ⟨r⟩).succeeded == (closureRenameAnswer ⟨ClosureRename.normalize r⟩).succeeded

/-! ## `bundle_selection`: `LandingBundleAssembler::Scopes::PriorityTier#capped_members` -/

structure BundleSelectionInput where
  /-- Candidates `0 … n-1` in the order the scope is handed them. -/
  n : Nat
  /-- `AppSetting.merge_train_max_size`. -/
  cap : Nat
  /-- `(a, b)`: candidate `a` depends on candidate `b`. -/
  edges : List (Nat × Nat)
  deriving ToJson, FromJson

structure BundleSelectionOutput where
  /-- The positions of the bundle's members, in order. -/
  members : List Nat
  deriving ToJson, FromJson

def bundleSelectionAnswer (i : BundleSelectionInput) : Except String BundleSelectionOutput := do
  unless i.edges.all fun (a, b) => a < i.n && b < i.n && a != b do
    throw "an edge names a candidate out of range, or itself"
  pure { members := BundleSelection.capped i.n i.cap i.edges }

/-- Every graph on `n` candidates, links in either direction. The dependency
order puts a prerequisite first, except in its cycle fallback. -/
def bundleAnyGraphs (n : Nat) : List (List (Nat × Nat)) :=
  BundleSelection.subsets ((List.range n).flatMap fun a => ((List.range n).filter (· != a)).map fun b => (a, b))

/-- Every backward-linked graph on up to five candidates (the model's
theorems' domain), every graph on up to three, and every cap from 1, the
setting's minimum, to 5. -/
def bundleSelectionInputs : List BundleSelectionInput :=
  let graphs := (List.range 4).flatMap (fun n => (bundleAnyGraphs n).map (n, ·)) ++
    [4, 5].flatMap fun n => (BundleSelection.graphs n).map (n, ·)
  graphs.flatMap fun (n, edges) => [1, 2, 3, 4, 5].map fun cap => ⟨n, cap, edges⟩

def bundleSelection : Model :=
  Model.ofPartial "bundle_selection" .fixture bundleSelectionAnswer bundleSelectionInputs

-- The model's witness: the cap keeps a linked pair together.
#guard (bundleSelectionAnswer ⟨3, 2, [(2, 1)]⟩).toOption.map (·.members) == some [1, 2]
#guard bundleSelectionInputs.length == 1158 * 5

/-! ## `enablement_read`: `PluginRegistry#enablement_records`, through `providers_for` -/

/-- One read attempt's outcome. -/
def enablementReadTable : List (EnablementRead.Read × String) :=
  [(.ok, "ok"), (.noDatabase, "no_database"), (.noTable, "no_table"), (.transient, "transient")]
instance : ToJson EnablementRead.Read := ⟨enumToJson enablementReadTable⟩
instance : FromJson EnablementRead.Read := ⟨enumFromJson "read outcome" enablementReadTable⟩

structure EnablementReadInput where
  /-- An asset build (`SECRET_KEY_BASE_DUMMY`). -/
  build_time : Bool
  /-- Each of two plugins' declared `default_enabled`. -/
  defaults : List Bool
  /-- Each plugin's `PluginRecord#effective_enabled?`. -/
  records : List Bool
  /-- The outcome of each read attempt in turn; every attempt past the list
  fails transiently. -/
  reads : List EnablementRead.Read
  deriving ToJson, FromJson

structure EnablementReadOutput where
  /-- Which plugins are enabled, or none when enablement is unavailable. -/
  enabled : Option (List Bool)
  deriving ToJson, FromJson

def enablementReadAnswer (i : EnablementReadInput) : Except String EnablementReadOutput := do
  unless i.defaults.length == 2 && i.records.length == 2 do throw "defaults and records name two plugins"
  unless i.reads.length ≤ EnablementRead.attempts do throw "more reads than the attempt budget"
  pure { enabled := match EnablementRead.readAfter i.build_time i.defaults i.records i.reads EnablementRead.attempts with
    | .enabled set => some set
    | .unavailable => none }

def enablementReadInputs : List EnablementReadInput :=
  [false, true].flatMap fun build => EnablementRead.bools2.flatMap fun dflt =>
    EnablementRead.bools2.flatMap fun rec => (EnablementRead.seqs EnablementRead.attempts).map fun rs =>
      ⟨build, dflt, rec, rs⟩

def enablementRead : Model :=
  Model.ofPartial "enablement_read" .fixture enablementReadAnswer enablementReadInputs

-- Regression: an asset build answers every plugin even when no read
-- succeeds; the model once answered unavailable here.
#guard (enablementReadAnswer ⟨true, [true, false], [false, false], []⟩).toOption.map (·.enabled) ==
  some (some [true, true])
-- Three transient failures outside a build: no answer.
#guard (enablementReadAnswer ⟨false, [true, true], [true, false], [.transient, .transient, .transient]⟩).toOption.map (·.enabled) ==
  some none
#guard enablementReadInputs.length == 2720

/-- The backfill's models, in fixture order. -/
def backfillFModels : List Model := [intentWaitExclusive, closureRename, bundleSelection, enablementRead]

#guard backfillFModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard backfillFModels.map (·.fixtureInputs.length) == [16, 11, 5790, 2720]

end Oracle
end SyrusModel
