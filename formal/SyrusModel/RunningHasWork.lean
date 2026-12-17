/-!
# DOC-44 job state: a running Job always has work behind it

"A Job is running or landing but no Workflow is working on it" must be
unreachable. Here is how a Workflow decides its Job's state:

- **Start.** `JobLifecyclePropagation.lifts_job_on_start?` moves the Job to
  `running` for every kind except landing and infrastructure ones (and
  non-approval-blocking follow-ups on an implemented Job).
- **End.** When the Workflow ends, someone must move the Job off `running`:
  - generic propagation (`fail!` / `cancel!`);
  - or, for a kind that owns its Job lifecycle, that definition's
    `after_fail` / `after_cancel` hook.

`TriggerKind` registry audit: three owning kinds still lift the Job on start.
They are `coding_handoff`, `local_mode_handoff` and `external_pr_ingest`.
Before F88 two of them could strand it:

- `CodingHandoff.after_fail` returned before failing the Job whenever Coding
  Mode was switched off;
- neither handoff had an `after_cancel`, and generic `cancel!` skips both.

For every category of kind that lifts the Job, each terminal outcome, and the
Coding Mode flag either way:

- `lifted_job_settles`: after the Workflow ends, the Job is no longer
  `running`, unless the end was a supersession (`superseded_cancellation?`)
  or a newer active Workflow that decides the Job's state exists
  (`newer_active_workflow?`, `JobAttempt.lean`); in both cases newer work owns
  the Job;
- the old hooks strand the Job (`before_strands`).

Generic `fail!` and `cancel!` (and so `external_pr_ingest`'s cancellation,
which goes through generic `cancel!`) return early when a newer active
Workflow exists (`newer`): the Job stays `running`, but that newer Workflow
is the work behind it (`newer_attempt_keeps_running`). The handoffs' hooks and
`external_pr_ingest`'s `after_fail` do not consult it: `fail!` returns for
lifecycle-owning kinds and `cancel!` returns for both handoffs before the
check.

Landing and infrastructure kinds never lift the Job, so they are outside this
property. Their own Job states are covered by the landing handlers.
-/

namespace SyrusModel
namespace RunningHasWork

/-- Kinds that lift the Job on start, by who settles it at the end. -/
inductive Owner where
  | generic -- JobLifecyclePropagation.fail!/cancel!
  | codingHandoff
  | localModeHandoff
  | externalPrIngest
deriving DecidableEq, Repr

inductive Outcome where
  | failed
  | cancelled (superseded : Bool)
deriving DecidableEq, Repr

/-- Job state after the Workflow ends: `true` = still running. `newer`: a
    newer active Workflow that decides the Job's state exists. -/
def stillRunning (fixed : Bool) (codingModeOn : Bool) (newer : Bool) : Owner → Outcome → Bool
  -- generic: fail! fails a running Job; cancel! fails it unless superseded;
  -- both return early for a newer active Workflow
  | .generic, .failed => newer
  | .generic, .cancelled sup => sup || newer
  -- external_pr_ingest: after_fail settles (implemented or failed); generic cancel! applies
  | .externalPrIngest, .failed => false
  | .externalPrIngest, .cancelled sup => sup || newer
  -- coding handoff
  | .codingHandoff, .failed => !fixed && !codingModeOn
  | .codingHandoff, .cancelled sup => if fixed then sup else true
  -- local-mode handoff
  | .localModeHandoff, .failed => false
  | .localModeHandoff, .cancelled sup => if fixed then sup else true

def owners : List Owner := [.generic, .codingHandoff, .localModeHandoff, .externalPrIngest]
def outcomes : List Outcome := [.failed, .cancelled false, .cancelled true]

def superseded : Outcome → Bool
  | .cancelled true => true
  | _ => false

def check : Bool :=
  owners.all fun o => outcomes.all fun out => [false, true].all fun flag =>
    [false, true].all fun newer =>
      !stillRunning true flag newer o out || superseded out || newer

theorem lifted_job_settles : check = true := by native_decide

/-- Without a supersession or a newer attempt, every lifting kind settles. -/
theorem lifted_job_settles_alone (flag : Bool) (o : Owner) (out : Outcome)
    (hs : superseded out = false) : stillRunning true flag false o out = false := by
  cases o <;> cases out <;> cases flag <;> simp_all [stillRunning, superseded] <;> split at hs <;> simp_all

/-- The newer-attempt early return leaves the Job `running`; the newer
    Workflow is the work behind it. -/
theorem newer_attempt_keeps_running :
    stillRunning true false true .generic .failed = true ∧
      stillRunning true false true .generic (.cancelled false) = true := by decide

theorem before_strands :
    stillRunning false false false .codingHandoff .failed &&
    stillRunning false true false .codingHandoff (.cancelled false) &&
    stillRunning false true false .localModeHandoff (.cancelled false) = true := by native_decide

end RunningHasWork
end SyrusModel
