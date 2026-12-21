/-!
# HelmRelease deploy ownership across overlapping deploys

This models `Deploy::HelmRelease` and reverse-order `Deploy::ControlStack`
cleanup. Two deploy revisions and their watchdogs may interleave for an
arbitrarily long trace. A claim installs one ownership token on the
HelmRelease and its deploy-owned image-tag ConfigMap; pin, restore, resume,
accept, and watchdog mutations proceed only while that token still owns the
resources. A later claim therefore fences an older deploy and watchdog.

The domain abstracts the final HelmRelease ownership-and-suspension patch and
each guarded Kubernetes JSON Patch as atomic events. Before that final patch,
production claims the ConfigMap and successfully installs the watchdog; a
failure or process death during either preparation step leaves the release
unsuspended. Rejection of a stale ownership test is represented by a no-op.
Asynchronous helm-controller reconciliation, TTL duration, and an operator's
pre-existing suspension are outside it. `converge` may occur
only for the current owner and records the desired tag as live and historically
converged. `accept` and normal `resume` represent their production ordering
after convergence; direct out-of-order calls are outside the domain. `restore`
represents ControlStack restoring the accepted checkpoint before its later
resume entry.

The proofs cover every finite list of events, not a bounded search:

* suspension always has a current owner and that owner's watchdog;
* after all deploy/watchdog actors end, the release is resumed and its desired
  tag names a revision that converged;
* a stale restore or watchdog cannot mutate a newer deploy.

The production recovery preparation spans separate Kubernetes calls, but both
complete before the atomic patch represented by `claim` can suspend the
release. Therefore failure or process death during preparation cannot create a
suspended state, while every successfully suspended state has its watchdog.
-/

namespace SyrusModel
namespace HelmReleaseDeploy

inductive Actor where
  | first
  | second
deriving DecidableEq, Repr

inductive Revision where
  | previous
  | first
  | second
deriving DecidableEq, Repr

def revision : Actor → Revision
  | .first => .first
  | .second => .second

structure State where
  owner : Option Actor := none
  watchdog : Option Actor := none
  suspended : Bool := false
  desired : Revision := .previous
  live : Revision := .previous
  accepted : Revision := .previous
  rollbackRevision : Revision := .previous
  knownConverged : List Revision := [ .previous ]
deriving DecidableEq, Repr

inductive Event where
  | claim (actor : Actor)
  | pin (actor : Actor)
  | converge (actor : Actor)
  | accept (actor : Actor)
  | restore (actor : Actor)
  | resume (actor : Actor)
  | watchdog (actor : Actor)
  | crash (actor : Actor)
deriving DecidableEq, Repr

def owns (s : State) (actor : Actor) : Bool := s.owner == some actor

def step (s : State) : Event → State
  | .claim actor =>
    { s with
      owner := some actor
      watchdog := some actor
      suspended := true
      rollbackRevision := s.accepted }
  | .pin actor => if owns s actor then { s with desired := revision actor } else s
  | .converge actor =>
    if owns s actor then
      { s with live := s.desired, knownConverged := s.desired :: s.knownConverged }
    else s
  | .accept actor =>
    if owns s actor && s.knownConverged.contains s.desired then
      { s with accepted := s.desired }
    else s
  | .restore actor => if owns s actor then { s with desired := s.rollbackRevision } else s
  | .resume actor =>
    if owns s actor && s.knownConverged.contains s.desired then
      { s with owner := none, watchdog := none, suspended := false }
    else s
  | .watchdog actor =>
    if owns s actor then
      { s with
        desired := s.rollbackRevision
        owner := none
        watchdog := none
        suspended := false }
    else s
  | .crash _ => s

def run (events : List Event) : State := events.foldl step {}

def Safe (s : State) : Prop :=
  (s.suspended = true → ∃ actor, s.owner = some actor ∧ s.watchdog = some actor) ∧
  (s.owner = none → s.suspended = false ∧ s.knownConverged.contains s.desired = true) ∧
  s.knownConverged.contains s.accepted = true ∧
  s.knownConverged.contains s.rollbackRevision = true

theorem safe_initial : Safe {} := by simp [Safe]

theorem step_safe (s : State) (event : Event) (h : Safe s) : Safe (step s event) := by
  cases event <;> simp_all [step, Safe, owns]
  all_goals split <;> simp_all

theorem fold_safe (events : List Event) (s : State) (h : Safe s) :
    Safe (events.foldl step s) := by
  induction events generalizing s with
  | nil => simpa
  | cons event rest ih =>
      simp only [List.foldl_cons]
      exact ih (step s event) (step_safe s event h)

theorem every_schedule_safe (events : List Event) : Safe (run events) :=
  fold_safe events {} safe_initial

theorem actors_ended_resumed_and_converged (events : List Event)
    (ended : (run events).owner = none) :
    (run events).suspended = false ∧
      (run events).knownConverged.contains (run events).desired = true :=
  (every_schedule_safe events).2.1 ended

theorem stale_restore_does_not_replace_newer_tag (s : State) (stale current : Actor)
    (different : stale ≠ current) (owned : s.owner = some current) :
    step s (.restore stale) = s := by
  have notOwned : s.owner ≠ some stale := by
    intro equality
    rw [owned] at equality
    exact different (Option.some.inj equality).symm
  simp [step, owns, notOwned]

def beforeRecoveryFirstClaim (s : State) (actor : Actor) : State :=
  { s with owner := some actor, suspended := true, rollbackRevision := s.accepted }

/-- Before recovery-first ordering, a crash after claiming could strand the release. -/
theorem before_recovery_first_crash_leaves_release_suspended :
    let claimed := beforeRecoveryFirstClaim {} .first
    claimed.suspended = true ∧ claimed.owner = some .first ∧ claimed.watchdog = none := by
  decide

def beforeRestore (s : State) (actor : Actor) : State :=
  { s with desired := revision actor }

def beforeResume (s : State) : State :=
  { s with owner := none, watchdog := none, suspended := false }

/-- Before ownership fencing, an older cleanup could restore its unconverged tag and resume. -/
theorem before_stale_restore_resumes_unconverged_tag :
    let newer : State :=
      { owner := some .second, watchdog := some .second, suspended := true,
        desired := .second }
    let restored := beforeRestore newer .first
    let resumed := beforeResume restored
    resumed.suspended = false ∧ resumed.knownConverged.contains resumed.desired = false := by
  decide

end HelmReleaseDeploy
end SyrusModel
