/-!
# A simulator stops only after its final user releases it

`RelayHandler` serializes device selection, boot and claim creation. A claim
belongs to a runtime session (and therefore its owning Run). The
model deliberately distinguishes the device-level `managed` fact (the relay
booted it) from the old per-session `bootedBySession` fact.

The named `old_stop_shuts_down_under_another_session` example preserves the
pre-fix bug: the first session booted the device, a second session then shared
it, and stopping the first session shut it down. `stop` never shuts a shared device
down because a separate grader Run is invisible to relay-local claims; the
host-idle reaper owns shutdown and checks both active Runs and sessions.
Companion teardown is permitted only when no session claims remain. The proofs
range over arbitrary claim lists, not only the two Ruby fixture sessions.
-/

namespace IosModel
namespace SimulatorDeviceClaims

inductive User where
  | session (id : Nat)
  | run (id : Nat)
  deriving DecidableEq, Repr

/-- A review uses a fresh simulator. Its reserved name identifies the
owner even when the daemon loses its in-memory claims. -/
inductive Pool where
  | shared
  | review (owner : Nat)

def selectable : Pool → Bool
  | .shared => true
  | .review _ => false

def disposable (pool : Pool) (session : Nat) (matchesUDID : Bool) : Bool :=
  match pool with
  | .shared => false
  | .review owner => matchesUDID && owner == session

theorem review_is_private (owner other : Nat) (different : owner ≠ other) (matchesUDID : Bool) :
    selectable (.review owner) = false ∧
    disposable (.review owner) other matchesUDID = false ∧
    disposable (.review owner) owner true = true := by
  simp [selectable, disposable, different]

structure Device where
  booted : Bool
  managed : Bool
  claims : List User
  deriving DecidableEq, Repr

inductive StopAction where | none | stopCompanion | shutdown
  deriving DecidableEq, Repr

structure StartResult where
  device : Device
  bootedBySession : Bool
  deriving DecidableEq, Repr

def start (device : Device) (user : User) : StartResult :=
  let newlyBooted := !device.booted
  { device := {
      booted := true
      managed := device.managed || newlyBooted
      claims := if user ∈ device.claims then device.claims else user :: device.claims }
    bootedBySession := newlyBooted }

def remainingClaims (device : Device) (user : User) : List User :=
  device.claims.erase user

def stop (device : Device) (user : User) : StopAction :=
  if user ∉ device.claims then .none
  else if (remainingClaims device user).isEmpty then
    if device.managed then .none else .stopCompanion
  else .none

def oldStop (bootedBySession : Bool) : StopAction :=
  if bootedBySession then .shutdown else .stopCompanion

def sharedManaged : Device :=
  { booted := true, managed := true, claims := [.session 0, .session 1] }

theorem old_stop_shuts_down_under_another_session :
    oldStop true = .shutdown ∧ .session 1 ∈ remainingClaims sharedManaged (.session 0) := by
  decide

theorem shutdown_only_without_other_users (device : Device) (user : User)
    (h : stop device user = .shutdown) :
    (remainingClaims device user).isEmpty = true := by
  by_cases remaining : remainingClaims device user = []
  · simp [remaining]
  · by_cases claimed : user ∈ device.claims <;> simp_all [stop]

theorem session_stop_never_shuts_down (device : Device) (user : User) :
    stop device user ≠ .shutdown := by
  by_cases claimed : user ∈ device.claims <;>
    by_cases remaining : remainingClaims device user = [] <;>
      cases managed : device.managed <;> simp_all [stop]

theorem companion_stops_only_without_other_users (device : Device) (user : User)
    (h : stop device user = .stopCompanion) :
    (remainingClaims device user).isEmpty = true := by
  by_cases remaining : remainingClaims device user = []
  · simp [remaining]
  · by_cases claimed : user ∈ device.claims <;> simp_all [stop]

theorem example_first_of_two_starts_is_the_only_booter :
    let first := start { booted := false, managed := false, claims := [] } (.session 0)
    let second := start first.device (.session 1)
    first.bootedBySession = true ∧ second.bootedBySession = false := by
  decide

theorem example_fixed_stop_preserves_shared_device :
    stop sharedManaged (.session 0) = .none := by
  decide

end SimulatorDeviceClaims
end IosModel
