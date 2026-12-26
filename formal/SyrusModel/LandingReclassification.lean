/-!
# A repair-owned failure reclassification re-drives landing under the locks

`FailureReclassification#reevaluate_landing!` rewrites the Job's stored
`landing_failure_code` from the reclassified Problem and, when the old code had
paused the owner's landing queue and the new one does not, clears that pause.
It takes the owner's row lock and then the Job's (the lock order), reads its
guards inside both, and writes the Job and the owner in that one critical
section. So `reclassify` is one atomic event, and a concurrent landing writer
is a separate atomic event interleaved before or after it:

* `landingStart` -- the Job is claimed for landing again (`landing?` becomes true);
* `landingFailure c` -- a landing attempt fails with stored code `c`, which
  pauses the owner's landing when `c` is a pausing code (`LandingFailureHandler`);
* `otherFailure` -- a second Job of the same owner fails with a pausing code
  (its code is stored, then the owner is paused);
* `otherCleared` -- that second Job's pausing code is cleared (a retry); the
  owner's pause stays until an operator resumes the queue.

The owner's pause is shared, so the reclassified Job's old code only justifies
clearing it when no other Job of the owner holds a pausing code
(`releases_pause?`, read inside the owner lock). `otherPausing` is that fact.

Codes are abstracted to their landing effect: `pausing`
(`infrastructure_blocker`), `deferring` (`transient_blocker`), or `other`
(an attributable failure). The guards mirror the Ruby: nothing
happens when no code is stored, the Job is landing, or the new code equals the
stored one. Operator resume of the queue, the `defer_landing` state change and
the mapping from a Problem to a code are outside the model.
-/

namespace SyrusModel
namespace LandingReclassification

inductive Code where
  | pausing | deferring | other
  deriving DecidableEq, Repr

structure State where
  code : Option Code
  landing : Bool
  paused : Bool
  otherPausing : Bool
  deriving DecidableEq, Repr

inductive Action where
  | reclassify (new : Code)
  | landingStart
  | landingFailure (c : Code)
  | otherFailure
  | otherCleared
  deriving DecidableEq, Repr

/-- The pause a reclassification clears: the old code paused, the new one does
not, and no other Job of the owner holds a pausing code. -/
def releases (old new : Code) (other : Bool) : Bool :=
  decide (old = Code.pausing) && decide (new ≠ Code.pausing) && !other

/-- `FailureReclassification#reevaluate_landing!`, as one locked critical section. -/
def reclassify (s : State) (new : Code) : State :=
  match s.code with
  | none => s
  | some old =>
      if s.landing = true then s
      else if old = new then s
      else { s with code := some new, paused := if releases old new s.otherPausing && s.paused then false else s.paused }

def step (s : State) : Action → State
  | .reclassify new => reclassify s new
  | .landingStart => { s with landing := true }
  | .landingFailure c =>
      { s with code := some c, landing := false, paused := s.paused || decide (c = Code.pausing) }
  | .otherFailure => { s with otherPausing := true, paused := true }
  | .otherCleared => { s with otherPausing := false }

def run (s : State) : List Action → State
  | [] => s
  | a :: rest => run (step s a) rest

/-- A Job that is landing is never rewritten, whatever the repair read earlier. -/
theorem reclassify_landing_untouched (s : State) (new : Code) (h : s.landing = true) :
    reclassify s new = s := by
  unfold reclassify
  cases hc : s.code <;> simp [h]

/-- Reclassification never creates a pause. -/
theorem reclassify_no_new_pause (s : State) (new : Code) (h : (reclassify s new).paused = true) :
    s.paused = true := by
  unfold reclassify at h
  cases hc : s.code with
  | none => simpa [hc] using h
  | some old =>
      by_cases hl : s.landing = true
      · simpa [hc, hl] using h
      · by_cases ho : old = new
        · simpa [hc, hl, ho] using h
        · cases hp : s.paused <;> simp_all

/-- A pause is cleared only when the code now stored replaced a pausing code with
a non-pausing one: the pause the old verdict caused. -/
theorem reclassify_release_sound (s : State) (new : Code)
    (hp : s.paused = true) (hr : (reclassify s new).paused = false) :
    s.code = some Code.pausing ∧ new ≠ Code.pausing ∧ s.otherPausing = false ∧
      (reclassify s new).code = some new := by
  unfold reclassify at hr ⊢
  cases hc : s.code with
  | none => simp [hc, hp] at hr
  | some old =>
      by_cases hl : s.landing = true
      · simp [hc, hl, hp] at hr
      · by_cases ho : old = new
        · simp [hc, hl, ho, hp] at hr
        · cases old <;> cases new <;> cases hq : s.otherPausing <;> simp_all [releases]

