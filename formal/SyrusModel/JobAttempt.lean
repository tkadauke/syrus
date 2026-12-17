/-!
# Only the Job's current attempt decides its state

`Workflows::JobLifecyclePropagation#fail!` ignores a failed Workflow when a
newer Workflow is active on the Job; `#cancel!` did not, so cancelling an older
Workflow (for any non-superseding reason) marked a Job failed while a newer
Workflow was working on it. Job-scoped work cannot overlap (the WorkUnit lock,
`LockSafety`), but Epic-scoped Workflows that use the Job as their
representative can.

Workflows are numbered by creation order; `active w` means its WorkUnit is
active, `infra w` that it is an infrastructure Workflow
(`infrastructure_workflow?`, a Workflow that manages its own Job lifecycle,
such as a `visual_diff` child).

Current Ruby, modelled here:

* `newer_active_workflow?` rejects infrastructure Workflows: such a Workflow
  never propagates any end, so deferring to it would drop the outcome (F202).
  An active infrastructure Workflow therefore does not keep its Job out of
  `failed` (`infra_child_does_not_hold_job`); `worked` counts only Workflows
  that decide the Job's state.
* `cancel!` returns for an infrastructure Workflow and only fails a Job that
  is `running` (`cancel_fails_only_running`); `fail!` also fails a Job still
  `queued` (the never-started path starts it and then fails it). Other Job
  states and `fail!`'s further early returns (lifecycle-owning trigger kinds,
  implemented/approved/landing/closed, "no changes") are abstracted away.
-/

namespace SyrusModel
namespace JobAttempt

inductive J where | queued | running | failed deriving DecidableEq, Repr
inductive Outcome where | failed | cancelled deriving DecidableEq, Repr

structure S (n : Nat) where
  job : J
  active : Fin n → Bool
  infra : Fin n → Bool

variable {n : Nat}

/-- `newer_active_workflow?`: a newer active Workflow that is not an
    infrastructure Workflow. -/
def newerActive (s : S n) (w : Fin n) : Bool :=
  (List.finRange n).any fun v => w < v && s.active v && !s.infra v

/-- Whether the outcome's propagation moves a Job in state `j` to `failed`
    (`cancel!`: only from `running`; `fail!`: from `running`, or `queued` via
    the never-started path). -/
def failsJob : Outcome → J → Bool
  | .cancelled, .running => true
  | .failed, .running => true
  | .failed, .queued => true
  | _, _ => false

/-- Workflow `w` finishes with outcome `o`; `guarded o` says whether that
    outcome's propagation checks for a newer active attempt. -/
def finish (guarded : Outcome → Bool) (s : S n) (w : Fin n) (o : Outcome) : S n :=
  let s' : S n := { s with active := fun v => if v = w then false else s.active v }
  if guarded o && newerActive s' w then s'
  else if o == .cancelled && s.infra w then s'
  else if failsJob o s.job then { s' with job := .failed } else s'

def before : Outcome → Bool | .failed => true | .cancelled => false
def after : Outcome → Bool | _ => true

/-- A running Job some active Workflow that decides its state still works on. -/
def worked (s : S n) : Bool :=
  s.job = .running && (List.finRange n).any fun v => s.active v && !s.infra v

/-- Old: cancelling the older Workflow fails a Job the newer one is running. -/
theorem old_cancel_fails_worked_job :
    let s : S 2 := ⟨.running, fun _ => true, fun _ => false⟩
    worked s = true ∧ (finish before s 0 .cancelled).job = .failed ∧
      ((finish before s 0 .cancelled).active 1) = true := by decide

/-- Fixed: an older Workflow's terminal outcome never fails a Job that a newer
    Workflow is still working on, for any outcome. -/
theorem older_outcome_keeps_job (s : S n) (w : Fin n) (o : Outcome)
    (h : newerActive { s with active := fun v => if v = w then false else s.active v } w = true) :
    (finish after s w o).job = s.job := by
  simp only [finish, after, Bool.true_and, h, ite_true]

/-- Cancellation only ever fails a Job that was `running`. -/
theorem cancel_fails_only_running (g : Outcome → Bool) (s : S n) (w : Fin n)
    (h : (finish g s w .cancelled).job = .failed) : s.job = .running ∨ s.job = .failed := by
  unfold finish at h
  cases s with
  | mk job act inf =>
    cases job <;> simp_all [failsJob] <;> split at h <;> simp_all

/-- Deliberate (F202): a newer active infrastructure Workflow does not take
    over the outcome, so the older Workflow's failure fails the Job beside it. -/
theorem infra_child_does_not_hold_job :
    let s : S 2 := ⟨.running, fun _ => true, fun v => v == 1⟩
    (finish after s 0 .failed).job = .failed ∧ (finish after s 0 .failed).active 1 = true ∧
      worked (finish after s 0 .failed) = false := by decide

end JobAttempt
end SyrusModel
