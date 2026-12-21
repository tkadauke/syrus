/-!
# Main-health blocks on queued work always have a release path

`MainHealthChangedService.record_queued_work_unit_main_health_block!` and the
main-health branch of `StepDispatcher.start_workflow` place the same block.
Both placement paths enqueue `WorkflowPhaseAdmissionJob`.  A healthy signal
also calls `MainHealthChangedService.start_blocked_queued_workflows!` through
`recovered!`.  Closing the queued work makes the block irrelevant by making
the work inactive.

The model covers one queued Workflow with its WorkUnit, whether it is eligible
for a pre-run block, the current main-health gate, and every choice of release
trigger.  Queue delivery is represented by applying `.admission`; the theorem
therefore assumes the ordinary finite-delivery fairness of Solid Queue.  It
does not model queue loss, a worker that never runs again, or database failure.

`before_policy_mismatch_stays_blocked` retains the production counterexample:
the old health-change path placed a block while the policy gate was false and
scheduled no admission.  With no later health transition, that block had no
release trigger.

`before_stale_reason_filter_prevents_release` records the second unfixed
transition found by conformance: once health recovered, the presentation
filter hid the stale reason from the mutation guard, so dispatch could start a
Run without clearing the WorkUnit's block.
-/

namespace MainBranchHealthModel
namespace QueuedBlockRelease

inductive Trigger where
  | admission
  | recovery
  | abandonment
  deriving DecidableEq, Repr

structure In where
  queued : Bool
  hasRun : Bool
  gate : Bool
  trigger : Trigger
  deriving DecidableEq, Repr

structure State where
  active : Bool
  blocked : Bool
  wakeScheduled : Bool
  healthy : Bool
  deriving DecidableEq, Repr

def place (i : In) : State :=
  let eligible := i.queued && !i.hasRun && i.gate
  { active := true, blocked := eligible, wakeScheduled := eligible, healthy := false }

def release (trigger : Trigger) (s : State) : State :=
  match trigger with
  | .admission => { s with healthy := true, blocked := false, wakeScheduled := false }
  | .recovery => { s with healthy := true, blocked := false, wakeScheduled := false }
  | .abandonment => { s with active := false, blocked := false, wakeScheduled := false }

def released (s : State) : Bool := !s.active || !s.blocked

def bools : List Bool := [true, false]
def triggers : List Trigger := [.admission, .recovery, .abandonment]
def inputs : List In :=
  bools.flatMap fun queued => bools.flatMap fun hasRun => bools.flatMap fun gate =>
    triggers.map fun trigger => ⟨queued, hasRun, gate, trigger⟩

/-- Placement is exact: only queued, pre-run work held by the shared gate is
blocked, and every placed block has its own queued admission trigger. -/
theorem placement_is_exact :
    inputs.all (fun i =>
      let s := place i
      s.blocked == (i.queued && !i.hasRun && i.gate) &&
      (!s.blocked || s.wakeScheduled)) = true := by native_decide

/-- For every input and every release trigger, the resulting state is no
longer an active main-health block. -/
theorem every_placed_block_releases :
    inputs.all (fun i => released (release i.trigger (place i))) = true := by native_decide

/-- The old health-change placement ignored the policy gate and enqueued no
admission.  Under a non-blocking policy it could create a permanent block
without any event capable of revisiting it. -/
theorem before_policy_mismatch_stays_blocked :
    let old : State := ⟨true, true, false, false⟩
    old.blocked = true ∧ old.wakeScheduled = false := by decide

/-- The unfixed release checked the presentation-filtered reason. Healthy
main hid that reason, so the mutation was skipped and the block survived. -/
theorem before_stale_reason_filter_prevents_release :
    let placed : State := ⟨true, true, true, true⟩
    let presentationReportsReason := placed.blocked && !placed.healthy
    let after := if presentationReportsReason then release .admission placed else placed
    after.blocked = true := by decide

end QueuedBlockRelease
end MainBranchHealthModel
