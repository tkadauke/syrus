/-!
# Simulator reaper claim safety and worker-local progress

This models the reaper's two session observations around its booted-device
lookup. An active session assigned to this worker either protects its recorded
UDID or, while it is still choosing a device, blocks every shutdown on this
worker. Sessions assigned elsewhere and sessions with no assigned worker do
not block this worker.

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

theorem claimed_device_is_never_reaped (before after : List Session) (worker device : Nat) :
    mayReap (before ++ recorded worker device :: after) worker device = false := by
  simp [mayReap, protects, belongsTo, recorded]

theorem choosing_session_blocks_its_worker (before after : List Session) (worker device : Nat) :
    mayReap (before ++ choosing worker :: after) worker device = false := by
  simp [mayReap, protects, belongsTo, choosing]

theorem unassigned_session_does_not_block (worker device : Nat) :
    mayReap [unassigned] worker device = true := by
  simp [mayReap, protects, belongsTo, unassigned]

theorem ended_session_does_not_block (worker device : Nat) :
    mayReap [{ active := false, worker := some worker, udid := none }] worker device = true := by
  simp [mayReap, protects, belongsTo]

theorem recorded_other_device_allows_progress (worker claimed candidate : Nat)
    (different : claimed ≠ candidate) :
    mayReap [recorded worker claimed] worker candidate = true := by
  simp [mayReap, protects, belongsTo, recorded, different]

theorem record_before_recheck_protects_device (worker device : Nat) :
    mayReap [recorded worker device] worker device = false := by
  simp [mayReap, protects, belongsTo, recorded]

theorem old_unassigned_session_blocks_unrelated_worker :
    oldMayReap [unassigned] 7 99 = false := by
  decide

end SimulatorReaper
end IosModel
