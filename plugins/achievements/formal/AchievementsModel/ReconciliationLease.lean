/-!
# Historical reconciliation is fenced to one lease generation

This models the version marker used by `Achievements::Reconciliation` and the
definition loop in `Achievements::Historical::Reconciler`. A claim installs a
fresh worker identity; progress, renewal, release, and completion require that
identity, the running state, and an unexpired lease. The reconciler invokes
completion only after every catalog definition has been applied.

`completed_never_reverts` proves the completed marker is absorbing under every
operation. `only_holder_renews` and `only_holder_releases` prove a stale worker
cannot mutate the lease. `complete_requires_every_definition` and
`expired_pass_can_resume` prove the pass liveness contract for the modeled
two-definition catalog: from any non-completed state with an expired lease, a
worker can take over, replay both definitions idempotently, and complete.
`example_interrupted_pass_resumes` is a bounded witness of that takeover.

The model treats applying a definition twice as one applied bit. In Ruby, the
stronger claim that this cannot create duplicate awards depends specifically on
`Unlock.record!` idempotence, proved separately by `UnlockOnce`; the lease is not
the uniqueness mechanism.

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
  applied : Fin 2 → Bool

def init : State := ⟨.pending, none, 0, 0, fun _ => false⟩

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

def updateApplied (applied : Fin 2 → Bool) (definition : Fin 2) : Fin 2 → Bool :=
  fun candidate => if candidate = definition then true else applied candidate

def applyDefinition (s : State) (worker : Worker) (definition : Fin 2) : State :=
  if holds s worker then { s with applied := updateApplied s.applied definition } else s

def everyDefinitionApplied (s : State) : Bool := s.applied 0 && s.applied 1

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
  | applyDefinition (worker : Worker) (definition : Fin 2)
  | complete (worker : Worker)
  | tick (elapsed : Nat)

def step (s : State) : Op → State
  | .claim worker => claim s worker
  | .renew worker => renew s worker
  | .release worker => release s worker
  | .applyDefinition worker definition => applyDefinition s worker definition
  | .complete worker => finishPass s worker
  | .tick elapsed => { s with now := s.now + elapsed }

def run (s : State) (ops : List Op) : State := ops.foldl step s

theorem completed_never_reverts (s : State) (op : Op) (h : s.phase = .completed) :
    (step s op).phase = .completed := by
  cases op <;> simp [step, claim, renew, release, applyDefinition, complete, finishPass,
    holds, everyDefinitionApplied, h]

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

/-- Any worker can resume an interrupted pass after its lease expires. -/
theorem expired_pass_can_resume (s : State) (worker : Worker)
    (notCompleted : s.phase != .completed) (expired : s.expiresAt < s.now) :
    let result := run s [
      .claim worker, .applyDefinition worker 0,
      .applyDefinition worker 1, .complete worker
    ]
    result.phase = .completed ∧ everyDefinitionApplied result = true := by
  simp [run, step, claim, notCompleted, expired, applyDefinition, finishPass,
    complete, everyDefinitionApplied, holds, updateApplied]

/-- Witness over exactly seven operations; this is an example, not a schedule search. -/
theorem example_interrupted_pass_resumes :
    let result := run init [
      .claim .first, .applyDefinition .first 0, .tick 11,
      .claim .second, .applyDefinition .second 0,
      .applyDefinition .second 1, .complete .second
    ]
    result.phase = .completed ∧ everyDefinitionApplied result = true := by native_decide

def releaseBefore (s : State) : State :=
  { s with phase := .pending, holder := none, expiresAt := 0 }

/-- Counterexample over exactly six operations; this is not a schedule search. -/
theorem before_stale_release_reverts_completion :
    let completed := run init [
      .claim .first, .tick 11, .claim .second,
      .applyDefinition .second 0, .applyDefinition .second 1, .complete .second
    ]
    completed.phase = .completed ∧ (releaseBefore completed).phase = .pending := by native_decide

end ReconciliationLease
end AchievementsModel
