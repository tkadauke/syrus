/-!
# One companion per simulator without cross-device startup blocking

This model mirrors `CompanionManager#ensure_running`, `#start`,
`#wait_healthy`, `#stop_entry`, and `#healthy_entry?`. Ports, addresses, the
quarter-second polling interval, and exception classes are abstracted because
they do not affect process ownership. `WaitOutcome` retains every terminal
branch of `wait_healthy`: healthy, dead, timed out, and a raised health probe.

`Request` is one serialized `ensure_running` call. `runRequests` proves process
accounting for every finite sequence of calls, rather than one concrete trace.
The lock model is deliberately finer grained: arbitrary `acquire`, `poll`, and
`release` steps represent concurrent callers. A poll is the slow portion of
`wait_healthy`. The lock the Ruby code holds is the requested UDID, so after
every arbitrary schedule prefix a free, different UDID can still acquire its
own lock. The Ruby interleaving spec forces that overlap with the shared
concurrent-writer harness.

`before_global_lock_blocks_other_device` preserves the pre-fix behavior as a
named counterexample: a poll under the old manager-wide lock prevented every
other caller from acquiring, regardless of UDID.
-/

namespace IosModel
namespace CompanionManager

inductive WaitOutcome where
  | healthy
  | dead
  | timedOut
  | probeRaised
  deriving DecidableEq, Repr

structure Device where
  entry : Option Nat
  spawned : List Nat
  killed : List Nat
  deriving DecidableEq, Repr

def empty : Device := { entry := none, spawned := [], killed := [] }

/-- `healthy_entry?`: both process liveness and the port probe must pass. -/
def healthyEntry (alive probeHealthy : Bool) : Bool := alive && probeHealthy

/-- `wait_healthy`: retain each success/failure branch, abstracting poll count. -/
def waitHealthy (outcome : WaitOutcome) : Bool :=
  match outcome with
  | .healthy => true
  | .dead | .timedOut | .probeRaised => false

/-- The identity guard used by `delete_entry(udid, expected)`. -/
def deleteExpected (pid : Nat) (device : Device) : Device :=
  if device.entry = some pid then { device with entry := none } else device

/-- `stop_entry`: delete the current entry and kill exactly that PID. -/
def stopEntry (device : Device) : Device :=
  match device.entry with
  | none => device
  | some pid => { device with entry := none, killed := pid :: device.killed }

/-- `start`: record before polling; every failing exit removes and kills it. -/
def start (pid : Nat) (outcome : WaitOutcome) (device : Device) : Device :=
  let recorded := { device with entry := some pid, spawned := pid :: device.spawned }
  if waitHealthy outcome then recorded
  else
    let removed := deleteExpected pid recorded
    { removed with killed := pid :: removed.killed }

structure Request where
  pid : Nat
  entryAlive : Bool
  entryProbeHealthy : Bool
  outcome : WaitOutcome
  deriving DecidableEq, Repr

/-- `ensure_running`: reuse a healthy entry, otherwise stop stale state and start. -/
def ensureRunning (request : Request) (device : Device) : Device :=
  match device.entry with
  | some _ =>
      if healthyEntry request.entryAlive request.entryProbeHealthy then device
      else start request.pid request.outcome (stopEntry device)
  | none => start request.pid request.outcome device

def accounted (device : Device) : Prop :=
  ∀ pid ∈ device.spawned, device.entry = some pid ∨ pid ∈ device.killed

theorem stopEntry_preserves_accounted (device : Device) (h : accounted device) :
    accounted (stopEntry device) := by
  cases current : device.entry with
  | none => simpa [stopEntry, current] using h
  | some currentPid => simpa [stopEntry, current, accounted, eq_comm] using h

theorem start_preserves_accounted (pid : Nat) (outcome : WaitOutcome) (device : Device)
    (h : accounted device) (vacant : device.entry = none) :
    accounted (start pid outcome device) := by
  cases outcome <;> simp_all [start, waitHealthy, deleteExpected, accounted]

theorem ensureRunning_preserves_accounted (request : Request) (device : Device)
    (h : accounted device) : accounted (ensureRunning request device) := by
  cases current : device.entry with
  | none =>
      simpa [ensureRunning, current] using
        start_preserves_accounted request.pid request.outcome device h current
  | some pid =>
      cases healthy : healthyEntry request.entryAlive request.entryProbeHealthy
      · rw [show ensureRunning request device =
            start request.pid request.outcome (stopEntry device) by
              simp [ensureRunning, current, healthy]]
        exact start_preserves_accounted request.pid request.outcome (stopEntry device)
          (stopEntry_preserves_accounted device h) (by simp [stopEntry, current])
      · simpa [ensureRunning, current, healthy] using h

def runRequests (requests : List Request) (device : Device := empty) : Device :=
  requests.foldl (fun state request => ensureRunning request state) device

theorem runRequests_preserves_accounted (requests : List Request) (device : Device)
    (h : accounted device) : accounted (runRequests requests device) := by
  induction requests generalizing device with
  | nil => simpa [runRequests] using h
  | cons request rest ih =>
      simp only [runRequests, List.foldl_cons]
      exact ih (ensureRunning request device) (ensureRunning_preserves_accounted request device h)

theorem every_spawn_is_recorded_or_killed (requests : List Request) :
    accounted (runRequests requests) := by
  exact runRequests_preserves_accounted requests empty (by simp [empty, accounted])

theorem at_most_one_entry (device : Device) : device.entry.toList.length ≤ 1 := by
  cases device.entry <;> simp

theorem failed_start_leaves_no_entry (pid : Nat) (outcome : WaitOutcome)
    (failed : outcome ≠ .healthy) :
    (start pid outcome empty).entry = none := by
  cases outcome <;> simp_all [start, waitHealthy, deleteExpected, empty]

inductive LockStep where
  | acquire (udid : Nat)
  | poll (udid : Nat)
  | release (udid : Nat)
  deriving DecidableEq, Repr

/-- UDIDs whose device-local mutex is held. -/
abbrev Locks := List Nat

def lockStep (locks : Locks) : LockStep → Locks
  | .acquire udid => if udid ∈ locks then locks else udid :: locks
  | .poll _ => locks
  | .release udid => locks.erase udid

def runLocks (schedule : List LockStep) : Locks := schedule.foldl lockStep []

/-- Same-device callers serialize after every arbitrary schedule prefix. -/
theorem held_device_cannot_acquire_twice (schedule : List LockStep) (udid : Nat)
    (held : udid ∈ runLocks schedule) :
    lockStep (runLocks schedule) (.acquire udid) = runLocks schedule := by
  simp [lockStep, held]

/-- A slow poll on one device never blocks a free device, after every schedule prefix. -/
theorem slow_start_does_not_block_other_device (schedule : List LockStep)
    (held requested : Nat) (_slow : held ∈ runLocks schedule)
    (free : requested ∉ runLocks schedule) (_different : held ≠ requested) :
    requested ∈ lockStep (lockStep (runLocks schedule) (.poll held)) (.acquire requested) := by
  simp [lockStep, free]

inductive GlobalStep where | acquire | poll | release
  deriving DecidableEq, Repr

def globalStep (held : Bool) : GlobalStep → Bool
  | .acquire => held
  | .poll => held
  | .release => false

/-- Whether another caller may acquire the old manager-wide mutex. -/
def globalCanAcquire (held : Bool) : Bool := !held

/-- Before the fix, polling while holding the sole lock blocked another device. -/
theorem before_global_lock_blocks_other_device :
    globalCanAcquire (globalStep true .poll) = false := by
  rfl

end CompanionManager
end IosModel
