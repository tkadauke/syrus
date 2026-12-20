/-!
# A successful grader collect is backed by evidence for every required grader

This models the pass/fail portion of `Steps::GraderCollect#call` and the four
helpers that can change its decision. Each required grader is represented by
the evidence category the Ruby has established by the time the collector
decides: a run passed; a previous pass was carried forward; an equivalent
canonical grader succeeded; target health skipped the run; an exact-evidence
override was applied; or rung-zero adjudication dismissed the failure.

The model abstracts logging, conclusion caching, timeout escalation, CI check
name matching, and the contents of the landing manifest. Those operations do
not add an accepting category. Infrastructure classification is retained as a
distinct non-evidence category because it gates override consumption. The CI
repair predicate includes the repaired-HEAD and check-mapping conditions in
one `ciCovered` Boolean; the fixed Ruby additionally requires every required
grader Step to have succeeded.

The theorems quantify over lists of any length. The conformance fixture uses
plans of at most two required graders and enumerates every evidence category,
the CI predicate, and override availability; its finite bound is only a Ruby
conformance domain, not the proof domain.
-/

namespace SyrusModel
namespace GraderCollectEvidence

inductive Evidence where
  | passed
  | carriedForward
  | deduplicated
  | targetHealth
  | overrideAvailable
  | overridden
  | dismissed
  | failed
  | infrastructureFailed
  deriving DecidableEq, Repr

def accepted : Evidence → Bool
  | .passed | .carriedForward | .deduplicated | .targetHealth | .overridden | .dismissed => true
  | _ => false

def infrastructureFailed : Evidence → Bool
  | .infrastructureFailed => true
  | _ => false

/-- `apply_outcome_overrides!` is called only when no infrastructure result
blocks the gate. It consumes each matching exact-evidence override then. -/
def applyOverrides (plan : List Evidence) : List Evidence × Nat :=
  if plan.all (fun e => accepted e || e == .overrideAvailable) then
    (plan.map fun e => if e == .overrideAvailable then .overridden else e,
     (plan.filter (· == .overrideAvailable)).length)
  else
    (plan, 0)

/-- The fixed `ci_repair_target_fixed?`: coverage of the original CI failure
does not excuse any red required grader. -/
def ciRepairTargetFixed (ciCovered : Bool) (plan : List Evidence) : Bool :=
  ciCovered && plan.all (· == .passed)

structure Verdict where
  passes : Bool
  writesManifest : Bool
  overridesConsumed : Nat
  deriving DecidableEq, Repr

def collect (ciCovered : Bool) (input : List Evidence) : Verdict :=
  let (plan, consumed) := applyOverrides input
  let passes := plan.all accepted || ciRepairTargetFixed ciCovered plan
  { passes := passes, writesManifest := passes, overridesConsumed := consumed }

theorem pass_only_on_evidence {ci : Bool} {input : List Evidence}
    (h : (collect ci input).passes = true) :
    ∀ e ∈ (applyOverrides input).1, accepted e = true := by
  intro e he
  simp only [collect, Bool.or_eq_true] at h
  rcases h with h | h
  · exact List.all_eq_true.mp h e he
  · simp only [ciRepairTargetFixed, Bool.and_eq_true, List.all_eq_true] at h
    have hp := h.2 e he
    have : e = .passed := by simpa using hp
    subst e
    rfl

theorem manifest_iff_passes (ci : Bool) (input : List Evidence) :
    (collect ci input).writesManifest = (collect ci input).passes := by
  rfl

theorem override_consumed_only_when_gate_can_advance {input : List Evidence}
    (h : (collect false input).overridesConsumed > 0) :
    (applyOverrides input).1.all accepted = true := by
  by_cases canAdvance : input.all (fun e => accepted e || e == .overrideAvailable) = true
  · simp only [applyOverrides, canAdvance, ↓reduceIte]
    rw [List.all_eq_true]
    intro e he
    simp only [List.mem_map] at he
    obtain ⟨before, hbefore, rfl⟩ := he
    split
    · simp [accepted]
    · have good := List.all_eq_true.mp canAdvance before hbefore
      cases before <;> simp_all [accepted]
  · simp [collect, applyOverrides, canAdvance] at h

/-- Before the required-all-green guard, mapped CI repair coverage could pass
with another required grader red and write a landing manifest. -/
theorem before_ci_advisory_counterexample :
    let plan := [Evidence.passed, Evidence.infrastructureFailed]
    let beforePasses := true -- old `ci_repair_target_fixed?` saw only mapped checks
    beforePasses = true ∧ plan.any (fun e => accepted e == false) = true := by
  decide

theorem fixed_ci_advisory_rejected :
    (collect true [.passed, .infrastructureFailed]).passes = false := by
  decide

end GraderCollectEvidence
end SyrusModel
