import SyrusModel.RepairReuse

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
one `ciCovered` Boolean; it records metadata only when every required result
is a direct pass, carry-forward, canonical deduplication, or target-health
skip, and is not an alternate accepting path.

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

/-- Evidence already available before rung-zero adjudication. Dismissal is
decided only after the atomic override attempt, so it cannot make a partial
override set consumable. -/
def acceptedBeforeAdjudication : Evidence → Bool
  | .passed | .carriedForward | .deduplicated | .targetHealth | .overridden => true
  | _ => false

/-- `apply_outcome_overrides!` is called only when no infrastructure result
blocks the gate. It consumes each matching exact-evidence override then. -/
def applyOverrides (plan : List Evidence) : List Evidence × Nat :=
  if plan.all (fun e => acceptedBeforeAdjudication e || e == .overrideAvailable) then
    (plan.map fun e => if e == .overrideAvailable then .overridden else e,
     (plan.filter (· == .overrideAvailable)).length)
  else
    -- A previously consumed exact override is reusable only when this whole
    -- failed set is again applicable atomically. Otherwise it remains a red
    -- grader for this collect attempt.
    (plan.map fun e => if e == .overridden then .failed else e, 0)

/-- The fixed `ci_repair_target_fixed?`: coverage of the original CI failure
is metadata on an already clean plan and does not excuse a red, overridden, or
dismissed required grader. -/
def ciRepairTargetFixed (ciCovered : Bool) (plan : List Evidence) : Bool :=
  ciCovered && plan.all fun e =>
    e == .passed || e == .carriedForward || e == .deduplicated || e == .targetHealth

structure Verdict where
  passes : Bool
  writesManifest : Bool
  overridesConsumed : Nat
  deriving DecidableEq, Repr

def collect (_ciCovered : Bool) (input : List Evidence) : Verdict :=
  let (plan, consumed) := applyOverrides input
  let passes := plan.all accepted
  { passes := passes, writesManifest := passes, overridesConsumed := consumed }

theorem pass_only_on_evidence {ci : Bool} {input : List Evidence}
    (h : (collect ci input).passes = true) :
    ∀ e ∈ (applyOverrides input).1, accepted e = true := by
  intro e he
  exact List.all_eq_true.mp h e he

theorem manifest_iff_passes (ci : Bool) (input : List Evidence) :
    (collect ci input).writesManifest = (collect ci input).passes := by
  rfl

theorem override_consumed_only_when_gate_can_advance {input : List Evidence}
    (h : (collect false input).overridesConsumed > 0) :
    (applyOverrides input).1.all accepted = true := by
  by_cases canAdvance : input.all (fun e => acceptedBeforeAdjudication e || e == .overrideAvailable) = true
  · simp only [applyOverrides, canAdvance, ↓reduceIte]
    rw [List.all_eq_true]
    intro e he
    simp only [List.mem_map] at he
    obtain ⟨before, hbefore, rfl⟩ := he
    split
    · simp [accepted]
    · have good := List.all_eq_true.mp canAdvance before hbefore
      cases before <;> simp_all [accepted, acceptedBeforeAdjudication]
  · simp [collect, applyOverrides, canAdvance] at h

/-- The former alternate CI-advisory return accepted mapped CI coverage
without requiring the rest of the required plan to be evidence-backed. -/
def collectBeforeCiGuard (ciCovered : Bool) (input : List Evidence) : Verdict :=
  let (plan, consumed) := applyOverrides input
  let passes := plan.all accepted || ciCovered
  { passes := passes, writesManifest := plan.all accepted,
    overridesConsumed := consumed }

theorem before_ci_advisory_counterexample :
    let plan := [Evidence.passed, Evidence.infrastructureFailed]
    (collectBeforeCiGuard true plan).passes = true ∧
      plan.any (fun e => accepted e == false) = true := by
  decide

theorem fixed_ci_advisory_rejected :
    (collect true [.passed, .infrastructureFailed]).passes = false := by
  decide

/-- One position per required member in collector order. The old and fresh
    categories are observations after adjudication inputs have been gathered.
    A queued member contributes only its replacement Run's evidence once the
    barrier fires. Unselected members keep their original evidence. The job
    transaction, Run completion, and barrier scheduling are assumed here. -/
structure RerunEntry where
  member : RepairReuse.Member
  old : Evidence
  fresh : Evidence

