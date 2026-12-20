import SyrusModel.ImagePullability
import SyrusModel.Oracle.Protocol

namespace SyrusModel
namespace Oracle

open Lean

structure ImagePullabilityInput where
  available : Bool
  revoked : Bool
  candidate : Bool
  complete : Bool
  accepted : Bool
  invalidated : Bool
  unexpired : Bool
  deriving ToJson, FromJson

structure ImagePullabilityOutput where
  pullable : Bool
  deriving ToJson, FromJson

def imagePullabilityAnswer (i : ImagePullabilityInput) : ImagePullabilityOutput :=
  { pullable := ImagePullability.pullable {
      available := i.available, revoked := i.revoked, candidate := i.candidate,
      complete_ := i.complete, accepted := i.accepted,
      invalidated := i.invalidated, unexpired := i.unexpired } }

/-- Every combination of the facts read by Ruby's pullability gates. -/
def imagePullabilityCases : List ImagePullabilityInput :=
  let bs := [false, true]
  bs.flatMap fun available => bs.flatMap fun revoked => bs.flatMap fun candidate =>
    bs.flatMap fun accepted => bs.flatMap fun invalidated => bs.map fun unexpired =>
      ⟨available, revoked, candidate, accepted, accepted, invalidated, unexpired⟩

def imagePullability : Model :=
  Model.ofFn "image_pullability" .fixture imagePullabilityAnswer imagePullabilityCases

#guard imagePullabilityCases.length == 64
#guard (imagePullability.fixtureCases imagePullability.fixtureInputs).toOption.isSome

def imagePullabilityModels : List Model := [imagePullability]

end Oracle
end SyrusModel
