/-!
# Capability-safe monitor placement

`RunCapabilities.required_for` computes the capabilities of the steps enabled
at a given time. The runner uses the same time-sensitive enabled decision when
it executes. `ExecuteRunJob#can_take?` must therefore recompute requirements
when a worker tries to claim the run, rather than trust the queue-time snapshot.

`queueSnapshotCounterexample` keeps the pre-fix behavior as a named witness: a
browser step is disabled while queueing, its disable expires while it waits,
and a worker without a browser can be accepted even though the runner executes
that step. `claim_safe` proves the fixed decision accepts a worker only if it
offers every capability needed by the steps enabled at execution time.
-/

namespace MonitorsModel
namespace CapabilityPlacement

structure Situation where
  enabledAtQueue : Bool
  enabledAtExecution : Bool
  workerOffers : Bool
  deriving DecidableEq, Repr

def required (enabled : Bool) : Bool := enabled

def queueSnapshotAccepts (s : Situation) : Bool :=
  !required s.enabledAtQueue || s.workerOffers

def claimAccepts (s : Situation) : Bool :=
  !required s.enabledAtExecution || s.workerOffers

def executionSafe (s : Situation) : Prop :=
  required s.enabledAtExecution = true → s.workerOffers = true

theorem queueSnapshotCounterexample :
    queueSnapshotAccepts ⟨false, true, false⟩ = true ∧
    ¬executionSafe ⟨false, true, false⟩ := by
  constructor <;> simp [queueSnapshotAccepts, required, executionSafe]

theorem claim_safe (s : Situation) (h : claimAccepts s = true) : executionSafe s := by
  rcases s with ⟨queued, enabled, offered⟩
  cases enabled <;> cases offered <;> simp_all [claimAccepts, required, executionSafe]

end CapabilityPlacement
end MonitorsModel
