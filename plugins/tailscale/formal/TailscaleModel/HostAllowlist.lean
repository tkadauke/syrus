/-!
# The tailnet hostname is allowed only from boot configuration, and the
# admin page says exactly when it is missing (F243, NY59 = B)

Rails copies `config.hosts` into `ActionDispatch::HostAuthorization` when it
builds the middleware stack, before plugin boot callbacks run. The plugin's
`Tailscale::HostAllowlist` used to append the tailnet hostname to
`config.hosts` on boot, enable and every tick, which never reached the
middleware (`before_runtime_edit_never_applied`; F239). Per the operator's
NY59 decision (B) that sync is gone: the operator lists the hostname in
`SYRUS_ALLOWED_HOSTS` before boot, and `Tailscale::StatusPayload` reports the
hostname (`allowed_host`) and whether the running app accepts it
(`allowed_host_configured`: host authorization off, or the boot-time list
allows it), which **Admin → Tailscale** turns into a hint. The payload never
edits the list.

Proved over every boot configuration (host authorization off, the hostname
listed, or not) and every tailnet state (no hostname yet, a hostname): a
request over the tailnet name is accepted exactly when it was configured at
boot (`allowed_iff_configured_at_boot`); the page shows the hint exactly
when such a request would be rejected (`hint_iff_rejected`); and reading the
status never changes what is accepted (`status_is_read_only`).
-/

namespace TailscaleModel
namespace HostAllowlist

/-- How `config.hosts` looked when the app booted. -/
inductive Boot where | authorizationOff | listed | notListed deriving DecidableEq, Repr

structure S where
  boot : Boot
  hostname : Bool
  deriving DecidableEq, Repr

/-- `HostAuthorization` decides from the list copied at boot. -/
def accepted (s : S) : Bool := s.boot == .authorizationOff || s.boot == .listed

/-- `StatusPayload#allowed_host_configured`. -/
def configured (s : S) : Bool := s.hostname && (s.boot == .authorizationOff || s.boot == .listed)

/-- The page shows the hint when there is a hostname and it is not configured. -/
def hint (s : S) : Bool := s.hostname && !configured s

/-- Reading the status: no change to the boot list. -/
def readStatus (s : S) : S := s

def states : List S :=
  [Boot.authorizationOff, .listed, .notListed].flatMap fun b => [true, false].map fun h => ⟨b, h⟩

theorem allowed_iff_configured_at_boot :
    states.all (fun s => !s.hostname || accepted s == configured s) = true := by decide

theorem hint_iff_rejected : states.all (fun s => hint s == (s.hostname && !accepted s)) = true := by decide

theorem status_is_read_only : states.all (fun s => accepted (readStatus s) == accepted s) = true := by decide

/-- Before: a runtime edit to `config.hosts` after the middleware copied it
did not change what was accepted. -/
def acceptedAfterRuntimeEdit (s : S) : Bool := accepted s

theorem before_runtime_edit_never_applied :
    acceptedAfterRuntimeEdit ⟨.notListed, true⟩ = false := by decide

end HostAllowlist
end TailscaleModel
