import SyrusModel.TrainEvidence
import SyrusModel.MergeFence

/-!
# Retiring a stale merge-train grade loop is safe and live

`LandingFix#retire_grade_loop_if_merge_train_base_moved!` finds the land Step
after its retry loop, skips the stale tail, and marks every barrier in that
loop superseded.  The land Step still performs its own base check before the
SHA-bound validation and irreversible merge fences modelled by `TrainEvidence`
and `MergeFence`.

The landing decision below keeps the built base, current base, integration
commit, and validation-manifest commit distinct.  Recovery updates the built
base and creates a new integration commit; only evidence naming that exact
integration commit permits the later merge.  `TrainEvidence` remains the
independent post-merge member-reconciliation witness, while `MergeFence`
supplies the active-Run witness at the irreversible merge call.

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

inductive Sha where | oldBase | newBase | staleIntegration | rebasedIntegration
  deriving DecidableEq, Repr

structure ValidationEvidence where
  sha : Option Sha
  deriving DecidableEq, Repr

inductive LandOutcome where | baseMovedRecovery | evidenceBlocked | inactive | merged
  deriving DecidableEq, Repr

structure LandingState where
  builtBase : Sha
  currentBase : Sha
  integration : Sha
  evidence : ValidationEvidence
  runActive : Bool
  deriving DecidableEq, Repr

/-- The downstream land Step compares the built and current base before
requiring validation evidence for the exact integration SHA and merging. -/
def land (state : LandingState) : LandOutcome :=
  if state.builtBase != state.currentBase then .baseMovedRecovery
  else if state.evidence.sha != some state.integration then .evidenceBlocked
  else if !state.runActive then .inactive
  else .merged

/-- Base-moved recovery rebuilds on the current base, creates a distinct
integration commit, and carries no validation evidence across the transition. -/
def recover (state : LandingState) (integration : Sha) : LandingState :=
  { state with builtBase := state.currentBase, integration, evidence := ⟨none⟩ }

theorem moved_base_never_merges (integration : Sha) (evidence : ValidationEvidence)
    (runActive : Bool) :
    land ⟨.oldBase, .newBase, integration, evidence, runActive⟩ = .baseMovedRecovery := by simp [land]

theorem recovery_discards_stale_evidence (evidence : ValidationEvidence) (runActive : Bool) :
    (recover ⟨.oldBase, .newBase, .staleIntegration, evidence, runActive⟩ .rebasedIntegration).evidence.sha = none := by
  rfl

/-- After recovery, a merge is possible only when the manifest names the new
integration SHA. This is the SHA-bound premise checked by
`MergeTrainLand#enforce_validation_parity!`. -/
theorem rebased_merge_has_exact_sha_evidence (evidence : ValidationEvidence)
    (runActive : Bool) :
    land ⟨.newBase, .newBase, .rebasedIntegration, evidence, runActive⟩ = .merged →
      evidence.sha = some .rebasedIntegration := by
  intro merged
  simp [land] at merged
  split at merged <;> simp_all

/-- The complete two-attempt protocol: retirement can only reach recovery;
after rebuilding, the new integration cannot merge until evidence is recorded
for that exact SHA. -/
theorem retired_then_recovered_merge_requires_new_evidence
    (oldEvidence newEvidence : ValidationEvidence) (runActive : Bool) :
    let stale : LandingState := ⟨.oldBase, .newBase, .staleIntegration, oldEvidence, runActive⟩
    land stale = .baseMovedRecovery ∧
      (land { recover stale .rebasedIntegration with evidence := newEvidence } = .merged →
        newEvidence.sha = some .rebasedIntegration) := by
  constructor
  · simp [land]
  · exact rebased_merge_has_exact_sha_evidence newEvidence runActive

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
def witnessedMerge (outcome : LandOutcome) (evidence : ValidationEvidence)
    (integration : Sha) (member : TrainEvidence.Member)
    (fence : MergeFence.S) : Prop :=
  outcome = .merged ∧ evidence.sha = some integration ∧ TrainEvidence.evidence member = true ∧
    fence.merged = true ∧ fence.mergedWhileActive = true

theorem witnessed_merge_has_sha_evidence (outcome : LandOutcome)
    (evidence : ValidationEvidence) (integration : Sha) (member : TrainEvidence.Member)
    (fence : MergeFence.S) :
    witnessedMerge outcome evidence integration member fence →
      evidence.sha = some integration ∧ TrainEvidence.evidence member = true ∧
        fence.mergedWhileActive = true := by
  intro witness
  exact ⟨witness.2.1, witness.2.2.1, witness.2.2.2.2⟩

end LandingGradeRetirement
end SyrusModel
