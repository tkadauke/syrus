/-!
# Repair vocabulary availability

This finite gate model mirrors `Repairs::Availability`: an operation is offered
exactly when all of its gates pass, while the disabled reason identifies the
first failing gate. Hidden operations use the same failing-gate representation
but are intentionally absent from the interactive surface.
-/

namespace SyrusModel
namespace RepairVocabulary

inductive Gate where
  | workflowFailed | latestWorkflow | workspacePresent | failedStep
  | remediationAllows | noActiveRun | noActiveLock | capableWorker
  | sessionPresent | autoMergeEnabled | transitionAllowed
  deriving DecidableEq, Repr

structure State where
  passes : Gate → Bool

def firstFailure : List Gate → State → Option Gate
  | [], _ => none
  | gate :: rest, state => if state.passes gate then firstFailure rest state else some gate

def offered (gates : List Gate) (state : State) : Bool := gates.all state.passes
def accepted (gates : List Gate) (state : State) : Bool := gates.all state.passes

theorem offered_iff_accepted (gates : List Gate) (state : State) :
    offered gates state = accepted gates state := rfl

theorem disabled_reason_is_failing_gate (gates : List Gate) (state : State) (gate : Gate)
    (h : firstFailure gates state = some gate) : state.passes gate = false := by
  induction gates with
  | nil => simp [firstFailure] at h
  | cons head rest ih =>
      simp only [firstFailure] at h
      split at h
      · exact ih h
      · have same : head = gate := Option.some.inj h
        subst gate
        cases value : state.passes head
        · rfl
        · contradiction

end RepairVocabulary
end SyrusModel
