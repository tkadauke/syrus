import SyrusModel.LandingUnitCycle
import SyrusModel.LandingOrder
import SyrusModel.SlotCapacity
import SyrusModel.SourceInstallSafety
import SyrusModel.Oracle.Protocol

/-!
# Sampled oracle models (formal/ORACLE.md, the `sampled` backfill)

Three decisions whose input space is too large to enumerate in a fixture:
whether a new Job dependency closes a landing-unit cycle, the landing queue's
order, and the rebase-slot count. Each committed fixture is a list of
boundary cases followed by a SplitMix64 sample from a fixed seed, so it is
the same on every machine; `syrus_oracle sample <name> <seed> <count>` draws
a wider one locally. Each answer is the model's own definition.

Inputs outside a model's hypotheses (an index out of range, an existing
dependency graph that already has a unit cycle) are rejected rather than
answered: the oracle answers only what the model proves something about.
-/

namespace SyrusModel
namespace Oracle

open Lean

/-- `count` values from `seed`, each drawn by `draw`. -/
def sampleFrom {α : Type} (seed count : Nat) (draw : Rng → α × Rng) : List α :=
  (Rng.list (Rng.ofSeed seed) count draw).1

/-- `k` draws below `n`. -/
def drawBelowList (g : Rng) (k n : Nat) : List Nat × Rng := g.list k (·.below n)

/-! ## `landing_unit_cycle`: `JobDependency#no_landing_unit_cycle` -/

structure LandingUnitCycleInput where
  /-- Each of the four Jobs' Epic: 0 for none, else Epic 1 or 2. -/
  epics : List Nat
  /-- Existing dependencies `(i, j)`: Job i lands only after Job j. -/
  dependencies : List (Nat × Nat)
  /-- The dependency being validated. -/
  new_dependency : Nat × Nat
  deriving ToJson, FromJson

structure LandingUnitCycleOutput where
  /-- The validation reports a landing-unit cycle. -/
  rejected : Bool
  deriving ToJson, FromJson

def lucEpicOf (l : List Nat) : LandingUnitCycle.EpicOf := fun i => l.getD i.val 0
def lucDeps (edges : List (Nat × Nat)) : LandingUnitCycle.Deps := fun i j => edges.contains (i.val, j.val)

def lucEdgeOk (e : Nat × Nat) : Bool := e.1 < LandingUnitCycle.n && e.2 < LandingUnitCycle.n && e.1 != e.2

def landingUnitCycleAnswer (i : LandingUnitCycleInput) : Except String LandingUnitCycleOutput := do
  unless i.epics.length == LandingUnitCycle.n && i.epics.all (· ≤ 2) do
    throw "epics must be four Epic numbers, each 0, 1 or 2"
  unless (i.new_dependency :: i.dependencies).all lucEdgeOk do
    throw "a dependency names a Job out of range, or itself"
  let e := lucEpicOf i.epics
  -- The model's hypothesis: every stored dependency passed this validation,
  -- so the existing unit graph is acyclic and a cycle must use the new edge.
  unless LandingUnitCycle.unitAcyclic e (lucDeps i.dependencies) do
    throw "the existing dependencies already form a landing-unit cycle"
  pure { rejected := !LandingUnitCycle.unitAcyclic e (lucDeps (i.new_dependency :: i.dependencies)) }

def lucPairs : List (Nat × Nat) := LandingUnitCycle.pairs.map fun (i, j) => (i.val, j.val)

/-- Four Epic numbers; then each ordered pair is offered with chance one in
three and kept when the unit graph stays acyclic; then one new pair. -/
def drawLandingUnitCycle (g : Rng) : LandingUnitCycleInput × Rng :=
  let (epics, g) := drawBelowList g LandingUnitCycle.n 3
  let e := lucEpicOf epics
  let (deps, g) := lucPairs.foldl (fun (acc : List (Nat × Nat) × Rng) p =>
    let (x, g) := acc.2.below 3
    let keep := x == 0 && LandingUnitCycle.unitAcyclic e (lucDeps (p :: acc.1))
    (if keep then acc.1 ++ [p] else acc.1, g)) ([], g)
  let (k, g) := g.below lucPairs.length
  (⟨epics, deps, lucPairs.getD k (0, 1)⟩, g)

/-- The deadlock of the model's header, its mirror image, an edge inside one
Epic, and a cycle between two Epics. -/
def landingUnitCycleBoundary : List LandingUnitCycleInput :=
  [⟨[1, 0, 1, 0], [(1, 0)], (2, 1)⟩, ⟨[1, 0, 1, 0], [(2, 0)], (1, 0)⟩, ⟨[1, 1, 0, 0], [], (0, 1)⟩,
   ⟨[1, 2, 1, 2], [(0, 1)], (3, 2)⟩, ⟨[0, 0, 0, 0], [(0, 1), (1, 2)], (2, 0)⟩]

