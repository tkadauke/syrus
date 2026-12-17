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
