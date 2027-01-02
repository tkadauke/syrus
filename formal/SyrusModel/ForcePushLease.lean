/-!
# Access control Phase 3: a force push never overwrites an unobserved remote update

Design goal: "Force-with-lease cannot overwrite an unobserved remote update."

Every Syrus force push names the remote by URL and uses one of three lease
forms. Their git semantics are pinned against real git by
`spec/lib/git_force_with_lease_semantics_spec.rb`:

* `explicit sha` (`refs/heads/b:<sha>`): accepted only while the remote
  branch is exactly `sha`;
* `absent` (`refs/heads/b:`): accepted only while the branch does not exist;
* `bare` against a URL: no remote-tracking ref to compare with, so git
  accepts only while the branch does not exist ("stale info" otherwise).

The SHA in `explicit` is always one Syrus observed (`ls-remote`, or the
branch tip right after fetching, before any agent ran):
`Steps::ForcePush#publication_lease` (the recorded SHA or the rebase's
`pre_sha`; with neither, it re-reads the remote with `ls-remote` and leases on
that live SHA, or on `absent` when there is no branch), `AutoRebase`,
`Steps::StackForcePush` (`pre_sha` from `StackAgentRebase`),
`Steps::PrOpen`, `Steps::ExternalPrMerge`, `BranchDivergenceRecovery`.

The merge-train integration push (`Steps::MergeTrainStep#
integration_push_lease_args`, used by both `MergeTrainBuild` and
`MergeTrainLand`) reads the remote tip with `ls-remote`. A head the train
recorded or Syrus published, or one `BranchTruth` proves this push contains,
gets an `explicit` lease; any other head fails the step (rebuild required).
When the branch is absent, or `ls-remote` itself fails, it passes *no* lease
argument at all: a plain, non-force push (`Push.plain`). git accepts that only
when it creates the branch or fast-forwards it.

Proved: an accepted leased push replaced exactly the state Syrus observed
(`accepted_replaces_observed`), so any update made after the observation
makes it fail (`unobserved_update_rejects`). A plain push can be accepted over
a remote state Syrus never observed (`plain_accepts_unobserved`), so the
equality guarantee does not extend to it; what holds instead is that it never
discards remote work -- it is accepted only when the branch is absent or its
tip is contained in the pushed commit (`plain_never_discards`,
`integration_push_never_discards`). No bug: the plain push is a deliberate
fallback (the branch is Syrus's alone, and a non-force push cannot lose
commits).
-/

namespace SyrusModel
namespace ForcePushLease

/-- A reviewed workspace push names the object independently of the
    remote lease. HEAD may move after the worker checks it. -/
def workspaceSource (reviewed : Option Nat) (head : Nat) := reviewed.getD head

theorem reviewed_source_stable (sha before after : Nat) :
    workspaceSource (some sha) before = workspaceSource (some sha) after := by rfl

/-- The remote branch: `none` when it does not exist. -/
abbrev Remote := Option Nat

inductive Lease where
  | explicit (sha : Nat)
  | absent
  | bare
  deriving DecidableEq, Repr

/-- What the lease form expects the remote to be. -/
def Lease.expects : Lease → Remote
  | .explicit sha => some sha
  | .absent => none
  | .bare => none

/-- git's decision (pinned by the boundary spec). -/
def accepts (l : Lease) (remote : Remote) : Bool := remote == l.expects

theorem accepted_replaces_observed (l : Lease) (remote : Remote) (h : accepts l remote = true) :
    remote = l.expects := by
  simpa [accepts] using h

/-- Syrus observed `observed` and built the lease from it; someone else then
    changed the remote. The push is refused. -/
theorem unobserved_update_rejects (observed current : Remote) (h : current ≠ observed) :
    accepts (match observed with | some s => .explicit s | none => .absent) current = false := by
  cases observed with
  | none =>
    cases current with
    | none => exact absurd rfl h
    | some c => rfl
  | some s => simp_all [accepts, Lease.expects]

/-- The bare form never overwrites an existing branch. -/
theorem bare_never_overwrites (sha : Nat) : accepts .bare (some sha) = false := rfl

/-! ## Arbitrary writer/pusher schedules -/

/-- A remote writer may move the ref between observation and any push. -/
inductive Event where
  | remoteUpdate (sha : Remote)
  | leasedPush (sha : Nat)
  deriving DecidableEq, Repr

structure ScheduleState where
  observed : Remote
  remote : Remote
  overwroteUnobserved : Bool := false
  deriving DecidableEq, Repr

/-- One interleaving step. A successful leased push records a violation only
    when it replaced a value other than the observation named by its lease. -/
def scheduleStep (s : ScheduleState) : Event → ScheduleState
  | .remoteUpdate sha => { s with remote := sha }
  | .leasedPush sha =>
      if accepts (match s.observed with | some old => .explicit old | none => .absent) s.remote then
        { s with remote := some sha, overwroteUnobserved := s.overwroteUnobserved || s.remote != s.observed }
      else s

def runSchedule (s : ScheduleState) (events : List Event) : ScheduleState :=
  events.foldl scheduleStep s

