/-!
# Main-repair preflight evidence is non-vacuous and HEAD-bound

This models the collector's verdict, its nonblank unanimous source-revision
guard, its bounded infrastructure retry, and the repair workflow's successful
completion hook. The finite fixture domain uses at most two graders; the proofs
quantify over lists of any length and natural retry counts.
-/

namespace MainBranchHealthModel
namespace PreflightVerdict

inductive Status where | succeeded | testFailed | infrastructureFailed | skipped
  deriving DecidableEq, Repr

structure Grader where
  required : Bool
  status : Status
  attempt : Nat
  deriving DecidableEq, Repr

inductive Collect where | pass | repair | retry | inconclusive
  deriving DecidableEq, Repr

inductive Completion where | healthy | inconclusive | unchanged
  deriving DecidableEq, Repr

def retryBudget : Nat := 2

def required (graders : List Grader) := graders.filter (·.required)

def hasRequired (graders : List Grader) : Bool := graders.any (·.required)
def allRequiredPassed (graders : List Grader) : Bool :=
  graders.all fun g => !g.required || g.status == .succeeded

def collect (graders : List Grader) (sourceEvidenceComplete : Bool) : Collect :=
  let req := required graders
  if hasRequired graders then
    if allRequiredPassed graders then
      if sourceEvidenceComplete then .pass else .inconclusive
    else if req.any (fun g => g.status == .infrastructureFailed && g.attempt < retryBudget) then .retry
    else if req.any (·.status == .testFailed) then .repair
    else .inconclusive
  else .repair

def afterSuccess (verdict : Collect) (evidenceHead currentHead : Bool) : Completion :=
  if verdict == .inconclusive then .inconclusive
  else if verdict == .pass && evidenceHead && currentHead then .healthy
  else .unchanged

theorem collect_pass_iff (graders : List Grader) (sourceEvidenceComplete : Bool) :
    collect graders sourceEvidenceComplete = .pass ↔
      hasRequired graders = true ∧ allRequiredPassed graders = true ∧
      sourceEvidenceComplete = true := by
  cases hRequired : hasRequired graders <;>
    cases hPassed : allRequiredPassed graders <;>
    cases hEvidence : sourceEvidenceComplete
  all_goals simp [collect, hRequired, hPassed]
  all_goals
    split
    · decide
    · split <;> decide

theorem after_healthy_iff (verdict : Collect) (evidenceCurrent : Bool) :
    afterSuccess verdict evidenceCurrent evidenceCurrent = .healthy ↔
      verdict = .pass ∧ evidenceCurrent = true := by
  cases verdict <;> cases evidenceCurrent <;> decide

/-- A healthy declaration has nonempty required evidence, every required
grader passed with complete source-revision evidence, and that revision equals
the current revision. -/
theorem healthy_only_from_current_complete_evidence
    (graders : List Grader) (sourceEvidenceComplete evidenceCurrent : Bool) :
    afterSuccess (collect graders sourceEvidenceComplete) evidenceCurrent evidenceCurrent = .healthy →
      hasRequired graders = true ∧ allRequiredPassed graders = true ∧
      sourceEvidenceComplete = true ∧ evidenceCurrent = true := by
  rw [after_healthy_iff, collect_pass_iff]
  intro h
  exact ⟨h.1.1, h.1.2.1, h.1.2.2, h.2⟩

/-- Infrastructure failures retry only below the policy budget. -/
theorem exhausted_infrastructure_never_passes (attempt : Nat) (h : retryBudget ≤ attempt) :
    collect [⟨true, .infrastructureFailed, attempt⟩] true = .inconclusive := by
  have exhausted : ¬attempt < retryBudget := Nat.not_lt.mpr h
  simp [collect, required, hasRequired, allRequiredPassed, exhausted]

/-- Counterexample retained for the unfixed vacuous collector. -/
def collectBefore (graders : List Grader) : Collect :=
  if (required graders).all (·.status == .succeeded) then .pass else .repair

theorem before_optional_only_passed :
    collectBefore [⟨false, .skipped, 0⟩] = .pass := by decide

/-- Counterexample retained for the unfixed completion hook. -/
def afterSuccessBefore (verdict : Collect) : Completion :=
  if verdict == .pass then .healthy else .unchanged

theorem before_stale_head_was_healthy : afterSuccessBefore .pass = .healthy := by decide

end PreflightVerdict
end MainBranchHealthModel
