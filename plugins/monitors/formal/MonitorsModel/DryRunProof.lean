/-!
# A monitor definition is activated only after all enabled steps ran

`DryRunProof.call` accepts a candidate only when target and definition digest
match, the run passed inside the proof window, and every enabled main or
teardown step has a non-skipped result. `RuleService#create_monitor` and
`#apply_update` require that proof for new definitions; `#set_step_enabled`
requires it when enabling and deliberately does not when disabling.

The old enable path set `proof_required` to false. `old_enable_counterexample`
keeps the resulting bug executable: a disabled step with no executed result
could become current. The fixed transition and proof predicate establish
`no_enabled_step_goes_live_without_execution` for arbitrary step sets.
-/

namespace MonitorsModel
namespace DryRunProof

structure Candidate where
  sameTarget : Bool
  sameDefinition : Bool
  passed : Bool
  recent : Bool
  enabled : List Bool
  executed : List Bool
  deriving DecidableEq, Repr

/-- Every enabled step has a corresponding non-skipped result. A missing
result (the executed list is shorter) is false. -/
def covered : List Bool → List Bool → Bool
  | [], _ => true
  | true :: enabled, execution :: executed => execution && covered enabled executed
  | false :: enabled, _ :: executed => covered enabled executed
  | _ :: _, [] => false

/-- `DryRunProof.call` for one candidate dry run. Database lookup supplies a
list of these and accepts when any candidate proves the definition. -/
def proves (c : Candidate) : Bool :=
  c.sameTarget && c.sameDefinition && c.passed && c.recent && covered c.enabled c.executed

/-- The pre-fix `set_step_enabled(enabled: true)` path bypassed proof. -/
def oldEnable (_candidate : Candidate) : Bool := true

/-- The fixed path makes an enabled definition current only with proof. -/
def fixedEnable (candidate : Candidate) : Bool := proves candidate

/-- Named regression witness: the old path activates an enabled, unexecuted
step even though its candidate run is not proof. -/
theorem old_enable_counterexample :
    let candidate : Candidate := ⟨true, true, true, true, [true], [false]⟩
    oldEnable candidate = true ∧ proves candidate = false := by decide

theorem covered_enabled_was_executed
    (enabled executed : List Bool) (i : Nat)
    (hcovered : covered enabled executed = true)
    (henabled : enabled[i]? = some true) : executed[i]? = some true := by
  induction enabled generalizing executed i with
  | nil => simp at henabled
  | cons head tail ih =>
    cases executed with
    | nil => simp [covered] at hcovered
    | cons ran rest =>
      cases i with
      | zero =>
        simp at henabled
        subst head
        simp [covered] at hcovered
        simp [hcovered.1]
      | succ n =>
        simp at henabled
        cases head <;> simp [covered] at hcovered
        · exact ih rest n hcovered henabled
        · exact ih rest n hcovered.2 henabled

/-- No enabled step becomes live unless the matching, recent passing dry run
recorded that step as executed. -/
theorem no_enabled_step_goes_live_without_execution
    (candidate : Candidate) (i : Nat)
    (hlive : fixedEnable candidate = true)
    (henabled : candidate.enabled[i]? = some true) :
    candidate.executed[i]? = some true := by
  simp [fixedEnable, proves] at hlive
  exact covered_enabled_was_executed candidate.enabled candidate.executed i hlive.2 henabled

end DryRunProof
end MonitorsModel
