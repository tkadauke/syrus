/-!
# Job state: a failed follow-up never regresses a Job with a PR

"Feedback and repair Workflows on an existing Job never regress its state."
This is `Workflows::JobLifecyclePropagation#fail!`, branch for branch, with
`job_has_pull_request?`, `no_changes_produced_failure?`,
`never_started_while_job_queued?`, `newer_active_workflow?` and
`Workflows::CiFailureNotReproduced.applies?`/`.call`.

`fail!` returns without touching the Job when the Workflow owns its Job's
lifecycle, or when a newer active state-deciding Workflow exists on the Job
(`newer_active_workflow?`: the failed attempt is no longer current).

A follow-up that is approval-blocking (`ci_failure`, `pr_comment`, ...) lifts
an implemented Job to `running` when it starts. When it fails, `fail!` decides
the Job's state. Before F87, a failure whose last Run produced no changes
closed the Job (`close_with_reason!("not_needed")`, behind `may_close?`),
unless the CI-not-reproduced diversion applied. That diversion only covers
`ci_failure` with no grader reporting `test_failed`. So a CI repair that gave
up without a diff after a grader had reproduced the failure closed a Job that
still had an open, unmerged PR. The `landed` dependency mode counts such a
closure as landed.

After the fix, the `not_needed` closure applies only to a Job without a PR.
`job_has_pull_request?` counts the Job's own PR, an external PR, and a
fork-review staging PR; the diversion (`CiFailureNotReproduced.applies?`)
counts only the first two (`ownPR`). A ci_failure no-diff failure on a Job
whose only PR is a fork-review PR therefore marks the Job failed instead of
returning it to review -- conservative, and unreachable in practice: fork
review PRs only ever spawn `pr_comment` follow-ups. `may_close?` holds from
every modelled state that reaches the closure, so it adds no branch here.

Over every Job state, own PR or not, fork-review PR or not, failure kind (no
changes or other), CI diversion applicability, lifecycle ownership and a
newer active Workflow:

- `pr_job_never_closed`: a Job with a PR is never closed by a failed Workflow;
- `pr_job_never_before_pr`: it never returns to a pre-PR state (queued,
  triaging, backlog);
- `no_pr_no_changes_still_closes`: a Job without a PR whose attempt produced
  nothing is still closed as `not_needed`, as intended;
- `superseded_attempt_leaves_job`: a failed attempt superseded by a newer
  active Workflow leaves the Job alone;
- the old rule closes a running Job with a PR (`before_violates`).
-/

namespace SyrusModel
namespace FollowUpFailure

inductive State where
  | queued
  | running
  | implemented
  | approved
  | landing
  | failed
  | closed
  | triaging
  | backlog
deriving DecidableEq, Repr

open State

def states : List State := [queued, running, implemented, approved, landing, failed, closed, triaging, backlog]

structure Input where
  state : State
  /-- `pr_number` or `external_pr_number` present. -/
  ownPR : Bool
  /-- `fork_review_pr_number` present. -/
  forkPR : Bool
  noChanges : Bool
  /-- `ci_failure` with no grader reporting `test_failed`; `applies?` also needs `ownPR`. -/
  ciCase : Bool
  ownsLifecycle : Bool
  /-- `newer_active_workflow?`. -/
  newerActive : Bool
deriving Repr

/-- `job_has_pull_request?`. -/
def Input.hasPR (i : Input) : Bool := i.ownPR || i.forkPR

/-- `CiFailureNotReproduced.applies?`. -/
def Input.ciDiversion (i : Input) : Bool := i.ciCase && i.ownPR

/-- `fail!` (and `CiFailureNotReproduced.call`); `fixed` adds the PR guard. -/
def fail (fixed : Bool) (i : Input) : State :=
  if i.ownsLifecycle then i.state
  else if i.newerActive then i.state
  else if i.noChanges && i.ciDiversion then
    (if i.state == landing || i.state == closed then i.state
     else if i.state == running then implemented else i.state)
  else if i.state == implemented || i.state == approved || i.state == landing || i.state == closed then i.state
  else if i.noChanges && (!fixed || !i.hasPR) then closed
  else
    -- start_running! if never started while queued, then mark_failed (from running only)
    let s := if i.state == queued then running else i.state
    if s == running then failed else s

def bools : List Bool := [false, true]

def inputs : List Input :=
  states.flatMap fun s => bools.flatMap fun pr => bools.flatMap fun nc => bools.flatMap fun ci =>
    bools.flatMap fun fork => bools.flatMap fun own => bools.map fun newer =>
      { state := s, ownPR := pr, forkPR := fork, noChanges := nc, ciCase := ci, ownsLifecycle := own,
        newerActive := newer }

def preIntake : State → Bool
  | queued | triaging | backlog => true
  | _ => false

def check : Bool :=
  inputs.all fun i =>
    let out := fail true i
    (!i.hasPR || i.state == closed || out != closed) &&
    (!i.hasPR || preIntake i.state || !preIntake out)

theorem pr_job_never_closed_and_never_before_pr : check = true := by native_decide

theorem no_pr_no_changes_still_closes :
    fail true { state := running, ownPR := false, forkPR := false, noChanges := true, ciCase := false,
                ownsLifecycle := false, newerActive := false } = closed := by
  native_decide

theorem superseded_attempt_leaves_job (fixed : Bool) (i : Input) (h : i.newerActive = true) :
    fail fixed i = i.state := by
  cases ho : i.ownsLifecycle <;> simp [fail, ho, h]

/-- A fork-review-only Job is not diverted (the diversion checks only the
    Job's own or external PR); it fails rather than closes. -/
theorem fork_review_only_not_diverted :
    fail true { state := running, ownPR := false, forkPR := true, noChanges := true, ciCase := true,
                ownsLifecycle := false, newerActive := false } = failed := by
  native_decide

theorem before_violates :
    fail false { state := running, ownPR := true, forkPR := false, noChanges := true, ciCase := false,
                 ownsLifecycle := false, newerActive := false } = closed := by
  native_decide

end FollowUpFailure
end SyrusModel
