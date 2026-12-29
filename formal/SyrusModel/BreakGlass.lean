/-!
# Break-glass placement and budget checkpoints

The decision starts after Enqueuer validates the request and selects a workflow.
Its validation, artifact writes, audit, manual chain construction, checkpoint
publication, summary, push and GitHub outcome verification are tracked for
drift because they carry the repair kind. They cannot decide worker membership
or the budget at a checkpoint, so their side effects and failures are excluded.

`repair` is the dedicated step binding, including on retry. It requires the
gh smoke check. Prepare and independent grader steps have no such requirement.
The sampled candidates already satisfy standard placement, affinity, version
and queue constraints. `healthy` covers all other required checks. `ghPassed`
means no reported gh failure. Credential issuance is outside this model.

Broker authorization is a decision at the two request gates. Confirmation
means the repair kind and explicit artifact permit startup. We assume a
successful installation, trusted system binaries and clients, successful
smoke check, no stored CLI login, live grant, valid proxy credential and
a permitted request within the proxy's time and size bounds. The model
does not establish transport availability or filesystem isolation.
These additional checks can only deny access. Agent and provider membership
are observed separately at socket acceptance and proxy handling. We assume
accurate kernel peer, ancestry, start time and socket ownership observations
and a single live binding per tree. This decision does not prove OS identity,
process lifetime, cleanup or isolation across concurrent changes to bindings.

Elapsed time is whole seconds since the recorded start (or initialization
when absent), since ceil(deadline - now) <= 0 exactly at expiry. Calls are
persisted plus newly reported tool_call events. We assume a nondecreasing
clock and count. The stop predicate describes one agent process poll. The
failure decision describes preflight and normal provider return, including
a provider timeout. Exceptions bypass return checking. Event delivery, polling
latency, termination, cleanup and external effects are outside these decisions.
-/
namespace SyrusModel.BreakGlass

def eligible (repair ghPassed healthy : Bool) := (!repair || ghPassed) && healthy

def brokerAllowed (confirmed agentMember providerMember : Bool) :=
  confirmed && agentMember && providerMember

theorem sibling_denied (confirmed agentMember providerMember : Bool)
    (h : agentMember = false ∨ providerMember = false) :
    brokerAllowed confirmed agentMember providerMember = false := by
  rcases h with h | h <;> simp [brokerAllowed, h]

def remaining (elapsed calls : Nat) : Bool := elapsed < 900 && calls < 100

def stop (requested : Bool) (elapsed calls : Nat) :=
  !remaining elapsed calls || requested

def failure (timedOut : Bool) (elapsed calls : Nat) : String :=
  if timedOut || elapsed >= 900 then "time"
  else if calls >= 100 then "tool_calls" else "none"

theorem repair_requires_gh (ghPassed healthy : Bool)
    (h : eligible true ghPassed healthy) :
    ghPassed = true ∧ healthy = true := by simpa [eligible] using h

theorem independent_target (ghPassed healthy : Bool) :
    eligible false ghPassed healthy = healthy := by simp [eligible]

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
