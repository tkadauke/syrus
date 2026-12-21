/-!
# Flux deploy ownership across crashes and later deploys

This models `Deploy::Flux` and the reverse-order `Deploy::ControlStack` cleanup.
Two revisions and their watchdogs may interleave for an arbitrarily long trace.
`claim` is the atomic patch that installs an ownership token and suspends Flux;
every later mutation has Kubernetes' JSON Patch `test` on that token. A newer
claim therefore fences the older deploy and its watchdog.
Normal resume revokes that token in the same patch that clears suspension, so
its own watchdog is fenced even if Job deletion races with the TTL.

The domain abstracts each guarded kubectl JSON Patch and a complete workload
rollout as atomic, successful events. API rejection other than a failed
ownership test, partial workload rollout, process-local bookkeeping, TTL
duration, and an operator's pre-existing suspension are outside it. `converge`
may occur only for the current owner, records the desired revision as live, and
adds it to the historically converged set. `claim` captures the last accepted
revision as its rollback checkpoint. A watchdog atomically restores that
checkpoint, resumes, and revokes ownership; it does not assume that asynchronous
Flux reconciliation already happened. `accept` and normal `resume` represent
their production call order after workload convergence, or after restoring the
known checkpoint; out-of-order direct calls are outside the domain.
`restore` represents ControlStack doing the same image restoration before its
later resume entry.

The proofs cover every list of events, not a bounded search:

* suspension always has a current owner and that owner's watchdog;
* after all deploy/watchdog actors have ended, Flux is resumed and desired
  names a revision that actually converged;
* a stale watchdog cannot change a newer owner's suspension.
-/

namespace SyrusModel
namespace FluxDeploy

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
      { s with desired := s.rollbackRevision, owner := none, watchdog := none, suspended := false }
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

theorem stale_watchdog_does_not_resume (s : State) (stale current : Actor)
    (different : stale ≠ current) (owned : s.owner = some current) :
    step s (.watchdog stale) = s := by
  have notOwned : s.owner ≠ some stale := by
    intro equality
    rw [owned] at equality
    exact different (Option.some.inj equality).symm
  simp [step, owns, notOwned]

/-- Before ownership fencing, a stale watchdog unconditionally resumed Flux. -/
def beforeWatchdog (s : State) : State :=
  { s with owner := none, watchdog := none, suspended := false }

theorem before_stale_watchdog_violates :
    let rolling : State :=
      { owner := some .second, watchdog := some .second, suspended := true,
        desired := .second }
    (beforeWatchdog rolling).suspended = false ∧ rolling.suspended = true := by
  decide

/-- Before rollback-on-watchdog, resuming could leave an unverified desired revision. -/
def beforeUnverifiedWatchdog (s : State) : State :=
  { s with owner := none, watchdog := none, suspended := false }

theorem before_watchdog_resume_leaves_unconverged_desired :
    let crashed : State :=
      { owner := some .first, watchdog := some .first, suspended := true,
        desired := .first }
    (beforeUnverifiedWatchdog crashed).suspended = false ∧
      (beforeUnverifiedWatchdog crashed).knownConverged.contains
        (beforeUnverifiedWatchdog crashed).desired = false := by
  decide

end FluxDeploy
end SyrusModel
