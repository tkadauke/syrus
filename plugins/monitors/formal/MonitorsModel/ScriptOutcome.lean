/-!
# How a script ends

A script step or assertion (`runner/lib/script/`) ends in exactly one typed
outcome, decided by `scriptOutcome` from facts the supervising runner process
observed, never from the script's own text (DOC-49 4.3): the deadline ran out,
a `ctx.expect` failed, the function threw, a `ctx.http` call failed in a typed
way, or the sandbox process ended without saying how.

Proved here:

* a script that does none of those passes (`quiet_passes`), and only such a
  script passes (`passes_only_when_quiet`), so a script is never passed over a
  failure the runner saw;
* the deadline wins over everything (`deadline_wins`), a failed expectation
  beats a throw (`expectation_beats_throw`), and a plain throw is a
  `script_error` (`plain_throw_is_script_error`);
* a throw that follows a typed `ctx.http` failure keeps that typed outcome
  (`host_failure_kept`), and a failure the script caught is not blamed on it
  (`caught_host_failure_ignored`);
* the outcome of a script is never `skipped` (`never_skipped`), so a script
  step cannot hide behind the outcome reserved for steps that did not run.
-/

namespace MonitorsModel
namespace ScriptOutcome

/-- `Monitors::Outcomes` names. -/
inductive Outcome where
  | passed | assertionFailed | timeout | unreachable | authFailed | scriptError | setupFailed | skipped
  deriving DecidableEq, Repr

/-- `Outcomes::REGISTRY[name].failing?`. -/
def isFailing : Outcome → Bool
  | .passed => false
  | .skipped => false
  | _ => true

/-- What the runner observed about one script. `hostFailure` is the typed
failure it raised for a `ctx.http` call, if any. -/
structure Termination where
  deadlineExceeded : Bool
  expectationFailed : Bool
  thrown : Bool
  hostFailure : Option Outcome
  exited : Bool

/-- A host failure is always a failing outcome (`ctx.http` raises
`unreachable`, `timeout`, `setup_failed` or `auth_failed`). -/
def Termination.wellFormed (t : Termination) : Prop :=
  ∀ o, t.hostFailure = some o → isFailing o = true

/-- `scriptOutcome` (runner/lib/script/outcome.mjs). -/
def scriptOutcome (t : Termination) : Outcome :=
  if t.deadlineExceeded then .timeout
  else if t.expectationFailed then .assertionFailed
  else if t.thrown then (match t.hostFailure with
    | some o => o
    | none => .scriptError)
  else if t.exited then .scriptError
  else .passed

/-- The script saw none of the failing events. -/
def Termination.quiet (t : Termination) : Prop :=
  t.deadlineExceeded = false ∧ t.expectationFailed = false ∧ t.thrown = false ∧ t.exited = false

theorem quiet_passes (t : Termination) (h : t.quiet) : scriptOutcome t = .passed := by
  obtain ⟨h1, h2, h3, h4⟩ := h
  simp [scriptOutcome, h1, h2, h3, h4]

theorem passes_only_when_quiet (t : Termination) (hw : t.wellFormed) (h : scriptOutcome t = .passed) :
    t.quiet := by
  unfold Termination.quiet
  unfold scriptOutcome at h
  by_cases h1 : t.deadlineExceeded = true
  · simp [h1] at h
  by_cases h2 : t.expectationFailed = true
  · simp [h1, h2] at h
  by_cases h3 : t.thrown = true
  · simp only [h1, h2, h3, ite_true, Bool.false_eq_true, ite_false] at h
    cases hf : t.hostFailure with
    | none => simp [hf] at h
    | some o =>
      have := hw o hf
      simp [hf] at h
      subst h
      simp [isFailing] at this
  by_cases h4 : t.exited = true
  · simp [h1, h2, h3, h4] at h
  simp at h1 h2 h3 h4
  exact ⟨h1, h2, h3, h4⟩

theorem deadline_wins (t : Termination) (h : t.deadlineExceeded = true) : scriptOutcome t = .timeout := by
  simp [scriptOutcome, h]

theorem expectation_beats_throw (t : Termination) (hd : t.deadlineExceeded = false) (h : t.expectationFailed = true) :
    scriptOutcome t = .assertionFailed := by
  simp [scriptOutcome, hd, h]

theorem plain_throw_is_script_error (t : Termination) (hd : t.deadlineExceeded = false)
    (he : t.expectationFailed = false) (ht : t.thrown = true) (hf : t.hostFailure = none) :
    scriptOutcome t = .scriptError := by
  simp [scriptOutcome, hd, he, ht, hf]

theorem host_failure_kept (t : Termination) (o : Outcome) (hd : t.deadlineExceeded = false)
    (he : t.expectationFailed = false) (ht : t.thrown = true) (hf : t.hostFailure = some o) :
    scriptOutcome t = o := by
  simp [scriptOutcome, hd, he, ht, hf]

theorem caught_host_failure_ignored (t : Termination) (o : Outcome) (hd : t.deadlineExceeded = false)
    (he : t.expectationFailed = false) (ht : t.thrown = false) (hx : t.exited = false)
    (_hf : t.hostFailure = some o) : scriptOutcome t = .passed := by
  simp [scriptOutcome, hd, he, ht, hx]

theorem never_skipped (t : Termination) (hw : t.wellFormed) : scriptOutcome t ≠ .skipped := by
  unfold scriptOutcome
  split
  · simp
  split
  · simp
  split
  · cases hf : t.hostFailure with
    | none => simp
    | some o =>
      have := hw o hf
      intro h
      subst h
      simp [isFailing] at this
  split <;> simp

end ScriptOutcome
end MonitorsModel
