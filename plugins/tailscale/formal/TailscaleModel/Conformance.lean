import TailscaleModel.HostAllowlist
import SyrusModel.Oracle.Protocol

/-!
# The tailscale decisions as oracle models (formal/ORACLE.md)

Served by `tailscale_oracle` (`TailscaleModel.Oracle`). Each model's answer is
the model's own definition; `formal/regenerate-fixtures` writes
`plugins/tailscale/formal/fixtures/<name>.json`, which the specs under
`plugins/tailscale/spec/formal/` compare with the Ruby.
-/

namespace TailscaleModel
namespace Conformance

open Lean SyrusModel.Oracle

/-! ## `host_allowlist`: `Tailscale::StatusPayload#call` and `#host_allowed?` -/

def bootTable : List (HostAllowlist.Boot × String) :=
  [(.authorizationOff, "authorization_off"), (.listed, "listed"), (.notListed, "not_listed")]

structure HostAllowlistInput where
  /-- How `config.hosts` looked at boot. -/
  boot : String
  /-- Whether the tailnet reports a hostname. -/
  hostname : Bool
  deriving ToJson, FromJson

structure HostAllowlistOutput where
  /-- Whether host authorization accepts a request for the tailnet hostname
  (only meaningful when there is one). -/
  accepted : Bool
  /-- `allowed_host_configured` in the status payload. -/
  configured : Bool
  /-- Whether Admin → Tailscale shows the `SYRUS_ALLOWED_HOSTS` hint. -/
  hint : Bool
  /-- Whether acceptance after reading the status equals acceptance before. -/
  read_only : Bool
  deriving ToJson, FromJson

def hostAllowlistAnswer (i : HostAllowlistInput) : Except String HostAllowlistOutput := do
  let boot ← enumFromJson "boot" bootTable (toJson i.boot)
  let s : HostAllowlist.S := ⟨boot, i.hostname⟩
  pure {
    accepted := HostAllowlist.accepted s
    configured := HostAllowlist.configured s
    hint := HostAllowlist.hint s
    read_only := HostAllowlist.accepted (HostAllowlist.readStatus s) == HostAllowlist.accepted s }

def bootName (b : HostAllowlist.Boot) : String :=
  ((bootTable.find? (·.1 == b)).map (·.2)).getD ""

/-- Every boot configuration against every tailnet state (`HostAllowlist.states`). -/
def hostAllowlist : Model :=
  Model.ofPartial "host_allowlist" .fixture hostAllowlistAnswer
    (HostAllowlist.states.map fun s => ⟨bootName s.boot, s.hostname⟩)

/-- The tailscale models, in fixture order. -/
def models : List Model := [hostAllowlist]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard models.map (·.fixtureInputs.length) == [6]
-- No tailnet hostname yet: nothing to configure, so no hint.
#guard (hostAllowlist.answer (toJson ({ boot := "not_listed", hostname := false } : HostAllowlistInput))).toOption ==
  some (toJson ({ accepted := false, configured := false, hint := false, read_only := true } : HostAllowlistOutput))
-- A hostname that was not listed at boot is rejected, so the hint shows.
#guard (hostAllowlist.answer (toJson ({ boot := "not_listed", hostname := true } : HostAllowlistInput))).toOption ==
  some (toJson ({ accepted := false, configured := false, hint := true, read_only := true } : HostAllowlistOutput))
#guard (hostAllowlist.answer (toJson ({ boot := "nope", hostname := true } : HostAllowlistInput))).toOption.isNone

end Conformance
end TailscaleModel
