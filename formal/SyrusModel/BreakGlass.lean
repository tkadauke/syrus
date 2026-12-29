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

/-!
## State tools

Model one transaction at the locked decision point. The input owners are
distinct Job IDs from subject lookup, Workflow, Runs, train and WorkUnit
membership. Missing, unstable, non-Job or self-repair targets map to no
owners. Authorization combines the running caller, Step, Workflow and unit
bindings, live Job lock and confirming admin. The separate confirmed bit
requires explicit permission for state mutations on this repair. These checks are conjunctive,
so the reason for rejection cannot change the direct effect set.

The ready bit combines well-formed arguments, AASM permission and successful
transition (including expected Job state), stale lock or retirement preflight,
cancellability, queued Run and active Workflow with successful routing, or
typed column validation and old-value equality, as applicable. Any failed
save, journal insert or transaction rollback also clears ready since none
of its writes commit. Events are the target model's registered AASM names.
We count direct journal entries only. Callback propagation and delivery of a
committed queue intent are separate from the admission decision.
-/
def stateTools : List String :=
  ["job_transition", "workflow_transition", "step_transition", "run_transition",
   "release_lock", "retire_work_unit", "cancel_stale_work", "reenqueue_work", "set_column"]

def jobEvents : List String :=
  ["retry_after_failure", "queue_reopened_retry", "mark_implemented", "mark_failed",
   "mark_no_change_needed", "force_fail", "approve", "unapprove", "start_landing",
   "defer_landing", "fail_landing", "close", "reopen"]

def columns : List String := ["branch_name", "pr_number"]

def permits (tool field : String) (events : List String) : Bool :=
  if tool == "set_column" then columns.contains field
  else if tool == "job_transition" then jobEvents.contains field
  else if ["workflow_transition", "step_transition", "run_transition"].contains tool then
    events.contains field
  else ["release_lock", "retire_work_unit", "cancel_stale_work", "reenqueue_work"].contains tool

def journal (job : Nat) (owners : List Nat) (authorized confirmed ready : Bool)
    (tool field : String) (events : List String) : List (String × String) :=
  if authorized && confirmed && owners == [job] && ready && stateTools.contains tool && permits tool field events then
    [(tool, field)]
  else []

theorem effects_within_allowed (job : Nat) (owners : List Nat) (authorized confirmed ready : Bool)
    (tool field : String) (events : List String)
    (h : journal job owners authorized confirmed ready tool field events ≠ []) :
    authorized = true ∧ confirmed = true ∧ owners = [job] ∧ ready = true ∧ tool ∈ stateTools ∧
    (tool = "set_column" → field ∈ columns) ∧
    (tool = "job_transition" → field ∈ jobEvents) ∧
    (tool ∈ ["workflow_transition", "step_transition", "run_transition"] → field ∈ events) ∧
    journal job owners authorized confirmed ready tool field events = [(tool, field)] := by
  unfold journal at *
  split <;> simp_all [permits]
  all_goals grind

end SyrusModel.BreakGlass
