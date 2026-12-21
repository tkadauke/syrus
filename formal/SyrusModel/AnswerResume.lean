/-!
# Answers resume only live attempts, and cancellation settles parked questions

This model covers one Workflow with one Step, Run and active question. Its
Workflow domain contains the two states from which an answer can resume work
and the ended state reached by `WorkflowCancellation`; success and failure are
outside the domain because they do not use this cancellation protocol. It
abstracts prompts, timestamps, provider sessions, WorkUnit propagation and
cancellation attribution because none changes whether work resumes or settles.
`answer` mirrors the question resolution around the locked guards and state
transitions in `AgentQuestions::Resume#transition!`; `cancel` mirrors the
terminal cleanup reached through `WorkflowCancellation#cancel!` and the
Run/Step AASM events.

Actors interleave only between whole locked operations: both Ruby paths lock
the same Workflow lineage before reading or writing these states. Thus every
database schedule linearizes to a list of `answer` and `cancel` actions. The
main theorem proves the property for lists of every length, not a bounded
search. The pre-fix counterexample records the known behavior where cancellation
left an awaiting Run and Step, and its question, parked under a cancelled
Workflow.
-/

namespace SyrusModel
namespace AnswerResume

inductive WorkflowState where
  | running | blocked | cancelled
  deriving DecidableEq, Repr

inductive ParkedState where
  | awaiting | blocked | resumed | settled
  deriving DecidableEq, Repr

inductive QuestionState where
  | open | answered | withdrawn
  deriving DecidableEq, Repr

structure World where
  workflow : WorkflowState
  run : ParkedState
  step : ParkedState
  question : QuestionState
  jobClosed : Bool
  deriving DecidableEq, Repr

inductive Action where
  | answer | cancel
  deriving DecidableEq, Repr

def workflowLive : WorkflowState → Bool
  | .running | .blocked => true
  | _ => false

def answer (w : World) : World :=
  if w.question != .open then
    w
  else if !w.jobClosed && workflowLive w.workflow &&
      ((w.run == .awaiting && w.step == .awaiting) ||
       (w.run == .blocked && w.step == .blocked && w.workflow == .blocked)) then
    { w with
      workflow := .running
      run := .resumed
      step := .resumed
      question := .answered }
  else
    { w with question := .answered }

def cancel (w : World) : World :=
  match w.workflow with
  | .running | .blocked =>
      { workflow := .cancelled
        run := .settled
        step := .settled
        question := if w.question == .open then .withdrawn else w.question
        jobClosed := w.jobClosed }
  | _ => w

def apply : Action → World → World
  | .answer, w => answer w
  | .cancel, w => cancel w

def runSchedule (initial : World) : List Action → World
  | [] => initial
  | action :: rest => runSchedule (apply action initial) rest

/-- A resumed Run belongs to a live Workflow. An ended Workflow in this
cancellation-protocol domain has no parked Run or Step and no open question. -/
def Safe (w : World) : Prop :=
  (w.run = .resumed → workflowLive w.workflow = true) ∧
  (workflowLive w.workflow = false →
    w.run = .settled ∧ w.step = .settled ∧ w.question ≠ .open)

theorem answer_preserves (w : World) (h : Safe w) : Safe (answer w) := by
  unfold answer
  split
  · exact h
  · split
    · simp [Safe, workflowLive]
    · rcases h with ⟨hresume, hended⟩
      constructor
      · exact hresume
      · intro hterminal
        rcases hended hterminal with ⟨hrun, hstep, _⟩
        exact ⟨hrun, hstep, by simp⟩

theorem cancel_preserves (w : World) (h : Safe w) : Safe (cancel w) := by
  cases hw : w.workflow <;> simp [cancel, hw, Safe, workflowLive] at h ⊢
  all_goals by_cases hq : w.question = .open <;> simp_all

theorem apply_preserves (action : Action) (w : World) (h : Safe w) :
    Safe (apply action w) := by
  cases action
  · exact answer_preserves w h
  · exact cancel_preserves w h

/-- Every finite answer/cancellation schedule preserves the property. -/
theorem every_schedule (initial : World) (h : Safe initial) (schedule : List Action) :
    Safe (runSchedule initial schedule) := by
  induction schedule generalizing initial with
  | nil => exact h
  | cons action rest ih =>
      exact ih (apply action initial) (apply_preserves action initial h)

def parked : World := ⟨.running, .awaiting, .awaiting, .open, false⟩

def parkedClosedJob : World := { parked with jobClosed := true }

/-- Resolving a question after its Job closes closes the question but cannot
resume its parked Run or Step. -/
theorem closed_job_answer_does_not_resume :
    answer parkedClosedJob = { parkedClosedJob with question := .answered } := by
  simp [answer, parkedClosedJob, parked]

/-- From the real parked starting state, every finite schedule has the safety
property without an assumption on the schedule or its length. -/
theorem parked_every_schedule (schedule : List Action) :
    Safe (runSchedule parked schedule) := by
  apply every_schedule parked
  simp [parked, Safe, workflowLive]

/-- The unfixed cancellation changed only the Workflow state. -/
def cancelBefore (w : World) : World := { w with workflow := .cancelled }

theorem before_cancel_leaves_parked :
    let w := cancelBefore parked
    w.workflow = .cancelled ∧ w.run = .awaiting ∧
      w.step = .awaiting ∧ w.question = .open := by decide

end AnswerResume
end SyrusModel