def landingUnitCycle : Model :=
  { Model.ofPartial "landing_unit_cycle" .sampled landingUnitCycleAnswer landingUnitCycleBoundary with
    sample := fun seed count => (sampleFrom seed count drawLandingUnitCycle).map toJson
    committed := (1, 200) }

/-! ## `landing_order`: `LandingQueueProcessor#dependency_order` and `#ordered_landing_units` -/

structure LandingOrderInput where
  /-- Units (or Jobs) in queue order, as positions `0 … n-1`. -/
  n : Nat
  /-- `(a, b)`: `a` is a landing prerequisite of `b`. Self-loops allowed. -/
  edges : List (Nat × Nat)
  deriving ToJson, FromJson

structure LandingOrderOutput where
  order : List Nat
  deriving ToJson, FromJson

def landingOrderAnswer (i : LandingOrderInput) : Except String LandingOrderOutput := do
  unless i.edges.all fun (a, b) => a < i.n && b < i.n do throw "an edge names a position out of range"
  pure { order := LandingOrder.order i.n i.edges }

/-- One to eight units; each ordered pair, self-loops included, is an edge
with chance one in `2n`. -/
def drawLandingOrder (g : Rng) : LandingOrderInput × Rng :=
  let (k, g) := g.below 8
  let n := k + 1
  let (edges, g) := (LandingOrder.allEdges n).foldl (fun (acc : List (Nat × Nat) × Rng) p =>
    let (x, g) := acc.2.below (2 * n)
    (if x == 0 then acc.1 ++ [p] else acc.1, g)) ([], g)
  (⟨n, edges⟩, g)

/-- The model's witnesses, an empty queue, and a queue without edges. -/
def landingOrderBoundary : List LandingOrderInput :=
  [⟨0, []⟩, ⟨4, []⟩, ⟨3, [(2, 0)]⟩, ⟨3, [(0, 1), (1, 0)]⟩, ⟨2, [(1, 1)]⟩]

def landingOrder : Model :=
  { Model.ofPartial "landing_order" .sampled landingOrderAnswer landingOrderBoundary with
    sample := fun seed count => (sampleFrom seed count drawLandingOrder).map toJson
    committed := (2, 200) }

/-! ## `rebase_slots`: `RebaseWorkflowSelector.active_in_repository` and `repo_rebase_concurrency_reached?` -/

def unitStateTable : List (SlotCapacity.UState × String) :=
  [(.queued, "queued"), (.running, "running"), (.blocked, "blocked"), (.succeeded, "succeeded"),
   (.failed, "failed"), (.cancelled, "cancelled")]
instance : ToJson SlotCapacity.UState := ⟨enumToJson unitStateTable⟩
instance : FromJson SlotCapacity.UState := ⟨enumFromJson "unit state" unitStateTable⟩

structure RebaseUnitJson where
  /-- Repository 0 is the one asked about; 1 is another. -/
  repo : Nat
  /-- The kind is `rebase` or `stack_rebase`. -/
  rebase_kind : Bool
  has_workflow : Bool
  state : SlotCapacity.UState
  deriving ToJson, FromJson

structure RebaseSlotsInput where
  units : List RebaseUnitJson
  deriving ToJson, FromJson

structure RebaseSlotsOutput where
  /-- Slots repository 0's rebases hold. -/
  count : Nat
  /-- No further rebase may start there (`CONCURRENT_REBASES_PER_REPO`). -/
  reached : Bool
  deriving ToJson, FromJson

def rebaseSlotsAnswer (i : RebaseSlotsInput) : Except String RebaseSlotsOutput := do
  unless i.units.all (·.repo ≤ 1) do throw "units belong to repository 0 or 1"
  let us : List SlotCapacity.RUnit := i.units.map fun u => ⟨u.repo, u.rebase_kind, u.has_workflow, u.state⟩
  pure { count := SlotCapacity.count us 0, reached := SlotCapacity.concurrencyReached SlotCapacity.cap us 0 }

/-- Half the units are runnable rebases with a Workflow in repository 0, so
the count lands around the cap; the other half vary every field. -/
def drawRebaseUnit (g : Rng) : RebaseUnitJson × Rng :=
  let (holder, g) := g.bool
  let (runningState, g) := g.bool
  let (repo, g) := g.below 2
  let (kind, g) := g.bool
  let (wf, g) := g.bool
  let (s, g) := g.below unitStateTable.length
  if holder then (⟨0, true, true, if runningState then .running else .queued⟩, g)
  else (⟨repo, kind, wf, (unitStateTable.getD s (.queued, "")).1⟩, g)

/-- Zero to eight units. -/
def drawRebaseSlots (g : Rng) : RebaseSlotsInput × Rng :=
  let (k, g) := g.below 9
  let (units, g) := g.list k drawRebaseUnit
  (⟨units⟩, g)

