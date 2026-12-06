import SyrusModel.CacheLease
import SyrusModel.Oracle.Protocol

/-!
# Conformance backfill: the worker cache lease

One `fixture` model (formal/ORACLE.md). The answer is the model's own
definition on decoded input, the fixture is every small input, and the field
names are the ones `spec/formal/cache_lease_conformance_spec.rb` reads.

* `cache_lease`: `CacheLease.run .epochScoped` from no lease, over every
  sequence of up to five events (acquire, expire, a current-epoch holder
  releases, an older-epoch holder releases). The answer is the lease count,
  the live holders of the current and of older epochs, and whether eviction
  must leave the entry alone (`protected_`).
-/

namespace SyrusModel
namespace Oracle

open Lean

/-! ## `cache_lease`: `WorkerCache#acquire` (`lease`) and `#release` -/

def cacheLeaseOpTable : List (String × CacheLease.Op) :=
  [("acquire", .acquire), ("expire", .expire), ("release_current", .releaseCurrent),
    ("release_stale", .releaseStale)]

structure CacheLeaseInput where
  /-- Events in order, each `"acquire"`, `"expire"`, `"release_current"` or `"release_stale"`. -/
  ops : List String
  deriving ToJson, FromJson

structure CacheLeaseOutput where
  /-- The entry's lease count. -/
  count : Nat
  /-- Holders still running that joined the current lease epoch. -/
  current : Nat
  /-- Holders still running that joined an older, expired epoch. -/
  stale : Nat
  /-- Eviction cannot claim the entry. -/
  «protected» : Bool
  deriving ToJson, FromJson

def cacheLeaseOpOf (name : String) : Except String CacheLease.Op :=
  match cacheLeaseOpTable.find? (·.1 == name) with
  | some (_, op) => pure op
  | none => throw s!"unknown cache lease event {name.quote}"

def cacheLeaseAnswer (i : CacheLeaseInput) : Except String CacheLeaseOutput := do
  let ops ← i.ops.mapM cacheLeaseOpOf
  let s := CacheLease.run .epochScoped CacheLease.init ops
  pure { count := s.count, current := s.current, stale := s.stale, «protected» := CacheLease.protected_ s }

/-- Every event sequence of exactly `n` events. -/
def cacheLeaseSeqs : Nat → List (List String)
  | 0 => [[]]
  | n + 1 => (cacheLeaseSeqs n).flatMap fun rest => cacheLeaseOpTable.map fun (name, _) => name :: rest

/-- Every sequence of up to five events. -/
def cacheLeaseInputs : List CacheLeaseInput :=
  (List.range 6).flatMap fun n => (cacheLeaseSeqs n).map fun ops => ⟨ops⟩

def cacheLease : Model :=
  Model.ofPartial "cache_lease" .fixture cacheLeaseAnswer cacheLeaseInputs

#guard cacheLeaseInputs.length == 1365
-- `stale_release_harmless`: the regression trace leaves the fresh holder protected.
#guard ((cacheLeaseAnswer ⟨["acquire", "expire", "acquire", "release_stale"]⟩).toOption.map
  fun o => (o.current, o.«protected»)) == some (1, true)
-- `count_eq_current`, on every fixture case.
#guard cacheLeaseInputs.all fun i =>
  ((cacheLeaseAnswer i).toOption.map fun o => o.count == o.current) == some true

/-- This module's models, in fixture order. -/
def backfillIModels : List Model := [cacheLease]

#guard backfillIModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome

end Oracle
end SyrusModel