/-- A second identical reclassification changes nothing. -/
theorem reclassify_idempotent (s : State) (new : Code) :
    reclassify (reclassify s new) new = reclassify s new := by
  unfold reclassify
  cases hc : s.code with
  | none => simp [hc]
  | some old =>
      by_cases hl : s.landing = true
      · simp [hc, hl]
      · by_cases ho : old = new
        · simp [hc, hl, ho]
        · simp [hl, ho]

/-- One interleaved event never clears a pause except through a reclassification
that replaced a pausing code while no other Job of the owner held one, and never
sets one except through a failing landing attempt (this Job's or another's) with
a pausing code. -/
theorem step_pause_attributable (s : State) (a : Action) :
    ((step s a).paused = true → s.paused = true ∨ a = .landingFailure Code.pausing ∨ a = .otherFailure) ∧
    (s.paused = true → (step s a).paused = false →
      ∃ new, a = .reclassify new ∧ s.code = some Code.pausing ∧ new ≠ Code.pausing ∧
        s.otherPausing = false) := by
  cases a with
  | reclassify new =>
      refine ⟨fun h => Or.inl (reclassify_no_new_pause s new h), fun hp hr => ?_⟩
      have := reclassify_release_sound s new hp hr
      exact ⟨new, rfl, this.1, this.2.1, this.2.2.1⟩
  | landingStart => simp [step]
  | landingFailure c =>
      constructor
      · intro h
        cases c <;> simp_all [step]
      · intro hp hr
        simp [step, hp] at hr
  | otherFailure => simp [step]
  | otherCleared => simp [step]

/-- A reclassification never clears the pause while another Job of the owner
holds a pausing code, whatever this Job's old and new codes are. -/
theorem reclassify_keeps_other_pause (s : State) (new : Code)
    (ho : s.otherPausing = true) (hp : s.paused = true) : (reclassify s new).paused = true := by
  cases h : (reclassify s new).paused with
  | true => rfl
  | false =>
      have := reclassify_release_sound s new hp h
      simp [ho] at this

/-- Over any schedule of interleaved events, a pause present at the end that was
absent at the start came from a failing landing attempt with a pausing code. -/
theorem run_pause_origin (s : State) (schedule : List Action) (hp : s.paused = false)
    (h : (run s schedule).paused = true) :
    Action.landingFailure Code.pausing ∈ schedule ∨ Action.otherFailure ∈ schedule := by
  induction schedule generalizing s with
  | nil => simp [run, hp] at h
  | cons a rest ih =>
      by_cases hs : (step s a).paused = true
      · rcases (step_pause_attributable s a).1 hs with h1 | h1 | h1
        · simp [hp] at h1
        · simp [h1]
        · simp [h1]
      · have hs' : (step s a).paused = false := by simpa using hs
        rcases ih (step s a) hs' h with h2 | h2
        · exact Or.inl (List.mem_cons_of_mem _ h2)
        · exact Or.inr (List.mem_cons_of_mem _ h2)


/-! ### The deferred landing a reclassification withdraws

A deferred landing is an `approved` Job that kept its approval so the landing
queue launches it again. `withdraw_deferral!` (inside the same locked section as
the code rewrite, so on the same Job state the code guards read) fails it back
to `implemented` with its approval cleared -- what `LandingFailureHandler`
does for a non-deferring verdict -- when the old code deferred and the new one
does not. -/

inductive JobState where
  | approved | implemented | landing
  deriving DecidableEq, Repr

/-- `FailureReclassification#withdraw_deferral!`. -/
def withdrawDeferral (st : JobState) (oldDefers newDefers : Bool) : JobState :=
  if st = JobState.approved ∧ oldDefers = true ∧ newDefers = false then JobState.implemented else st

/-- A Job the queue can launch from (`eligible_for_landing_dispatch?`). -/
def dispatchable (st : JobState) : Bool := decide (st = JobState.approved)

theorem withdraw_makes_undispatchable (oldDefers : Bool) (h : oldDefers = true) :
    dispatchable (withdrawDeferral JobState.approved oldDefers false) = false := by
  simp [withdrawDeferral, dispatchable, h]

theorem withdraw_keeps_retryable (st : JobState) (old : Bool) :
    withdrawDeferral st old true = st := by
  simp [withdrawDeferral]

theorem withdraw_landing_untouched (old new : Bool) :
    withdrawDeferral JobState.landing old new = JobState.landing := by
  simp [withdrawDeferral]

/-- A reclassification never approves a Job. -/
theorem withdraw_never_approves (st : JobState) (old new : Bool)
    (h : withdrawDeferral st old new = JobState.approved) : st = JobState.approved := by
  unfold withdrawDeferral at h
  split at h <;> simp_all

end LandingReclassification
end SyrusModel
