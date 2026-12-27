import IosModel.VideoLease
import IosModel.RuntimeWorkerRouting
import SyrusModel.Oracle.Protocol

namespace IosModel
namespace Conformance

open Lean SyrusModel.Oracle VideoLease RuntimeWorkerRouting

structure VideoLeaseInput where
  lastKeepalive : Nat
  ttl : Nat
  driverIdleTimeout : Nat
  driverReturnedAt : Nat
  deriving ToJson, FromJson

structure VideoLeaseOutput where
  stopped : Bool
  stoppedAt : Nat
  driverCalls : Nat
  deriving ToJson, FromJson

def answer (i : VideoLeaseInput) : VideoLeaseOutput :=
  let result := afterDriverReturn (i.lastKeepalive + i.ttl) i.driverReturnedAt
  { stopped := !result.running
    stoppedAt := result.now
    driverCalls := 1 }

def videoLease : Model :=
  Model.ofFn "video_lease" .fixture answer [
    { lastKeepalive := 0, ttl := 25, driverIdleTimeout := 7, driverReturnedAt := 32 },
    { lastKeepalive := 8, ttl := 25, driverIdleTimeout := 7, driverReturnedAt := 40 }
  ]

/-!
# Runtime worker routing fixture

The fixture enumerates all tool-presence combinations for two connected
macOS simulator workers and each preferred-worker choice. The Ruby conformance
spec obtains the requirement from the real iOS provider and routes through the
real core selector, comparing the selected worker with this model.
-/

structure RoutingInput where
  first_idb : Bool
  first_companion : Bool
  second_idb : Bool
  second_companion : Bool
  preferred : Nat
  deriving ToJson, FromJson

structure RoutingOutput where
  selected : Option Nat
  deriving ToJson, FromJson

def preferredOf : Nat → Preferred
  | 1 => .first
  | 2 => .second
  | _ => .none

def routingAnswer (input : RoutingInput) : RoutingOutput :=
  { selected := select ⟨input.first_idb, input.first_companion⟩
      ⟨input.second_idb, input.second_companion⟩ (preferredOf input.preferred) }

def bools : List Bool := [false, true]

def routingInputs : List RoutingInput :=
  bools.flatMap fun firstIdb =>
    bools.flatMap fun firstCompanion =>
      bools.flatMap fun secondIdb =>
        bools.flatMap fun secondCompanion =>
          [0, 1, 2].map fun preferred =>
            ⟨firstIdb, firstCompanion, secondIdb, secondCompanion, preferred⟩

def routingModel : Model :=
  Model.ofFn "ios_runtime_worker_routing" .fixture routingAnswer routingInputs

def models : List Model := [videoLease, routingModel]

#guard routingInputs.length == 48
#guard models.all fun model => (model.fixtureCases model.fixtureInputs).toOption.isSome

end Conformance
end IosModel
