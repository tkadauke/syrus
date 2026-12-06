/-!
# The tailnet hostname never reaches host authorization (NY59)

`Tailscale::HostAllowlist.sync` appends the tailnet hostname and IPs to
`Rails.application.config.hosts` (on boot, on enable and every tick), so
requests arriving over `tailscale serve` pass Rails host authorization.
But `ActionDispatch::HostAuthorization` copies `config.hosts` into its own
`Permissions` when the middleware stack is built (railties' Finisher
`:build_middleware_stack`), which runs before `after_initialize` -- where
plugin `on_boot` callbacks fire -- and long before any tick (which runs in
the job worker, not the web processes, anyway). Confirmed on a booted app:
after appending a host, `config.hosts` includes it and the middleware does
not allow it.

Modelled: the middleware decides from the list as it was at build time
(`snapshot`), or from a matcher consulted per request (`live`). With the
snapshot, a host the plugin adds after the build is never allowed
(`snapshot_never_allows_late_host`); with a live matcher reading the synced
names it is allowed from the next request on (`live_allows_synced_host`).
Which design to adopt is NY59.
-/

namespace TailscaleModel
namespace HostAllowlist

/-- Events in a process's life: the middleware is built, the plugin syncs a
host, a request for that host arrives. -/
inductive Ev where | build | sync | request deriving DecidableEq, Repr

structure S where
  built : Bool
  /-- `config.hosts` (or the synced names) includes the tailnet host. -/
  listed : Bool
  /-- The middleware's own copy includes it (snapshot design). -/
  copy : Bool
  allowed : List Bool
  deriving DecidableEq, Repr

def step (live : Bool) (s : S) : Ev → S
  | .build => { s with built := true, copy := s.listed }
  | .sync => { s with listed := true }
  | .request => if s.built then { s with allowed := s.allowed ++ [if live then s.listed else s.copy] } else s

def run (live : Bool) (s : S) : List Ev → S
  | [] => s
  | e :: es => run live (step live s e) es

def init : S := ⟨false, false, false, []⟩

/-- Rails builds the middleware before `after_initialize` (plugin boot) and
before any tick: the build always precedes the sync. -/
def railsOrders : List (List Ev) :=
  [[.build, .sync, .request], [.build, .request, .sync, .request]]

theorem snapshot_never_allows_late_host :
    railsOrders.all (fun es => (run false init es).allowed.all (· == false)) = true := by decide

theorem live_allows_synced_host :
    (run true init [.build, .sync, .request]).allowed = [true] := by decide

end HostAllowlist
end TailscaleModel
