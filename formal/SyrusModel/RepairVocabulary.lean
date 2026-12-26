/-!
# Repair vocabulary availability

This model mirrors the ordered guard chain in `Repairs::Availability`. The
surface decision is written as the Ruby-style conjunction of named fields;
the executor specification independently walks the ordered gate vocabulary.
`offered_iff_accepted` proves those representations agree for every state.
Persistence, authorization, and worker observations are abstracted to Boolean
fields and exercised against Ruby by the availability specs.
-/

namespace SyrusModel
namespace RepairVocabulary

inductive Gate where
  | workflowFailed | latestWorkflow | workspacePresent | failedStep
  | remediationAllows | noActiveRun | noActiveLock | capableWorker
  | sessionPresent | autoMergeEnabled | revisionFresh | transitionAllowed
  deriving DecidableEq, Repr

structure State where
  workflowFailed : Bool
  latestWorkflow : Bool
  workspacePresent : Bool
  failedStep : Bool
  remediationAllows : Bool
  noActiveRun : Bool
  noActiveLock : Bool
  capableWorker : Bool
  deriving DecidableEq, Repr

def passes (state : State) : Gate → Bool
  | .workflowFailed => state.workflowFailed
  | .latestWorkflow => state.latestWorkflow
  | .workspacePresent => state.workspacePresent
  | .failedStep => state.failedStep
  | .remediationAllows => state.remediationAllows
  | .noActiveRun => state.noActiveRun
  | .noActiveLock => state.noActiveLock
  | .capableWorker => state.capableWorker
  | _ => true

def retryGates : List Gate :=
  [.workflowFailed, .latestWorkflow, .workspacePresent, .failedStep,
   .remediationAllows, .noActiveRun, .noActiveLock, .capableWorker]

def firstFailure : List Gate → State → Option Gate
  | [], _ => none
  | gate :: rest, state => if passes state gate then firstFailure rest state else some gate

/-- The explicit guard conjunction offered by the UI availability policy. -/
def offered (state : State) : Bool :=
  state.workflowFailed && state.latestWorkflow && state.workspacePresent &&
    state.failedStep && state.remediationAllows && state.noActiveRun &&
    state.noActiveLock && state.capableWorker

/-- The executor accepts exactly when its ordered preflight has no failure. -/
def accepted (state : State) : Bool := (firstFailure retryGates state).isNone

/-- Equivalence for all states. The proof exhausts the finite 2^8 Boolean
    assignments; it makes no claim about gates outside this declared model. -/
theorem offered_iff_accepted (state : State) : offered state = accepted state := by
  cases state with
  | mk workflowFailed latestWorkflow workspacePresent failedStep remediationAllows
      noActiveRun noActiveLock capableWorker =>
    cases workflowFailed <;> cases latestWorkflow <;> cases workspacePresent <;>
      cases failedStep <;> cases remediationAllows <;> cases noActiveRun <;>
      cases noActiveLock <;> cases capableWorker <;>
      decide

structure ApprovalState where
  autoMergeEnabled : Bool
  revisionFresh : Bool
  deriving DecidableEq, Repr

/-- The Job-page approval offer checks both product policy and the revision
    represented by the loaded payload. -/
def approvalOffered (state : ApprovalState) : Bool :=
  state.autoMergeEnabled && state.revisionFresh

/-- The approval executor applies the same two gates, with revision freshness
    checked authoritatively under its row lock. -/
def approvalAccepted (state : ApprovalState) : Bool :=
  if state.autoMergeEnabled then state.revisionFresh else false

theorem approval_offered_iff_accepted (state : ApprovalState) :
    approvalOffered state = approvalAccepted state := by
  cases state with
  | mk autoMergeEnabled revisionFresh =>
    cases autoMergeEnabled <;> cases revisionFresh <;> rfl

theorem disabled_reason_is_failing_gate (gates : List Gate) (state : State) (gate : Gate)
    (h : firstFailure gates state = some gate) : passes state gate = false := by
  induction gates with
  | nil => simp [firstFailure] at h
  | cons head rest ih =>
      simp only [firstFailure] at h
      split at h
      · exact ih h
      · have same : head = gate := Option.some.inj h
        subst gate
        cases value : passes state head
        · rfl
        · contradiction

end RepairVocabulary
end SyrusModel
