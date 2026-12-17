/-!
# Plugin host: a contribution is callable only with a healthy dependency closure

Requirement: "A contribution is callable only when its owner and complete
required dependency closure are installed, compatible, enabled, and healthy."

`Syrus::PluginRegistry.providers_for` returns the providers of plugins that are
enabled and `PluginHealth#registrations_healthy?`: healthy, or left
`:non_conforming` (a family declaration fails capability conformance; the
state only replaces `:ok`, and the conformance filters withhold only the
offending family). `PluginHealth#propagate_unhealthy_dependencies` re-marks an
enabled plugin as degraded when it is healthy *or* `:non_conforming` and one of
its enabled hard dependencies is unhealthy (`:non_conforming` counts as
unhealthy there), to a fixed point.

Proved over every acyclic dependency graph on up to four plugins, with every
choice of locally broken plugins (`native_decide`): a plugin is healthy
exactly when it is locally sound and so is its whole required closure
(`healthy_iff_closure_sound`). Modelled with a three-way local state
(`Local`), propagation over states (`propagateStates`) agrees with the healthy
view, and a plugin provides exactly when its own state is not broken and every
dependency's required closure is sound (`registrations_iff`): the closure
guarantee holds for providers too, except for the plugin's own conformance.
A dependent of a non-conforming plugin is degraded and withheld while the
plugin itself provides (`dependent_of_nonconforming_degraded`).

Bug history: health first marked a plugin degraded only for a *direct* hard
dependency that was missing or disabled, so a plugin stayed healthy on top of
a broken one (`before`, `healthy_over_broken`); and propagation then
re-marked only *healthy* plugins, so a non-conforming plugin over a broken
dependency kept handing out providers (`registrationsBefore`,
`nonconforming_over_broken`).

Separately, on a database error `providers_for` returns *every* registered
plugin's providers, disabled and unhealthy ones included. That is deliberate
for asset precompile and boot (pinned by "returns all plugins when the database
is unavailable") and is queued as NY13 for runtime database errors.
-/

namespace SyrusModel
namespace PluginClosure

/-- `deps p` are `p`'s hard dependencies (indices below `n`). -/
abbrev Graph := Nat → List Nat

/-- One propagation pass: a healthy plugin with an unhealthy dependency
    becomes unhealthy. -/
def step (n : Nat) (deps : Graph) (healthy : List Bool) : List Bool :=
  (List.range n).map (fun p => healthy.getD p false && (deps p).all (fun d => healthy.getD d false))

def iterate (n : Nat) (deps : Graph) : Nat → List Bool → List Bool
  | 0, h => h
  | k + 1, h => iterate n deps k (step n deps h)

/-- The fixed point (n passes suffice on an acyclic graph of n plugins). -/
def propagate (n : Nat) (deps : Graph) (sound : List Bool) : List Bool := iterate n deps n sound

/-- Locally sound and every dependency, transitively, locally sound. -/
def closureSound (deps : Graph) (sound : List Bool) : Nat → Nat → Bool
  | 0, p => sound.getD p false
  | fuel + 1, p => sound.getD p false && (deps p).all (closureSound deps sound fuel)

/-- Before: only direct dependencies' enablement mattered, so sound soundness
    alone decided (enabled dependencies assumed). -/
def before (sound : List Bool) (p : Nat) : Bool := sound.getD p false

/-- Dependencies only point to lower indices: every such graph is acyclic. -/
def graphOf (n : Nat) (masks : List Nat) : Graph := fun p =>
  (List.range n).filter (fun d => d < p && (masks.getD p 0) / (2 ^ d) % 2 == 1)

def allMasks : Nat → Nat → List (List Nat)
  | 0, _ => [[]]
  | k + 1, n => (allMasks k n).flatMap (fun ms => (List.range (2 ^ n)).map (fun m => ms ++ [m]))

def allBools : Nat → List (List Bool)
  | 0 => [[]]
  | k + 1 => (allBools k).flatMap (fun bs => [bs ++ [true], bs ++ [false]])

def check (n : Nat) : Bool :=
  (allMasks n n).all (fun ms => (allBools n).all (fun sound =>
    let g := graphOf n ms
    (List.range n).all (fun p => (propagate n g sound).getD p false == closureSound g sound n p)))

theorem healthy_iff_closure_sound : (List.range 5).all check = true := by native_decide

/-- A plugin's own `status_for` result: `ok`, `non_conforming` (replaces
    only `ok`), or any other unhealthy state. -/
