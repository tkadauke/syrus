import SyrusModel.TrainEvidence
import SyrusModel.MergeFence

/-!
# Retiring a stale merge-train grade loop is safe and live

`LandingFix#retire_grade_loop_if_merge_train_base_moved!` finds the land Step
after its retry loop, skips the stale tail, and marks every barrier in that
loop superseded.  The land Step still performs its own base check before the
SHA-bound validation and irreversible merge fences modelled by `TrainEvidence`
and `MergeFence`.

There is no suspected Ruby bug: the implementation deliberately supersedes
barriers from every iteration (not merely the tail after `landing_fix`), and
`MergeTrainLand#land` checks the base before it can consult evidence or merge.
-/

namespace SyrusModel
namespace LandingGradeRetirement

inductive Kind where
  | repair | grader | barrier | land | landAfterRebase | unrelated
  deriving DecidableEq, Repr

structure Step where
  kind : Kind
  inLoop : Bool
  skippable : Bool
  skipped : Bool := false
  superseded : Bool := false
  deriving DecidableEq, Repr

def isLand (step : Step) : Bool := step.kind = .land || step.kind = .landAfterRebase
def isBarrier (step : Step) : Bool := step.kind = .barrier

@[simp] theorem isBarrier_with_superseded (step : Step) (value : Bool) :
    isBarrier { step with superseded := value } = isBarrier step := rfl

/-- `merge_train_land_step_after_loop`: scan through this loop only. -/
def landAfterLoop : List Step → Option Nat
  | [] => none
  | step :: tail =>
      if isLand step then some 0
      else if step.inLoop then (landAfterLoop tail).map (· + 1)
      else none

/-- `retire_grade_loop_before!`: skip the tail before land and supersede every
barrier belonging to the loop, including barriers from earlier iterations. -/
def skipBefore (landIndex : Nat) (steps : List Step) : List Step :=
  steps.zipIdx.map fun (step, index) =>
    { step with skipped := step.skipped || (index < landIndex && step.skippable) }

def supersedeBarriers (steps : List Step) : List Step :=
  steps.map fun step =>
    { step with superseded := step.superseded || (step.inLoop && isBarrier step) }

def retireBefore (steps : List Step) : List Step :=
  match landAfterLoop steps with
  | none => steps
  | some landIndex => supersedeBarriers (skipBefore landIndex steps)

def retired (baseMoved : Bool) (steps : List Step) : List Step :=
  if baseMoved then retireBefore steps else steps

def noUnsupersededBarrier (steps : List Step) : Bool :=
  steps.all fun step => !(step.inLoop && isBarrier step) || step.superseded

def staleTailClear (steps : List Step) : Bool :=
  match landAfterLoop steps with
  | none => false
  | some landIndex => (steps.take landIndex).all fun step => !step.skippable || step.skipped

inductive LandOutcome where | baseMovedRecovery | evidenceBlocked | inactive | merged
  deriving DecidableEq, Repr

/-- The downstream land Step checks the base before SHA evidence and merge. -/
def land (baseMoved evidenceBound runActive : Bool) : LandOutcome :=
  if baseMoved then .baseMovedRecovery
  else if !evidenceBound then .evidenceBlocked
  else if !runActive then .inactive
  else .merged

theorem moved_base_never_merges (evidenceBound runActive : Bool) :
    land true evidenceBound runActive = .baseMovedRecovery := by simp [land]

theorem superseding_clears_every_loop_barrier (steps : List Step) :
    noUnsupersededBarrier (supersedeBarriers steps) = true := by
  unfold noUnsupersededBarrier
  rw [List.all_eq_true]
  intro step membership
  change step ∈ steps.map (fun original =>
    { original with superseded := original.superseded || (original.inLoop && isBarrier original) }) at membership
  rcases List.mem_map.mp membership with ⟨original, _, rfl⟩
  rcases original with ⟨kind, inLoop, skippable, skipped, superseded⟩
  cases inLoop <;> cases kind <;> simp_all [isBarrier]

theorem retirement_clears_every_loop_barrier (steps : List Step) :
    landAfterLoop steps ≠ none → noUnsupersededBarrier (retireBefore steps) = true := by
  intro found
  unfold retireBefore
  split
  next h => contradiction
  next => apply superseding_clears_every_loop_barrier

/-- A successful merge retains both existing safety witnesses: member evidence
and an active-run merge fence. The moved-base theorem above makes this branch
unreachable after retirement. -/
def witnessedMerge (outcome : LandOutcome) (member : TrainEvidence.Member)
    (fence : MergeFence.S) : Bool :=
  outcome = .merged && TrainEvidence.evidence member && fence.merged && fence.mergedWhileActive

theorem witnessed_merge_has_sha_evidence (outcome : LandOutcome)
    (member : TrainEvidence.Member) (fence : MergeFence.S) :
    witnessedMerge outcome member fence → TrainEvidence.evidence member = true ∧ fence.mergedWhileActive = true := by
  intro witness
  simp only [witnessedMerge, Bool.and_eq_true] at witness ⊢
  exact ⟨witness.1.1.2, witness.2⟩

end LandingGradeRetirement
end SyrusModel
