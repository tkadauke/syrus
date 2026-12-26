/-!
# One companion per simulator without cross-device startup blocking

`CompanionManager` gives each UDID its own mutex. A start records the spawned
PID before polling health; success leaves that one entry running, while every
failure removes the matching entry and kills its PID. Calls for the same UDID
therefore serialize, but a slow health check holds no lock needed by another
UDID.

`old_global_lock_blocks_other_device` preserves the pre-fix behavior as a
named counterexample: while one device waited for health under the manager's
single mutex, another device could not enter `ensure_running`.
-/

namespace IosModel
namespace CompanionManager

inductive LockScope where
  | global
  | device
  deriving DecidableEq, Repr

inductive StartOutcome where
  | healthy
  | failed
  deriving DecidableEq, Repr

structure Device where
  entry : Option Nat
  spawned : List Nat
  killed : List Nat
  deriving DecidableEq, Repr

def empty : Device := { entry := none, spawned := [], killed := [] }

def start (pid : Nat) (outcome : StartOutcome) (device : Device) : Device :=
  let recorded := { device with entry := some pid, spawned := pid :: device.spawned }
  match outcome with
  | .healthy => recorded
  | .failed => { recorded with entry := none, killed := pid :: recorded.killed }

def accounted (device : Device) : Prop :=
  ∀ pid ∈ device.spawned, device.entry = some pid ∨ pid ∈ device.killed

def canEnter (scope : LockScope) (held requested : Nat) : Bool :=
  match scope with
  | .global => false
  | .device => held != requested

theorem successful_start_records_pid (pid : Nat) :
    (start pid .healthy empty).entry = some pid := by
  rfl

theorem failed_start_leaves_no_entry (pid : Nat) :
    (start pid .failed empty).entry = none := by
  rfl

theorem at_most_one_entry (device : Device) :
    device.entry.toList.length ≤ 1 := by
  cases device.entry <;> simp

theorem every_spawn_is_recorded_or_killed (pid : Nat) (outcome : StartOutcome) :
    accounted (start pid outcome empty) := by
  cases outcome <;> simp [start, empty, accounted]

theorem same_device_start_is_serialized (udid : Nat) :
    canEnter .device udid udid = false := by
  simp [canEnter]

theorem slow_start_does_not_block_other_device (held requested : Nat)
    (different : held != requested) :
    canEnter .device held requested = true := by
  simp [canEnter, different]

theorem old_global_lock_blocks_other_device :
    canEnter .global 0 1 = false := by
  rfl

end CompanionManager
end IosModel
