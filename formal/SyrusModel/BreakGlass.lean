/-!
# Break-glass placement and budget checkpoints

The decision starts after Enqueuer validates the request and selects a workflow.
Its validation, artifact writes, audit, manual chain construction, checkpoint
publication, summary, push and GitHub outcome verification are tracked for
drift because they carry the repair kind. Placement uses ordinary queues
and capacity. Assume one otherwise eligible worker, a reported gh result
and no repository-specific gh requirement. A GitHub grant requires gh on
agentic steps only. The broker exposes wrappers only for a granted repair
step. Process isolation and credential transport are outside the model.

Elapsed time is whole seconds since the recorded start (or initialization
when absent), since ceil(deadline - now) <= 0 exactly at expiry. Calls are
persisted plus newly reported tool_call events. We assume a nondecreasing
clock and count. The stop predicate describes one agent process poll. The
failure decision describes preflight and normal provider return, including
a provider timeout. Exceptions bypass return checking. Event delivery, polling
latency, termination, cleanup and external effects are outside these decisions.
-/
namespace SyrusModel.BreakGlass

def needsGh (agentic granted : Bool) := agentic && granted

def eligible (required gh healthy : Bool) := (!required || gh) && healthy

def brokerEnabled (repair granted : Bool) := repair && granted

def remaining (elapsed calls : Nat) : Bool := elapsed < 900 && calls < 100

def stop (requested : Bool) (elapsed calls : Nat) :=
  !remaining elapsed calls || requested

def failure (timedOut : Bool) (elapsed calls : Nat) : String :=
  if timedOut || elapsed >= 900 then "time"
  else if calls >= 100 then "tool_calls" else "none"

theorem authenticated_requires_gh (gh healthy : Bool)
    (h : eligible (needsGh true true) gh healthy) :
    gh = true ∧ healthy = true := by simpa [needsGh, eligible] using h

theorem ordinary_placement (agentic gh healthy : Bool) :
    eligible (needsGh agentic false) gh healthy = healthy := by simp [eligible, needsGh]

theorem broker_scoped (repair granted : Bool) (h : brokerEnabled repair granted) :
    repair = true ∧ granted = true := by simpa [brokerEnabled] using h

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
