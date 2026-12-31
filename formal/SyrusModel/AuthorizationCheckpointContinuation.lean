/-!
# Authorization checkpoint continuation

This models one Run authorization checkpoint after the provider has yielded.
The coordinator's locked decision and dispatch attempt is one event: successful
dispatch stages the response on its checkpoint and leaves it `resuming`; failed
dispatch leaves the Run prompt untouched and the checkpoint `resumeFailed`. Competing RunJob
deliveries serialize through the Run and checkpoint row locks. Claim installs
the prompt and marks the checkpoint resumed in one transaction. This is the
projection onto one checkpoint of a claim over all ready rows. Each row has
its own response. Other rows cannot change its eligibility or response.
The claim event assumes a staged response or a confirming or confirmed call
with its own stored result. Missing evidence is a separate claim event.
This abstracts payload decoding because only availability affects transitions.
promptRewritten tracks inclusion of this checkpoint in the new prompt.
The model abstracts the rendering and ordering of prompt text, checked by
the worker integration spec. It assumes dispatch failure precedes any claim
for the row. A legacy shared prompt is never evidence for a claim.

The proof covers every finite schedule of decision/dispatch attempts, RunJob
claims, and orphan-classifier observations. It assumes database row-lock
serialization and an eventually delivered RunJob after successful dispatch.
Provider execution after RunJob invokes the handler, process death after the
claim, cancellation, and origin invalidation are outside this model.
-/

namespace SyrusModel
namespace AuthorizationCheckpointContinuation

inductive Checkpoint where
  | waiting | resuming | resumed | resumeFailed
  deriving DecidableEq, Repr

structure State where
  checkpoint : Checkpoint
  promptRewritten : Bool
  dispatches : Nat
  resumes : Nat
  deriving DecidableEq, Repr

inductive Event where
  | decideAndDispatch (success : Bool)
  | claim
  | claimMissingResponse
  | classifyOrphan
  deriving DecidableEq, Repr

def initial : State := ⟨.waiting, false, 0, 0⟩

def retryable : Checkpoint → Bool
  | .waiting | .resumeFailed => true
  | _ => false

def protectedFromOrphan : Checkpoint → Bool
  | .waiting | .resuming | .resumeFailed => true
  | .resumed => false

def step (s : State) : Event → State
  | .decideAndDispatch success =>
    if retryable s.checkpoint then
      if success then
        { s with checkpoint := .resuming, promptRewritten := false, dispatches := s.dispatches + 1 }
      else
        { s with checkpoint := .resumeFailed, promptRewritten := false }
    else s
  | .claim =>
    if s.checkpoint = .resuming then
      { s with checkpoint := .resumed, promptRewritten := true, resumes := s.resumes + 1 }
    else s
  | .claimMissingResponse =>
    if s.checkpoint = .resuming then
      { s with checkpoint := .resumeFailed, promptRewritten := false }
    else s
  | .classifyOrphan => s

def run : State → List Event → State
  | s, [] => s
  | s, event :: events => run (step s event) events

def Safe (s : State) : Prop :=
  s.resumes ≤ 1 ∧
    (s.checkpoint ≠ .resumed → s.resumes = 0) ∧
    (s.promptRewritten = true ↔ s.checkpoint = .resumed) ∧
    (s.checkpoint = .resumed → s.resumes = 1) ∧
    (s.checkpoint = .resumeFailed → s.promptRewritten = false)

theorem initial_safe : Safe initial := by simp [Safe, initial]

theorem step_safe (s : State) (event : Event) (safe : Safe s) : Safe (step s event) := by
  cases checkpoint : s.checkpoint <;> cases event <;>
    simp_all [step, retryable, Safe]
  all_goals split <;> simp_all

theorem run_safe (s : State) (events : List Event) (safe : Safe s) : Safe (run s events) := by
  induction events generalizing s with
  | nil => exact safe
  | cons event events ih => exact ih (step s event) (step_safe s event safe)

/-- Every finite interleaving claims the provider continuation at most once;
if the checkpoint is resumed, exactly one claim won. -/
theorem every_schedule_resumes_at_most_once (events : List Event) :
    let final := run initial events
    final.resumes ≤ 1 ∧ (final.checkpoint = .resumed → final.resumes = 1) :=
  ⟨(run_safe initial events initial_safe).1,
    (run_safe initial events initial_safe).2.2.2.1⟩

/-- An unidentified response preserves the claim count and permits retry. -/
theorem missing_response_is_retryable (s : State) (h : s.checkpoint = .resuming) :
    (step s .claimMissingResponse).checkpoint = .resumeFailed ∧
    (step s .claimMissingResponse).resumes = s.resumes := by
  simp [step, h]

/-- Every unresolved checkpoint state is exempt from orphan classification. -/
theorem unresolved_checkpoint_is_never_orphaned (checkpoint : Checkpoint)
    (unresolved : checkpoint ≠ .resumed) : protectedFromOrphan checkpoint = true := by
  cases checkpoint <;> simp_all [protectedFromOrphan]

/-- This concrete successful-dispatch-then-claim trace resumes exactly once. -/
theorem example_successful_dispatch_and_claim_resumes_exactly_once :
    let final := step (step initial (.decideAndDispatch true)) .claim
    final.checkpoint = .resumed ∧ final.dispatches = 1 ∧ final.resumes = 1 := by
  decide

/-- This concrete failed-dispatch trace restores the prior prompt. -/
theorem example_failed_dispatch_restores_prompt :
    let final := step initial (.decideAndDispatch false)
    final.checkpoint = .resumeFailed ∧ final.promptRewritten = false := by
  decide

/- Before the fix, dispatch failure changed the checkpoint but retained the
continuation prompt. This is the concrete failing transition, not a search. -/
def beforeFailedDispatch (s : State) : State :=
  { s with checkpoint := .resumeFailed, promptRewritten := true }

theorem before_failed_dispatch_leaves_rewritten_prompt :
    let broken := beforeFailedDispatch initial
    broken.checkpoint = .resumeFailed ∧ broken.promptRewritten = true := by
  decide

/- Before the fix, only literal `waiting` checkpoints were protected from the
orphan classifier, so both resolution states were exposed. -/
def beforeProtectedFromOrphan : Checkpoint → Bool
  | .waiting => true
  | _ => false

theorem before_resolving_checkpoint_can_look_orphaned :
    beforeProtectedFromOrphan .resuming = false ∧
      beforeProtectedFromOrphan .resumeFailed = false := by
  decide

end AuthorizationCheckpointContinuation
end SyrusModel
