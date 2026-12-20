/-!
# Runtime images require a live, complete attestation

This model mirrors the gates that can make an image launchable:

* verification `finish` makes the image a candidate only after every required
  check has a passing row and issues an attestation for the current attempt;
* reevaluation clears candidate status before starting another attempt;
* expiry and invalidation can happen while the denormalized candidate flag is
  still set, so `RuntimeImage.pullable?`, its scope, and worker-cache admission
  must inspect the attestation itself.

`State` abstracts database identity, evidence payloads, optional checks and
failure classifications. `complete` means the current attempt had every
required check recorded and passed, which is precisely the condition under
which `finish` can issue an accepted attestation. Each `Event` is one atomic
locked Ruby transition. The theorem covers every finite event schedule from
every initial combination of the seven facts; concurrent executions are
represented by every ordering of their atomic events.
-/

namespace SyrusModel
namespace ImagePullability

structure State where
  available : Bool
  revoked : Bool
  candidate : Bool
  complete_ : Bool
  accepted : Bool
  invalidated : Bool
  unexpired : Bool
  deriving DecidableEq, Repr

inductive Event
  | finishAccepted
  | finishIncomplete
  | expire
  | invalidate
  | reevaluate
  deriving DecidableEq, Repr

/-- The pre-fix predicates checked only these denormalized image fields. -/
def pullableBefore (s : State) : Bool :=
  s.available && !s.revoked && s.candidate

/-- The fixed instance predicate, SQL scope and worker admission decision. -/
def pullable (s : State) : Bool :=
  pullableBefore s && s.accepted && !s.invalidated && s.unexpired

/-- An accepted attestation is only issued after `finish` has established
completeness. Database fixtures that forge an accepted attestation without a
complete attempt are outside the model's reachable domain. -/
def Valid (s : State) : Prop := s.accepted = true → s.complete_ = true

def step (s : State) : Event → State
  | .finishAccepted =>
      { available := s.available, revoked := s.revoked, candidate := true,
        complete_ := true, accepted := true, invalidated := false,
        unexpired := true }
  | .finishIncomplete =>
      { available := s.available, revoked := s.revoked, candidate := false,
        complete_ := false, accepted := false, invalidated := false,
        unexpired := true }
  | .expire => { s with unexpired := false }
  | .invalidate => { s with invalidated := true }
  | .reevaluate =>
      if s.invalidated then s else { s with candidate := false }

def run (initial : State) (events : List Event) : State :=
  events.foldl step initial

theorem step_valid (s : State) (event : Event) (h : Valid s) :
    Valid (step s event) := by
  cases event with
  | finishAccepted => simp [step, Valid]
  | finishIncomplete => simp [step, Valid]
  | expire => simpa [step, Valid] using h
  | invalidate => simpa [step, Valid] using h
  | reevaluate =>
      simp only [step]
      split <;> simpa [Valid] using h

theorem run_valid (initial : State) (events : List Event) (h : Valid initial) :
    Valid (run initial events) := by
  unfold run
  induction events generalizing initial with
  | nil => exact h
  | cons event rest ih =>
      simp only [List.foldl_cons]
      exact ih (step initial event) (step_valid initial event h)

/-- Before the fix, expiry left the candidate flag behind and the image was
still admitted. This is the reachable counterexample from an accepted finish. -/
theorem before_expired_attestation_is_pullable :
    pullableBefore (run
      { available := true, revoked := false, candidate := false,
        complete_ := false, accepted := false, invalidated := false,
        unexpired := false }
      [.finishAccepted, .expire]) = true := by
  decide +kernel

/-- For every schedule and initial state in the model, pullability implies a
complete, accepted, non-invalidated and unexpired attestation. -/
theorem pullable_only_with_live_complete_attestation
    (initial : State) (events : List Event)
    (hvalid : Valid initial)
    (h : pullable (run initial events) = true) :
    (run initial events).complete_ = true ∧
    (run initial events).accepted = true ∧
    (run initial events).invalidated = false ∧
    (run initial events).unexpired = true := by
  simp only [pullable, pullableBefore, Bool.and_eq_true] at h
  have valid := run_valid initial events hvalid
  have notInvalidated : (run initial events).invalidated = false := by
    cases value : (run initial events).invalidated <;> simp_all
  exact ⟨valid h.1.1.2, h.1.1.2, notInvalidated, h.2⟩

/-- Worker admission is the same decision, so anything it hands to a launcher
has the same attestation guarantee. -/
theorem worker_admission_only_with_live_complete_attestation
    (initial : State) (events : List Event)
    (hvalid : Valid initial)
    (h : pullable (run initial events) = true) :
    (run initial events).complete_ = true ∧
    (run initial events).accepted = true ∧
    (run initial events).invalidated = false ∧
    (run initial events).unexpired = true :=
  pullable_only_with_live_complete_attestation initial events hvalid h

end ImagePullability
end SyrusModel
