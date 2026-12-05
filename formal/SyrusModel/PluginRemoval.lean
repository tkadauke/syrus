import SyrusModel.PluginDeletion

/-!
# Deleting a plugin removes exactly it and its transitive hard dependents

`Admin::PluginSourceBoundaryAudit#removed_plugin_names_for` removes the target
and `graph.dependents_for` it (`Admin::PluginDependencyGraph`): every plugin
that transitively hard-depends on it (`depends_on` only; optional
dependencies stay). `PluginDeletion.removedPlugins` iterates that closure.
Here it is checked to be exactly the plugins whose dependencies reach the
target, against an independent forward-reachability definition, for every
dependency relation (chains, forks and cycles) over up to four plugins. The
`plugin_removal` fixture checks the Ruby on every relation over three.
-/

namespace SyrusModel
namespace PluginRemoval

open PluginDeletion


/-- The plugins removed with `target`, in index order. -/
def removedSet (n : Nat) (deps : PluginDeps) (target : Nat) : List Nat :=
  let r := removedPlugins (List.range n) deps target n
  (List.range n).filter r.contains

/-- Forward reachability, defined independently: `q`'s dependencies,
transitively, with `fuel` rounds. -/
def dependsReach (deps : PluginDeps) : Nat → Nat → List Nat
  | 0, q => deps q
  | fuel + 1, q =>
    let prev := dependsReach deps fuel q
    prev ++ (prev.flatMap deps).filter (!prev.contains ·)

def dependsOnTarget (n : Nat) (deps : PluginDeps) (q target : Nat) : Bool :=
  (dependsReach deps n q).contains target

def depsOf (rows : List (List Nat)) : PluginDeps := fun p => rows.getD p []

def subsets : List Nat → List (List Nat)
  | [] => [[]]
  | x :: xs => let r := subsets xs; r ++ r.map (x :: ·)

/-- Every dependency relation over `n` plugins (no self-dependency). -/
def allRows (n : Nat) : List (List (List Nat)) :=
  (List.range n).foldr (fun p acc =>
    acc.flatMap fun rows => (subsets ((List.range n).filter (· != p))).map fun r => r :: rows) [[]]

/-- Removal is exactly the target plus every plugin that transitively depends
on it: closed under dependents, and nothing else. -/
def removalExact (n : Nat) : Bool :=
  (allRows n).all fun rows =>
    let deps := depsOf rows
    (List.range n).all fun target =>
      (List.range n).all fun q =>
        (removedSet n deps target).contains q == (q == target || dependsOnTarget n deps q target)

theorem removal_exact_three : removalExact 3 = true := by native_decide
theorem removal_exact_four : removalExact 4 = true := by native_decide


end PluginRemoval
end SyrusModel
