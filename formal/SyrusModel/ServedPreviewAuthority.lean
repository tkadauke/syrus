/-!
# Served previews never exceed live authority

This model mirrors preview-token minting and panel serving. A private or
session-bound request is served only when the signed token's panel, disposable
session, immutable version, and execution mode all match. A bare public host
may serve only its defaults. The response mode is the token mode, static mode
never widens policy, and interactive device/CSP authority is the intersection
of the signed upper bound with the user's standing grants read at serve time.

`stale_grant_widened_before_fix` retains the former behavior as a named
counterexample: middleware trusted a still-valid token's captured grant after
the backing row had been revoked.
-/

namespace SyrusModel
namespace ServedPreviewAuthority

structure Input where
  publicBare : Bool
  tokenValid : Bool
  panelMatches : Bool
  sessionMatches : Bool
  versionMatches : Bool
  modeMatches : Bool
  tokenInteractive : Bool
  tokenDevice : Bool
  liveDevice : Bool
  tokenAsset : Bool
  liveAsset : Bool
  deriving DecidableEq, Repr

structure Decision where
  served : Bool
  interactive : Bool
  device : Bool
  asset : Bool
  deriving DecidableEq, Repr

def tokenMatches (input : Input) : Bool :=
  input.tokenValid && input.panelMatches && input.sessionMatches &&
    input.versionMatches && input.modeMatches

def decide (input : Input) : Decision :=
  let tokenServed := tokenMatches input
  let served := input.publicBare || tokenServed
  let widened := tokenServed && input.tokenInteractive && !input.publicBare
  {
    served
    interactive := served && (input.publicBare || input.tokenInteractive)
    device := widened && input.tokenDevice && input.liveDevice
    asset := widened && input.tokenAsset && input.liveAsset
  }

theorem served_only_with_matching_token_or_public_defaults (input : Input)
    (served : (decide input).served = true) :
    input.publicBare = true ∨ tokenMatches input = true := by
  simp [decide] at served
  exact served

theorem token_response_mode_equals_token (input : Input)
    (privateSession : input.publicBare = false)
    (served : (decide input).served = true) :
    (decide input).interactive = input.tokenInteractive := by
  simp [decide, tokenMatches, privateSession] at served ⊢
  simp_all

theorem static_preview_never_widens (input : Input)
    (static : input.tokenInteractive = false) :
    (decide input).device = false ∧ (decide input).asset = false := by
  simp [decide, static]

theorem response_policy_no_wider_than_live_grants (input : Input) :
    ((decide input).device = true → input.liveDevice = true) ∧
    ((decide input).asset = true → input.liveAsset = true) := by
  simp [decide]

theorem public_bare_host_uses_unwidened_defaults (input : Input)
    (publicBare : input.publicBare = true) :
    (decide input).served = true ∧ (decide input).interactive = true ∧
      (decide input).device = false ∧ (decide input).asset = false := by
  simp [decide, publicBare]

/-- Before the fix, the signed claim alone widened response policy even after
the corresponding live grant disappeared. -/
def decideBeforeFix (input : Input) : Decision :=
  let tokenServed := tokenMatches input
  {
    served := input.publicBare || tokenServed
    interactive := tokenServed && input.tokenInteractive
    device := tokenServed && input.tokenInteractive && input.tokenDevice
    asset := tokenServed && input.tokenInteractive && input.tokenAsset
  }

theorem stale_grant_widened_before_fix :
    let input : Input := {
      publicBare := false, tokenValid := true, panelMatches := true,
      sessionMatches := true, versionMatches := true, modeMatches := true,
      tokenInteractive := true, tokenDevice := true, liveDevice := false,
      tokenAsset := true, liveAsset := false }
    (decideBeforeFix input).device = true ∧
      (decideBeforeFix input).asset = true ∧
      (decide input).device = false ∧ (decide input).asset = false := by
  decide

end ServedPreviewAuthority
end SyrusModel
