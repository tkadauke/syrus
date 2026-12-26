import SyrusModel.ServedPreviewAuthority
import SyrusModel.Oracle.Protocol

namespace SyrusModel
namespace Oracle

open Lean

structure ServedPreviewAuthorityInput where
  token_device : Bool
  live_device : Bool
  token_asset : Bool
  live_asset : Bool
  deriving ToJson, FromJson

structure ServedPreviewAuthorityOutput where
  device : Bool
  asset : Bool
  deriving ToJson, FromJson

def servedPreviewAuthorityAnswer (input : ServedPreviewAuthorityInput) : ServedPreviewAuthorityOutput :=
  let decision := ServedPreviewAuthority.decide {
    publicBare := false, tokenValid := true, panelMatches := true,
    sessionMatches := true, versionMatches := true, modeMatches := true,
    tokenInteractive := true, tokenDevice := input.token_device,
    liveDevice := input.live_device, tokenAsset := input.token_asset,
    liveAsset := input.live_asset }
  { device := decision.device, asset := decision.asset }

def servedPreviewAuthorityCases : List ServedPreviewAuthorityInput :=
  [false, true].flatMap fun tokenDevice =>
    [false, true].flatMap fun liveDevice =>
      [false, true].flatMap fun tokenAsset =>
        [false, true].map fun liveAsset =>
          ⟨tokenDevice, liveDevice, tokenAsset, liveAsset⟩

def servedPreviewAuthority : Model :=
  Model.ofFn "served_preview_authority" .fixture
    servedPreviewAuthorityAnswer servedPreviewAuthorityCases

#guard servedPreviewAuthorityCases.length == 16
#guard (servedPreviewAuthority.fixtureCases servedPreviewAuthority.fixtureInputs).toOption.isSome

def servedPreviewAuthorityModels : List Model := [servedPreviewAuthority]

end Oracle
end SyrusModel
