import MonitorsModel.MonitorRuns

/-!
# A worker's runner pool has one executor per claimed run

This model follows `ExecuteRunJob#can_take?` and `#claim_slot`,
`RunnerApi#start`, `RunChannel#call`, and `Interruption.interrupt!`.

`ExecuteRunJob#can_take?` checks whether the worker's advertised capabilities
satisfy the run before `claim_slot` executes. A failed check exits without
claiming a slot or opening a channel, so it cannot change the pool count or run
ownership and has no transition in this model.

The pre-fix claim accepted both an unowned run and a run already owned by the
same hostname. `beforeFixDuplicateClaimInterruptsExecutor` preserves the
resulting counterexample: a duplicate delivery opens a second channel, its
start is refused because the first executor made the run `running`, and
channel exit interrupts the run that first executor is still executing.

The fixed claim is a one-time ownership transition from no worker to this
worker. `claimPreservesCapacity` proves that a worker starting within its pool
limit cannot exceed it, and `claimedRunRejectsDuplicate` proves that a second
delivery for the same run cannot acquire an executor.
-/

namespace MonitorsModel
namespace RunnerPoolSafety

open MonitorRuns

structure ClaimState where
  runState : RunState
  owned : Bool
  held : Nat
  deriving DecidableEq, Repr

/-- The old `worker_hostname: [nil, hostname]` update predicate. -/
def oldClaim (poolSize : Nat) (state : ClaimState) : ClaimState × Bool :=
  if state.runState = .queued && (if state.owned then state.held - 1 else state.held) < poolSize then
    ({ state with owned := true, held := if state.owned then state.held else state.held + 1 }, true)
  else
    (state, false)

/-- The fixed atomic transition requires an unowned queued run. -/
def claim (poolSize : Nat) (state : ClaimState) : ClaimState × Bool :=
  if state.runState = .queued && !state.owned && state.held < poolSize then
    ({ state with owned := true, held := state.held + 1 }, true)
  else
    (state, false)

/-- `RunnerApi#start`: only the first channel can move queued to running. -/
def start (state : ClaimState) : ClaimState × Bool :=
  if state.runState = .queued then ({ state with runState := .running }, true)
  else (state, false)

/-- A refused duplicate exits and `RunChannel#call` interrupts in-flight work. -/
def refusedChannelExit (state : ClaimState) : ClaimState :=
  if isInFlight state.runState then { state with runState := .interrupted } else state

/-- Named pre-fix counterexample: the duplicate claim can end the live run. -/
theorem beforeFixDuplicateClaimInterruptsExecutor :
    let queued : ClaimState := ⟨.queued, false, 0⟩
    let (firstClaim, _) := oldClaim 1 queued
    let (_, duplicateAccepted) := oldClaim 1 firstClaim
    let (running, _) := start firstClaim
    duplicateAccepted = true ∧ (refusedChannelExit running).runState = .interrupted := by
  decide

theorem claimPreservesCapacity (poolSize : Nat) (state : ClaimState)
    (within : state.held ≤ poolSize) : (claim poolSize state).1.held ≤ poolSize := by
  unfold claim
  split <;> simp_all <;> omega

theorem claimedRunRejectsDuplicate (poolSize : Nat) (state : ClaimState)
    (queued : state.runState = .queued) (owned : state.owned = true) :
    (claim poolSize state).2 = false := by
  simp [claim, queued, owned]

theorem oneRunHasOneExecutor (poolSize : Nat) (state : ClaimState)
    (accepted : (claim poolSize state).2 = true) :
    (claim poolSize (claim poolSize state).1).2 = false := by
  unfold claim at accepted ⊢
  split at accepted <;> simp_all

end RunnerPoolSafety
end MonitorsModel