inductive Local where | ok | nonConf | broken deriving DecidableEq, Repr

def soundOf (ls : List Local) : List Bool := ls.map (· == .ok)

/-- One propagation pass over local states: a healthy or non-conforming
    plugin with a dependency that is not `ok` becomes broken (degraded). -/
def stepStates (n : Nat) (deps : Graph) (ls : List Local) : List Local :=
  (List.range n).map (fun p =>
    let s := ls.getD p .broken
    if s != .broken && !(deps p).all (fun d => ls.getD d .broken == .ok) then .broken else s)

def iterateStates (n : Nat) (deps : Graph) : Nat → List Local → List Local
  | 0, ls => ls
  | k + 1, ls => iterateStates n deps k (stepStates n deps ls)

/-- `propagate_unhealthy_dependencies` over local states. -/
def propagateStates (n : Nat) (deps : Graph) (ls : List Local) : List Local :=
  iterateStates n deps n ls

/-- `registrations_healthy?` after propagation: the final state is not
    broken (healthy, or still `non_conforming`). -/
def registrations (n : Nat) (deps : Graph) (ls : List Local) (p : Nat) : Bool :=
  (propagateStates n deps ls).getD p .broken != .broken

/-- Before: propagation re-marked only healthy plugins, so a non-conforming
    plugin kept providing whatever its dependencies were. -/
def registrationsBefore (n : Nat) (deps : Graph) (ls : List Local) (p : Nat) : Bool :=
  (propagate n deps (soundOf ls)).getD p false || ls.getD p .broken == .nonConf

/-- Not broken itself, and every dependency's required closure sound. -/
def closureSoundExceptOwn (n : Nat) (deps : Graph) (ls : List Local) (p : Nat) : Bool :=
  ls.getD p .broken != .broken && (deps p).all (closureSound deps (soundOf ls) n)

def allLocals : Nat → List (List Local)
  | 0 => [[]]
  | k + 1 => (allLocals k).flatMap (fun ls => [ls ++ [.ok], ls ++ [.nonConf], ls ++ [.broken]])

/-- Providers iff closure-sound-except-own-conformance, and the state
    propagation agrees with the healthy (`ok`) view. -/
def checkRegistrations (n : Nat) : Bool :=
  (allMasks n n).all (fun ms => (allLocals n).all (fun ls =>
    let g := graphOf n ms
    (List.range n).all (fun p =>
      registrations n g ls p == closureSoundExceptOwn n g ls p &&
      ((propagateStates n g ls).getD p .broken == .ok) == (propagate n g (soundOf ls)).getD p false)))

/-- `providers_for` hands out a plugin's providers exactly when it is not
    broken itself and every dependency's required closure is sound. Was: when
    its closure is sound or it is itself non-conforming. -/
theorem registrations_iff : (List.range 4).all checkRegistrations = true := by native_decide

/-- Finding (before): plugin 1 is non-conforming and depends on plugin 0,
    which is enabled but broken. Plugin 0's providers were withheld; plugin
    1's were not. -/
theorem nonconforming_over_broken :
    let g : Graph := fun p => if p = 1 then [0] else []
    registrationsBefore 2 g [.broken, .nonConf] 0 = false ∧
      registrationsBefore 2 g [.broken, .nonConf] 1 = true ∧
      closureSound g (soundOf [.broken, .nonConf]) 2 1 = false := by decide

/-- After: the same non-conforming plugin is degraded and withheld. -/
theorem nonconforming_over_broken_withheld :
    let g : Graph := fun p => if p = 1 then [0] else []
    registrations 2 g [.broken, .nonConf] 1 = false := by decide

/-- Plugin 1 depends on the non-conforming plugin 0: plugin 0 provides, its
    dependent is degraded and withheld. -/
theorem dependent_of_nonconforming_degraded :
    let g : Graph := fun p => if p = 1 then [0] else []
    registrations 2 g [.nonConf, .ok] 0 = true ∧ registrations 2 g [.nonConf, .ok] 1 = false := by
  decide

/-- The gap: `a` (index 1) depends on `b` (index 0), which is broken; `a`
    still read as healthy. -/
theorem healthy_over_broken :
    before [false, true] 1 = true ∧ (propagate 2 (fun p => if p = 1 then [0] else []) [false, true]).getD 1 false = false := by
  decide

end PluginClosure
end SyrusModel
