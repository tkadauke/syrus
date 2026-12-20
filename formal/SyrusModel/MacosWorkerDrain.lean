/-!
# A macOS worker updates only while it has no Run

The rollout and Run claim paths serialize on the worker's `MacosWorkerDrain`
row.  This model abstracts `active_run_count` to `runActive`: zero versus a
positive count.  A blocking drain is exactly `draining` or `updating`, matching
the Ruby scope.  Heartbeat details, worker identity lookup, updater timeout,
and the Workflow/Step side effects after a successful claim are outside the
domain: none can weaken the shared drain-row exclusion.

`safe_after_every_schedule` proves the safety property for an arbitrary list
of events, not a bounded enumeration.  Forced rollout is explicit in the
invariant.  `failed_drain_does_not_block_next` is the liveness step: once a
vanished worker's drain is failed, `advance!` may select another outdated Mac.
`before_claim_can_race_update` retains the counterexample for the old claim
path, which did not recheck the drain while holding its lock.
-/

namespace SyrusModel
namespace MacosWorkerDrain

inductive DrainState where
  | absent | draining | updating | failed | completed
  deriving DecidableEq, Repr

structure State where
  drain : DrainState
  runQueued : Bool
  runActive : Bool
  forced : Bool
  anotherOutdatedWorker : Bool
  deriving DecidableEq, Repr

inductive Event where
  | deferBeforeClaim
  | claim
  | settle
  | heartbeatVanished
  | completeUpdate
  deriving DecidableEq, Repr

def blocking : DrainState → Bool
  | .draining | .updating => true
  | _ => false

/-- `RunJob#defer_for_macos_worker_drain?`: an early observation can hand the
Run back, but safety relies on the identical check in `claim`. -/
def deferForDrain (s : State) : State :=
  if s.runQueued && blocking s.drain then s else s

/-- `RunJob#claim_queued_run!`, called only after the locked drain lookup in
`acquire_run_execution!`. -/
def claim (s : State) : State :=
  if s.runQueued && !blocking s.drain
  then { s with runQueued := false, runActive := true }
  else s

/-- `MacosWorkerRollout#settle_drain!`; `runActive` is the positive branch of
`active_run_count`.  Both this transition and `claim` hold the drain lock. -/
def settle (s : State) : State :=
  if s.drain != .draining then s
  else if s.runActive && !s.forced then s
  else { s with drain := .updating }

def step (s : State) : Event → State
  | .deferBeforeClaim => deferForDrain s
  | .claim => claim s
  | .settle => settle s
  | .heartbeatVanished => if s.drain == .draining then { s with drain := .failed } else s
  | .completeUpdate => if s.drain == .updating then { s with drain := .completed } else s

def run : State → List Event → State
  | s, [] => s
  | s, event :: rest => run (step s event) rest

def Safe (s : State) : Prop := s.drain = .updating → s.forced = true ∨ s.runActive = false

instance (s : State) : Decidable (Safe s) := by
  unfold Safe
  infer_instance

theorem step_preserves_safe (s : State) (event : Event) (h : Safe s) : Safe (step s event) := by
  cases s with
  | mk drain queued active forced other =>
    cases drain <;> cases queued <;> cases active <;> cases forced <;>
      cases other <;> cases event <;> simp_all [Safe, step, deferForDrain, claim, settle, blocking]

/-- Safety holds after every schedule and for every initial state satisfying
the invariant. -/
theorem safe_after_every_schedule (s : State) (events : List Event) (h : Safe s) :
    Safe (run s events) := by
  induction events generalizing s with
  | nil => exact h
  | cons event rest ih => exact ih (step s event) (step_preserves_safe s event h)

/-- Failed drains are not admission-blocking, so `advance!` can leave the old
failure intact and select another outdated worker. -/
def advance (s : State) : State :=
  if blocking s.drain then settle s
  else if s.anotherOutdatedWorker then
    let next := { s with drain := .draining, anotherOutdatedWorker := false }
    settle next
  else s

theorem failed_drain_does_not_block_next (s : State)
    (failed : s.drain = .failed) (next : s.anotherOutdatedWorker = true)
    (idle : s.runActive = false) :
    (advance s).drain = .updating := by
  simp [advance, settle, blocking, failed, next, idle]

/-- Counterexample for the pre-fix claim path: the early guard saw no drain,
the rollout began updating, and the unchecked claim then started a Run. -/
def claimBeforeFix (s : State) : State :=
  if s.runQueued then { s with runQueued := false, runActive := true } else s

theorem before_claim_can_race_update :
    let initial : State := ⟨.absent, true, false, false, false⟩
    let updating := { initial with drain := .updating }
    (claimBeforeFix updating).drain = .updating ∧
      (claimBeforeFix updating).runActive = true := by
  decide

end MacosWorkerDrain
end SyrusModel
