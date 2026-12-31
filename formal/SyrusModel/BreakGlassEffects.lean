namespace SyrusModel.BreakGlass

/-!
# State tools

BreakGlassCompletion proves restoration of the changed subject columns from
two locked reads. It assumes complete owner, intent and lock snapshots for
retirement and cancellation. Multiple saves within an event share one entry.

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
of its writes commit. Step and Run events use the AASM registry. Workflow
events have a closed list because arbitrary lifecycle propagation can write
outside the journal. Cancellation readiness includes the base hook, no pending
closures or feedback and no live processes. Unknown templates fail closed.
These checks share one bit because each refusal prevents the same write.
Active children are observed under the parent lock. The owner snapshot
refuses cancellation and retirement before orphan cleanup can be scheduled.
For direct Job, Step and Run events the operator marker survives until commit
or rollback. We assume Rails runs lifecycle guards on the marked instance.
We count direct journal entries only and exclude queue delivery.
-/
def stateTools : List String :=
  ["job_transition", "workflow_transition", "step_transition", "run_transition",
   "release_lock", "retire_work_unit", "cancel_stale_work", "reenqueue_work", "set_column"]

def jobEvents : List String :=
  ["retry_after_failure", "queue_reopened_retry", "mark_implemented", "mark_failed",
   "mark_no_change_needed", "force_fail", "approve", "unapprove", "start_landing",
   "defer_landing", "fail_landing", "close", "reopen"]

def workflowEvents : List String := ["cancel", "dismiss", "resume_for_execution_takeover"]

def columns : List String := ["branch_name", "pr_number"]

def permits (tool field : String) (events : List String) : Bool :=
  if tool == "set_column" then columns.contains field
  else if tool == "job_transition" then jobEvents.contains field
  else if tool == "workflow_transition" then workflowEvents.contains field
  else if ["step_transition", "run_transition"].contains tool then
    events.contains field
  else ["release_lock", "retire_work_unit", "cancel_stale_work", "reenqueue_work"].contains tool

def ownerSafe (tool field : String) (activeChildren : Bool) : Bool :=
  !(activeChildren && (tool == "retire_work_unit" || tool == "cancel_stale_work" ||
    (tool == "workflow_transition" && ["cancel", "dismiss"].contains field)))

def journal (job : Nat) (owners : List Nat) (authorized confirmed ready activeChildren : Bool)
    (tool field : String) (events : List String) : List (String × String) :=
  if authorized && confirmed && owners == [job] && ready && ownerSafe tool field activeChildren && stateTools.contains tool && permits tool field events then
    [(tool, field)]
  else []

theorem effects_within_allowed (job : Nat) (owners : List Nat) (authorized confirmed ready activeChildren : Bool)
    (tool field : String) (events : List String)
    (h : journal job owners authorized confirmed ready activeChildren tool field events ≠ []) :
    authorized = true ∧ confirmed = true ∧ owners = [job] ∧ ready = true ∧
    ownerSafe tool field activeChildren = true ∧ tool ∈ stateTools ∧
    (tool = "set_column" → field ∈ columns) ∧
    (tool = "job_transition" → field ∈ jobEvents) ∧
    (tool = "workflow_transition" → field ∈ workflowEvents) ∧
    (tool ∈ ["step_transition", "run_transition"] → field ∈ events) ∧
    journal job owners authorized confirmed ready activeChildren tool field events = [(tool, field)] := by
  unfold journal at *
  split <;> simp_all [permits]
  all_goals grind

end SyrusModel.BreakGlass