/-- The production incident (three paused rebases), three runnable ones, and
each way a fourth unit fails to count. -/
def rebaseSlotsBoundary : List RebaseSlotsInput :=
  let unit (repo : Nat) (kind wf : Bool) (s : SlotCapacity.UState) : RebaseUnitJson := ⟨repo, kind, wf, s⟩
  [⟨[]⟩, ⟨List.replicate 3 (unit 0 true true .blocked)⟩, ⟨[unit 0 true true .queued, unit 0 true true .running, unit 0 true true .running]⟩,
   ⟨[unit 0 true true .running, unit 0 true true .running, unit 1 true true .running]⟩,
   ⟨[unit 0 true true .running, unit 0 true true .running, unit 0 false true .running]⟩,
   ⟨[unit 0 true true .running, unit 0 true true .running, unit 0 true false .running]⟩,
   ⟨[unit 0 true true .running, unit 0 true true .running, unit 0 true true .succeeded]⟩]

def rebaseSlots : Model :=
  { Model.ofPartial "rebase_slots" .sampled rebaseSlotsAnswer rebaseSlotsBoundary with
    sample := fun seed count => (sampleFrom seed count drawRebaseSlots).map toJson
    committed := (3, 150) }

/-! ## `source_install_safety`: source manifest path and placement guards -/

inductive SourcePathKind
  | ordinary | traversal | absolute | excluded | credential | unicode | symlinkParent | wrongDigest
  deriving DecidableEq, Repr

def sourcePathKindTable : List (SourcePathKind × String) :=
  [(.ordinary, "ordinary"), (.traversal, "traversal"), (.absolute, "absolute"),
   (.excluded, "excluded"), (.credential, "credential"), (.unicode, "unicode"),
   (.symlinkParent, "symlink_parent"), (.wrongDigest, "wrong_digest")]

instance : ToJson SourcePathKind := ⟨enumToJson sourcePathKindTable⟩
instance : FromJson SourcePathKind := ⟨enumFromJson "source path kind" sourcePathKindTable⟩

structure SourceInstallInput where
  kind : SourcePathKind
  variant : Nat
  deriving ToJson, FromJson

structure SourceInstallOutput where
  installed : Bool
  deriving ToJson, FromJson

def sourceInstallAnswer (i : SourceInstallInput) : SourceInstallOutput :=
  let candidate : SourceInstallSafety.Candidate :=
    { validPath := i.kind != .traversal && i.kind != .absolute
      excluded := i.kind == .excluded || i.kind == .credential
      parentUnderStaging := i.kind != .symlinkParent
      digestMatches := i.kind != .wrongDigest }
  { installed := (SourceInstallSafety.place candidate).installed }

def drawSourceInstall (g : Rng) : SourceInstallInput × Rng :=
  let (kind, g) := g.below sourcePathKindTable.length
  let (variant, g) := g.below 16
  (⟨(sourcePathKindTable.getD kind (.ordinary, "")).1, variant⟩, g)

def sourceInstallBoundary : List SourceInstallInput :=
  sourcePathKindTable.map fun (kind, _) => ⟨kind, 0⟩

def sourceInstall : Model :=
  { Model.ofFn "source_install_safety" .sampled sourceInstallAnswer sourceInstallBoundary with
    sample := fun seed count => (sampleFrom seed count drawSourceInstall).map toJson
    committed := (7985, 128) }

/-- The sampled models, in fixture order. -/
def sampledModels : List Model := [landingUnitCycle, landingOrder, rebaseSlots, sourceInstall]

-- Every committed input has an answer: a sampled draw never leaves a model's
-- hypotheses.
#guard sampledModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard sampledModels.map (·.fixtureInputs.length) == [205, 205, 157, 136]
-- The header's deadlock is rejected; the same edge reversed is not.
#guard (landingUnitCycleAnswer ⟨[1, 0, 1, 0], [(1, 0)], (2, 1)⟩).toOption.map (·.rejected) == some true
#guard (landingUnitCycleAnswer ⟨[1, 0, 1, 0], [(2, 0)], (1, 0)⟩).toOption.map (·.rejected) == some false
#guard (landingUnitCycleAnswer ⟨[1, 0, 1, 0], [(1, 0), (2, 1)], (0, 3)⟩).toOption.isNone
#guard (landingOrderAnswer ⟨3, [(2, 0)]⟩).toOption.map (·.order) == some [1, 2, 0]
#guard (rebaseSlotsAnswer ⟨List.replicate 3 ⟨0, true, true, .blocked⟩⟩).toOption.map (·.reached) == some false
-- A sample is the same on every call, and two seeds differ.
#guard (drawLandingOrder (Rng.ofSeed 2)).1.edges == (drawLandingOrder (Rng.ofSeed 2)).1.edges
#guard landingOrder.sample 2 5 != landingOrder.sample 9 5

end Oracle
end SyrusModel
