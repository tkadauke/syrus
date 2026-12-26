import IosModel.VideoLease
import SyrusModel.Oracle.Protocol

namespace IosModel
namespace Conformance

open Lean SyrusModel.Oracle VideoLease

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
  let deadline := stoppedBy i.lastKeepalive i.ttl i.driverIdleTimeout
  { stopped := i.driverReturnedAt ≤ deadline
    stoppedAt := i.driverReturnedAt
    driverCalls := 1 }

def videoLease : Model :=
  Model.ofFn "video_lease" .fixture answer [
    { lastKeepalive := 0, ttl := 25, driverIdleTimeout := 7, driverReturnedAt := 32 },
    { lastKeepalive := 8, ttl := 25, driverIdleTimeout := 7, driverReturnedAt := 40 }
  ]

def models : List Model := [videoLease]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome

end Conformance
end IosModel
