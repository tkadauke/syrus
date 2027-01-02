import SyrusModel.BreakGlassCompletion
import SyrusModel.BreakGlassEffects
import SyrusModel.BreakGlassFence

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

/-- A reviewed PR retry must still name the selected branch at reservation.
    The source pin conveys no additional worker or GitHub permissions. -/
def reviewedSourceAllowed (reviewed currentPR sameBranch : Bool) :=
  !reviewed || (currentPR && sameBranch)

theorem changed_branch_refused (currentPR : Bool) :
    reviewedSourceAllowed true currentPR false = false := by simp [reviewedSourceAllowed]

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

end SyrusModel.BreakGlass
