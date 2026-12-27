/-!
# Simulator reaper claim safety and worker-local progress

This models the reaper's two session observations around its booted-device
lookup. An active session assigned to this worker either protects its recorded
UDID or, while it is still choosing a device, blocks every shutdown on this
worker. Sessions assigned elsewhere and sessions with no assigned worker do
not block this worker.

The mirrored Ruby methods contain mechanics outside this claim. `busy?` is a
conservative process guard: either of `call`'s busy checks can only prevent a
shutdown, so the safety proof considers the branch where both checks are
false. Likewise, an empty/failed/invalid device listing, an empty initial
`booted - owned` subtraction, and a failed shutdown can only remove devices
from the successfully reaped result; device enumeration, JSON parsing, result
status/logging, ordering, and shell success are therefore abstracted away.
The initial owned-device subtraction and the final per-device re-check use the
same `protects` decision represented by `mayReap`; proving the final check is
enough for the claim because every shutdown passes through it.

`record_metadata!` reloads the row and merges metadata before one database
update. The model abstracts that implementation to the atomic transition from
`choosing worker` to `recorded worker device`: unrelated metadata fields do
not participate in the reaper decision. Worker assignment, metadata recording,
and the final observation plus shutdown all take the same worker-resource lock.
The model represents that lock explicitly: a claim cannot complete during the
reaper critical section, while a claim completed before lock acquisition is in
the locked snapshot. The forced Ruby interleavings check both possible orders.
Concurrent unrelated metadata writers and database failure are outside this
claim.

`old_unassigned_session_blocks_unrelated_worker` preserves the pre-fix
counterexample: the old worker predicate treated a missing worker as matching
every worker. The fixed predicate requires an exact worker match. The reaper
uses the current session state at its final per-device re-check, so
`record_before_recheck_protects_device` covers metadata recording between the
initial observation and shutdown decision. The model assumes database reads
eventually observe a completed metadata write; database unavailability and a
session that never records a device or ends are outside the liveness claim.
-/

namespace IosModel
namespace SimulatorReaper

structure Session where
  active : Bool
  worker : Option Nat
  udid : Option Nat
  deriving DecidableEq, Repr

def belongsTo (worker : Nat) (session : Session) : Bool :=
  session.active && session.worker == some worker

def oldBelongsTo (worker : Nat) (session : Session) : Bool :=
  session.active && (session.worker.isNone || session.worker == some worker)

def protects (worker device : Nat) (session : Session) : Bool :=
  belongsTo worker session && (session.udid.isNone || session.udid == some device)

def oldProtects (worker device : Nat) (session : Session) : Bool :=
  oldBelongsTo worker session && (session.udid.isNone || session.udid == some device)

def mayReap (sessions : List Session) (worker device : Nat) : Bool :=
  !(sessions.any (protects worker device))

def oldMayReap (sessions : List Session) (worker device : Nat) : Bool :=
  !(sessions.any (oldProtects worker device))

def choosing (worker : Nat) : Session :=
  { active := true, worker := some worker, udid := none }

def unassigned : Session :=
  { active := true, worker := none, udid := none }

def recorded (worker device : Nat) : Session :=
  { active := true, worker := some worker, udid := some device }

inductive LockOwner where
  | free
  | reaper
  | claimant
  deriving DecidableEq, Repr

structure WorkerWorld where
  sessions : List Session
  lockOwner : LockOwner
  deriving DecidableEq, Repr

def beginReap (world : WorkerWorld) : WorkerWorld :=
  if world.lockOwner == .free then { world with lockOwner := .reaper } else world

def recordClaim (world : WorkerWorld) (worker device : Nat) : WorkerWorld :=
  if world.lockOwner == .free then
    { sessions := recorded worker device :: world.sessions, lockOwner := .free }
  else
    world

def lockedShutdownPermitted (world : WorkerWorld) (worker device : Nat) : Bool :=
  world.lockOwner == .reaper && mayReap world.sessions worker device

theorem claimed_device_is_never_reaped (before after : List Session) (worker device : Nat) :
    mayReap (before ++ recorded worker device :: after) worker device = false := by
  simp [mayReap, protects, belongsTo, recorded]

theorem choosing_session_blocks_its_worker (before after : List Session) (worker device : Nat) :
    mayReap (before ++ choosing worker :: after) worker device = false := by
  simp [mayReap, protects, belongsTo, choosing]

theorem unassigned_session_does_not_block (before after : List Session) (worker device : Nat) :
    mayReap (before ++ unassigned :: after) worker device = mayReap (before ++ after) worker device := by
  simp [mayReap, protects, belongsTo, unassigned]

theorem ended_session_does_not_block (before after : List Session) (worker device : Nat) :
    mayReap (before ++ { active := false, worker := some worker, udid := none } :: after) worker device =
      mayReap (before ++ after) worker device := by
  simp [mayReap, protects, belongsTo]

theorem recorded_other_device_does_not_block (before after : List Session) (worker claimed candidate : Nat)
    (different : claimed ≠ candidate) :
    mayReap (before ++ recorded worker claimed :: after) worker candidate =
      mayReap (before ++ after) worker candidate := by
  have unequal : (claimed == candidate) = false := beq_eq_false_iff_ne.mpr different
  simp [mayReap, protects, belongsTo, recorded, unequal]

theorem record_before_recheck_protects_device (worker device : Nat) :
    mayReap [recorded worker device] worker device = false := by
  simp [mayReap, protects, belongsTo, recorded]

theorem recorded_before_lock_is_not_shutdown (sessions : List Session) (worker device : Nat) :
    lockedShutdownPermitted
      (beginReap (recordClaim { sessions := sessions, lockOwner := .free } worker device))
      worker device = false := by
  simp [lockedShutdownPermitted, beginReap, recordClaim, mayReap, protects, belongsTo, recorded]

theorem record_cannot_complete_during_shutdown (sessions : List Session) (worker device : Nat) :
    recordClaim { sessions := sessions, lockOwner := .reaper } worker device =
      { sessions := sessions, lockOwner := .reaper } := by
  simp [recordClaim]

theorem old_unassigned_session_blocks_unrelated_worker :
    oldMayReap [unassigned] 7 99 = false := by
  decide

end SimulatorReaper
end IosModel
