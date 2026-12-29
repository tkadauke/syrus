import SyrusModel.LockSafety

/-!
# Break-glass placement and budget checkpoints

The decision starts after Enqueuer validates the request and selects a workflow.
Its validation, artifact writes, audit, manual chain construction, checkpoint
publication, summary, push and GitHub outcome verification are tracked for
drift because they carry the repair kind. They cannot decide worker membership
or the budget at a checkpoint, so their side effects and failures are excluded.

`repair` is the dedicated step registry binding (role and worker class), even
on retry. Other roles, including the execution gate's candidate and fallback,
are equivalent here because none activates this budget. `workflow` is the
template's class requirement. `distributed` is the existing immutable target
decision. Queue subscription, affinity, liveness, platform compatibility,
drain and version checks are assumed satisfied for the candidate under test.
`healthy` means no blocking smoke or observed gap for that step, including
the Ruby policy for missing reports. Only explicit broker membership counts.

Elapsed time is whole seconds since the recorded start (or initialization
when absent), since ceil(deadline - now) <= 0 exactly at expiry. Calls are
persisted plus newly reported tool_call events. We assume a nondecreasing
clock and count. The stop predicate describes one agent process poll. The
failure decision describes preflight and normal provider return, including
a provider timeout. Exceptions bypass return checking. Event delivery, polling
latency, termination, cleanup and external effects are outside these decisions.
-/
namespace SyrusModel.BreakGlass

def needsBroker (distributed repair workflow : Bool) :=
  !distributed && (repair || workflow)

def eligible (required broker healthy : Bool) := (!required || broker) && healthy

def remaining (elapsed calls : Nat) : Bool := elapsed < 900 && calls < 100

def stop (requested : Bool) (elapsed calls : Nat) :=
  !remaining elapsed calls || requested

def failure (timedOut : Bool) (elapsed calls : Nat) : String :=
  if timedOut || elapsed >= 900 then "time"
  else if calls >= 100 then "tool_calls" else "none"

theorem independent_target (repair workflow : Bool) :
    needsBroker true repair workflow = false := by simp [needsBroker]

theorem repair_requires_broker (workflow broker healthy : Bool)
    (h : eligible (needsBroker false true workflow) broker healthy) :
    broker = true ∧ healthy = true := by simpa [needsBroker, eligible] using h

theorem workspace_requires_broker (repair broker healthy : Bool)
    (h : eligible (needsBroker false repair true) broker healthy) :
    broker = true ∧ healthy = true := by simpa [needsBroker, eligible] using h

theorem bounded (elapsed calls : Nat) (requested : Bool)
    (h : stop requested elapsed calls = false) :
    elapsed < 900 ∧ calls < 100 := by
  simp [stop, remaining] at h
  exact h.1

theorem clean_return (elapsed calls : Nat) (timedOut : Bool)
    (h : failure timedOut elapsed calls = "none") :
    timedOut = false ∧ remaining elapsed calls = true := by
  unfold failure at h
  split at h
  · contradiction
  · split at h
    · contradiction
    · simp_all [remaining]

theorem exhaustion_persists (t n dt dn : Nat) (h : remaining t n = false) :
    remaining (t + dt) (n + dn) = false := by
  simp [remaining] at *
  omega

/-- A block during a repair preserves the reservation for every key. -/
theorem blocked_reservation {nI nU nK : Nat} (w : World nI nU nK)
    (repair : Fin nU) (key : Fin nK) :
    (w.block repair .ordinary).holder key = w.holder key := by
  simp [World.block, World.setState, World.reactivate, World.setIntent]
  split <;> rfl

/-- Membership is sampled at planning and again at execution or retry. -/
def mayAct (active : List Nat) (subjects : List Nat) : Bool :=
  !subjects.any (fun job => active.contains job)

/-- Acquisition reserves the Job and maintenance keys and every key surrendered by waiting
    units. A running owner prevents the transaction from committing. -/
def keys {n : Nat} (job maintenance : Fin n) (held : List (Fin n)) := job :: maintenance :: held

theorem exclusive {nI nU nK : Nat} {w : World nI nU nK}
    (safe : w.HoldsOwnLocks) {repair other : Fin nU} {jobKey maintenance key : Fin nK}
    {held : List (Fin nK)} {active subjects : List Nat} {job : Nat}
    (live : job ∈ active) (affected : job ∈ subjects)
    (reserved : ∀ k ∈ keys jobKey maintenance held, w.holder k = some repair)
    (shared : key = jobKey ∨ key = maintenance ∨ key ∈ held)
    (distinct : other ≠ repair) (enforced : (w.unit other).enforced = true)
    (needs : w.needsKey other key = true) :
    mayAct active subjects = false ∧ (w.unit other).state ≠ .running := by
  constructor
  · simp [mayAct]
    exact ⟨job, affected, live⟩
  · exact World.reserved_exclusion safe (reserved key (by simpa [keys] using shared)) distinct enforced needs

end SyrusModel.BreakGlass