theorem schedule_step_preserves_safety (s : ScheduleState) (event : Event)
    (h : s.overwroteUnobserved = false) : (scheduleStep s event).overwroteUnobserved = false := by
  cases event with
  | remoteUpdate sha => simpa [scheduleStep] using h
  | leasedPush sha =>
    let lease := match s.observed with | some old => Lease.explicit old | none => Lease.absent
    by_cases accepted : accepts lease s.remote = true
    · have same : s.remote = s.observed := by
        have expected := accepted_replaces_observed lease s.remote accepted
        cases hobs : s.observed <;> simp_all [lease, Lease.expects]
      have acceptedObserved :
          accepts (match s.observed with | some old => .explicit old | none => .absent) s.observed = true := by
        simpa [lease, same] using accepted
      simp [scheduleStep, acceptedObserved, h, same]
    · simp [scheduleStep, accepted, h, lease]

theorem run_schedule_preserves_safety (events : List Event) (s : ScheduleState)
    (h : s.overwroteUnobserved = false) : (runSchedule s events).overwroteUnobserved = false := by
  induction events generalizing s with
  | nil => exact h
  | cons event rest ih =>
    apply ih
    exact schedule_step_preserves_safety s event h

/-- For every finite interleaving of remote writers and leased pushes, no
    accepted push overwrites a value it did not observe. The schedule is
    unbounded; refs and commit identities range over all `Nat` values. -/
theorem every_schedule_safe (events : List Event) (observed : Remote) :
    (runSchedule { observed := observed, remote := observed } events).overwroteUnobserved = false := by
  exact run_schedule_preserves_safety events _ rfl

/-! ## Unsafe historical strategies -/

/-- Bare `--force` accepts regardless of the remote value. -/
def acceptsForce (_remote : Remote) : Bool := true

/-- Counterexample retained for the old bare-force integration publication. -/
theorem before_bare_force_overwrites_unobserved :
    acceptsForce (some 2) = true ∧ (some 2 : Remote) ≠ some 1 := by decide

/-- Counterexample retained for an API read followed by an unconditional
    force update: the remote may move after the read and before the write. -/
theorem before_read_then_force_overwrites_unobserved :
    let observed : Remote := some 1
    let current : Remote := some 2
    acceptsForce current = true ∧ current ≠ observed := by decide

/-! ## Pushes without a lease argument -/

inductive Push where
  | lease (l : Lease)
  /-- No `--force-with-lease` argument: a plain, non-force `git push`. -/
  | plain
  deriving DecidableEq, Repr

/-- git's decision. `contained`: the remote tip is an ancestor of (or equal to)
    the pushed commit, i.e. the push is a fast-forward. -/
def acceptsPush (p : Push) (remote : Remote) (contained : Bool) : Bool :=
  match p with
  | .lease l => accepts l remote
  | .plain => remote.isNone || contained

/-- A plain push never discards remote work. -/
theorem plain_never_discards (remote : Remote) (contained : Bool)
    (h : acceptsPush .plain remote contained = true) : remote = none ∨ contained = true := by
  cases remote <;> simp_all [acceptsPush]

/-- A plain push is accepted over an update Syrus never observed (here: it
    observed no branch, someone then created one the push fast-forwards). -/
theorem plain_accepts_unobserved :
    acceptsPush .plain (some 5) true = true ∧ (some 5 : Remote) ≠ none := by decide

/-- What `remote_integration_branch_sha` returned: `none` when `ls-remote`
    failed, `some r` the observed remote. -/
abbrev LsRemote := Option Remote

/-- `MergeTrainStep#integration_push_lease_args`. `none`: the step fails
    (`merge_train_rebuild_required`). `known`: the observed head is the train's,
    published by Syrus, or contained in this publication. -/
def integrationPush (ls : LsRemote) (known : Bool) : Option Push :=
  match ls with
  | none => some .plain
  | some none => some .plain
  | some (some sha) => if known then some (.lease (.explicit sha)) else none

/-- Whatever the integration push does, an accepted push either replaced
    exactly the observed head, or lost nothing on the remote. -/
theorem integration_push_never_discards (ls : LsRemote) (known : Bool) (p : Push)
    (hp : integrationPush ls known = some p) (current : Remote) (contained : Bool)
    (h : acceptsPush p current contained = true) :
    (∃ sha, ls = some (some sha) ∧ current = some sha) ∨ current = none ∨ contained = true := by
  cases ls with
  | none =>
    simp [integrationPush] at hp; subst hp
    rcases plain_never_discards current contained h with h1 | h1
    · exact Or.inr (Or.inl h1)
    · exact Or.inr (Or.inr h1)
  | some r =>
    cases r with
    | none =>
      simp [integrationPush] at hp; subst hp
      rcases plain_never_discards current contained h with h1 | h1
      · exact Or.inr (Or.inl h1)
      · exact Or.inr (Or.inr h1)
    | some sha =>
      cases known <;> simp [integrationPush] at hp
      subst hp
      left; exact ⟨sha, rfl, by simpa [acceptsPush, accepts, Lease.expects] using h⟩

/-- An unknown remote head is never overwritten: the step fails instead. -/
theorem integration_unknown_head_refused (sha : Nat) :
    integrationPush (some (some sha)) false = none := rfl

end ForcePushLease
end SyrusModel
