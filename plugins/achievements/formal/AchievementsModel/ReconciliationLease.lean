/-!
# Historical reconciliation is fenced to one lease generation

This models the version marker used by `Achievements::Reconciliation` and the
definition loop in `Achievements::Historical::Reconciler`. The catalog is an
arbitrary finite list. A claim installs a fresh worker identity; progress,
renewal, release, and completion require that identity, the running state, and
an unexpired lease. `applyCatalog` abstracts one lease-valid execution of the
Ruby `definitions.each` loop: it marks every catalog member applied, including
members already checkpointed by an interrupted pass, before completion.

`completed_never_reverts_schedule` proves completion is absorbing under every
finite interleaving. `only_holder_renews` and `only_holder_releases` prove a
stale worker cannot mutate the lease. `complete_requires_every_definition`
proves completion is unavailable until the arbitrary catalog is covered.
`expired_pass_resumes` proves conditional liveness: from any non-completed
state with an expired lease, a worker that is fairly scheduled for one complete
lease-valid reconciler call claims, applies the whole finite catalog, and
completes. The fairness/lease-window premise is necessary: no implementation
can guarantee progress if the worker is never scheduled or continually loses
its lease. Foreign workers may interleave, but the fencing theorems make their
renewal and release attempts no-ops while they do not hold the lease.

The model treats applying a definition twice as one applied bit. In Ruby, the
stronger claim that this cannot create duplicate awards depends specifically on
`Unlock.record!` idempotence, proved separately by `UnlockOnce`; the lease is
not the uniqueness mechanism.

`before_stale_release_reverts_completion` retains the pre-fix behavior as a
named counterexample: release was an unconditional update through worker A's
stale Active Record instance after worker B took over and completed.
-/

namespace AchievementsModel
namespace ReconciliationLease

inductive Phase where | pending | running | completed deriving DecidableEq, Repr
inductive Worker where | first | second deriving DecidableEq, Repr

structure State where
  phase : Phase
  holder : Option Worker
  now : Nat
  expiresAt : Nat
  catalog : List Nat
  applied : Nat → Bool

def init (catalog : List Nat) : State :=
  ⟨.pending, none, 0, 0, catalog, fun _ => false⟩

def holds (s : State) (worker : Worker) : Bool :=
  s.phase == .running && s.holder == some worker && s.now ≤ s.expiresAt

def claim (s : State) (worker : Worker) : State :=
  if s.phase != .completed && (s.holder.isNone || s.expiresAt < s.now) then
    { s with phase := .running, holder := some worker, expiresAt := s.now + 10 }
  else s

def renew (s : State) (worker : Worker) : State :=
  if holds s worker then { s with expiresAt := s.now + 10 } else s

def release (s : State) (worker : Worker) : State :=
  if holds s worker then { s with phase := .pending, holder := none, expiresAt := 0 } else s

def updateApplied (applied : Nat → Bool) (definition : Nat) : Nat → Bool :=
  fun candidate => candidate == definition || applied candidate

def applyDefinition (s : State) (worker : Worker) (definition : Nat) : State :=
  if holds s worker then { s with applied := updateApplied s.applied definition } else s

def everyDefinitionApplied (s : State) : Bool := s.catalog.all s.applied

/-- The finite Ruby registry loop, provided the caller retains its lease. -/
def applyCatalog (s : State) (worker : Worker) : State :=
  if holds s worker then
    { s with applied := fun definition => definition ∈ s.catalog || s.applied definition }
  else s

def complete (s : State) (worker : Worker) : State :=
  if holds s worker then
    { s with phase := .completed, holder := none, expiresAt := 0 }
  else s

def finishPass (s : State) (worker : Worker) : State :=
  if everyDefinitionApplied s then complete s worker else s

inductive Op where
  | claim (worker : Worker)
  | renew (worker : Worker)
  | release (worker : Worker)
  | applyDefinition (worker : Worker) (definition : Nat)
  | applyCatalog (worker : Worker)
  | complete (worker : Worker)
  | tick (elapsed : Nat)

def step (s : State) : Op → State
  | .claim worker => claim s worker
  | .renew worker => renew s worker
  | .release worker => release s worker
  | .applyDefinition worker definition => applyDefinition s worker definition
  | .applyCatalog worker => applyCatalog s worker
  | .complete worker => finishPass s worker
  | .tick elapsed => { s with now := s.now + elapsed }

def run (s : State) (ops : List Op) : State := ops.foldl step s

theorem completed_never_reverts (s : State) (op : Op) (h : s.phase = .completed) :
    (step s op).phase = .completed := by
  cases op <;> simp [step, claim, renew, release, applyDefinition, applyCatalog,
    complete, finishPass, holds, everyDefinitionApplied, h]

/-- Every finite operation schedule preserves a completed marker. -/
theorem completed_never_reverts_schedule (ops : List Op) (s : State)
    (h : s.phase = .completed) : (run s ops).phase = .completed := by
  induction ops generalizing s with
  | nil => exact h
  | cons op rest ih =>
      apply ih
      exact completed_never_reverts s op h

theorem only_holder_renews (s : State) (worker : Worker) (h : holds s worker = false) :
    renew s worker = s := by simp [renew, h]

theorem only_holder_releases (s : State) (worker : Worker) (h : holds s worker = false) :
    release s worker = s := by simp [release, h]

theorem complete_requires_every_definition (s : State) (worker : Worker)
    (h : (finishPass s worker).phase = .completed) (hn : s.phase ≠ .completed) :
    everyDefinitionApplied s = true := by
  cases ha : everyDefinitionApplied s with
  | false =>
      have same : finishPass s worker = s := by simp [finishPass, ha]
      rw [same] at h
      exact (hn h).elim
  | true => rfl

/-- Conditional liveness for every finite catalog: assuming a worker is fairly
scheduled for one complete call before its renewed lease expires, an expired
pass is reclaimed, every catalog member is applied, and the marker completes. -/
theorem expired_pass_resumes (s : State) (worker : Worker)
    (notCompleted : s.phase != .completed) (expired : s.expiresAt < s.now) :
    let result := run s [.claim worker, .applyCatalog worker, .complete worker]
    result.phase = .completed ∧ everyDefinitionApplied result = true := by
  have covered : ∀ definition, definition ∈ s.catalog →
      definition ∈ s.catalog ∨ s.applied definition = true := by
    intro definition member
    exact Or.inl member
  simp [run, step, claim, notCompleted, expired, applyCatalog, finishPass,
    complete, everyDefinitionApplied, holds]
  split <;> simp_all

def releaseBefore (s : State) : State :=
  { s with phase := .pending, holder := none, expiresAt := 0 }

/-- Counterexample over exactly six operations and a two-member catalog; this
is not a schedule search. -/
theorem before_stale_release_reverts_completion :
    let completed := run (init [0, 1]) [
      .claim .first, .tick 11, .claim .second,
      .applyDefinition .second 0, .applyDefinition .second 1, .complete .second
    ]
    completed.phase = .completed ∧ (releaseBefore completed).phase = .pending := by native_decide

end ReconciliationLease
end AchievementsModel