def replacement (entry : RerunEntry) : Evidence :=
  match RepairReuse.reset entry.member with
  | none => entry.fresh
  | some _ => entry.old

theorem rerun_pass_only_on_evidence {ci : Bool} (batch : List RerunEntry)
    (ok : RepairReuse.accepts (batch.map (·.member)))
    (h : (collect ci (batch.map replacement)).passes = true) :
    (∀ e ∈ batch, e.member.sameSnapshot ∧
      (RepairReuse.red e.member.outcome → replacement e = e.fresh) ∧
      (¬ RepairReuse.red e.member.outcome → replacement e = e.old)) ∧
    ∀ result ∈ (applyOverrides (batch.map replacement)).1, accepted result = true := by
  refine ⟨?_, pass_only_on_evidence h⟩
  intro e he
  simp only [RepairReuse.accepts, Bool.and_eq_true] at ok
  have same := List.all_eq_true.mp ok.1 e.member (List.mem_map.mpr ⟨e, he, rfl⟩)
  refine ⟨same, ?_, ?_⟩
  · intro red
    simp [replacement, (RepairReuse.rerun_graders_never_carries_red_forward e.member).mpr red]
  · intro kept
    unfold replacement
    split
    · rename_i hreset
      exact False.elim (kept ((RepairReuse.rerun_graders_never_carries_red_forward e.member).mp hreset))
    · rfl

/-- One immutable required plan downstream of a review. A committed skip
or panel override makes the continuation runnable. Only collection writes
grader results. Dispatch must observe a successful collect before advancing.
Other steps, failed transactions and repeated requests stutter. -/
inductive GateEvent where
  | skip | panel | collectPlan | dispatch
  deriving DecidableEq

structure GateState where
  released : Bool := false
  result : Option Verdict := none
  advanced : Bool := false

def gateStep (input : List Evidence) (s : GateState) : GateEvent → GateState
  | .skip | .panel => { s with released := true }
  | .collectPlan =>
    if s.released && s.result.isNone then { s with result := some (collect false input) } else s
  | .dispatch =>
    if s.result.any (·.passes) then { s with advanced := true } else s

def GateState.safe (input : List Evidence) (s : GateState) : Prop :=
  (∀ v, s.result = some v → s.released = true ∧ v = collect false input) ∧
  (s.advanced = true → s.result = some (collect false input) ∧ (collect false input).passes = true)

theorem gate_preserves (input : List Evidence) (s : GateState) (e : GateEvent)
    (h : s.safe input) : (gateStep input s e).safe input := by
  cases e with
  | skip | panel => exact ⟨fun v hv => ⟨rfl, (h.1 v hv).2⟩, h.2⟩
  | collectPlan =>
    simp only [gateStep]
    split
    · rename_i guard
      simp at guard
      exact ⟨fun v hv => ⟨guard.1, (Option.some.inj hv).symm⟩, fun ha => ⟨rfl, (h.2 ha).2⟩⟩
    · exact h
  | dispatch =>
    simp only [gateStep]
    split
    · rename_i guard
      cases hr : s.result with
      | none => simp [hr] at guard
      | some v =>
        have eq := (h.1 v hr).2
        simp [hr, eq] at guard
        exact ⟨fun w hw => h.1 w (hr.trans hw), fun _ => ⟨congrArg some eq, guard⟩⟩
    · exact h

theorem review_schedule_safe (input : List Evidence) (events : List GateEvent)
    (s : GateState) (h : s.safe input) : (events.foldl (gateStep input) s).safe input := by
  induction events generalizing s with
  | nil => exact h
  | cons e rest ih => exact ih _ (gate_preserves input s e h)

theorem review_preserves_grader_gate (input : List Evidence) (events : List GateEvent) :
    let final := events.foldl (gateStep input) ({} : GateState)
    final.advanced = true ∨ (∃ v, final.result = some v ∧ v.overridesConsumed > 0) →
      final.released = true ∧ (applyOverrides input).1.all accepted = true := by
  have h := review_schedule_safe input events {} (by simp [GateState.safe])
  intro final action
  rcases action with advanced | ⟨v, result, consumed⟩
  · exact ⟨(h.1 _ (h.2 advanced).1).1, (h.2 advanced).2⟩
  · obtain ⟨released, rfl⟩ := h.1 v result
    exact ⟨released, override_consumed_only_when_gate_can_advance consumed⟩

end GraderCollectEvidence
end SyrusModel
