/-!
# Capability-safe monitor placement

`RunCapabilities.required_for` reserves capabilities for enabled steps and for
every step with a valid temporary disable. That reservation is conservative:
the disable may expire while the run waits, while the runner starts, or while
an earlier step executes. Permanently disabled steps need no capability.

`queueSnapshotCounterexample` keeps the original behavior as a named witness:
a browser step disabled while queueing expires before execution, and a worker
without a browser is accepted. `claimTimeCounterexample` records the incomplete
first fix: recomputing only at claim time remains unsafe when expiry occurs
after the claim. `claim_safe` proves the fixed decision for every modeled
expiry schedule, including expiry after claim but before the step executes.
-/

namespace MonitorsModel
namespace CapabilityPlacement

inductive DisableSchedule where
  | permanent
  | enabledAtQueue
  | expiresBeforeClaim
  | expiresAfterClaim
  deriving DecidableEq, Repr

structure Situation where
  schedule : DisableSchedule
  workerOffers : Bool
  deriving DecidableEq, Repr

def enabledAtQueue : DisableSchedule → Bool
  | .enabledAtQueue => true
  | _ => false

def enabledAtClaim : DisableSchedule → Bool
  | .enabledAtQueue | .expiresBeforeClaim => true
  | _ => false

def enabledAtExecution : DisableSchedule → Bool
  | .permanent => false
  | _ => true

def temporarilyDisabled : DisableSchedule → Bool
  | .expiresBeforeClaim | .expiresAfterClaim => true
  | _ => false

def accepts (required workerOffers : Bool) : Bool := !required || workerOffers

def queueSnapshotAccepts (s : Situation) : Bool :=
  accepts (enabledAtQueue s.schedule) s.workerOffers

def claimTimeAccepts (s : Situation) : Bool :=
  accepts (enabledAtClaim s.schedule) s.workerOffers

def fixedClaimAccepts (s : Situation) : Bool :=
  accepts (enabledAtClaim s.schedule || temporarilyDisabled s.schedule) s.workerOffers

def executionSafe (s : Situation) : Prop :=
  enabledAtExecution s.schedule = true → s.workerOffers = true

theorem queueSnapshotCounterexample :
    queueSnapshotAccepts ⟨.expiresBeforeClaim, false⟩ = true ∧
    ¬executionSafe ⟨.expiresBeforeClaim, false⟩ := by
  simp [queueSnapshotAccepts, accepts, enabledAtQueue, executionSafe, enabledAtExecution]

theorem claimTimeCounterexample :
    claimTimeAccepts ⟨.expiresAfterClaim, false⟩ = true ∧
    ¬executionSafe ⟨.expiresAfterClaim, false⟩ := by
  simp [claimTimeAccepts, accepts, enabledAtClaim, executionSafe, enabledAtExecution]

theorem claim_safe (s : Situation) (h : fixedClaimAccepts s = true) : executionSafe s := by
  rcases s with ⟨schedule, offered⟩
  cases schedule <;> cases offered <;>
    simp_all [fixedClaimAccepts, accepts, enabledAtClaim, temporarilyDisabled,
      executionSafe, enabledAtExecution]

end CapabilityPlacement
end MonitorsModel
