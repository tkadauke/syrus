/-!
# Repair vocabulary availability

This model enumerates every A1 repair operation and every guard used by
`Repairs::Availability`. `gates` is the declarative surface policy;
`executorAccepts` independently folds the same ordered vocabulary as an
executor preflight. `offered_iff_accepted` proves agreement for every
operation, gate observation, and schedule-independent snapshot.

Persistence reads, authorization, worker heartbeats, and WorkUnit ownership
are observations supplied through `State.passes`; the Ruby request conformance
spec pins those observations to the real queries. Operations reserved for a
later repair child have the `executorPresent` gate, which that spec proves is
false today. Concurrent changes after an offer remain fenced by each executor's
authoritative transaction and are outside this snapshot model.
-/

namespace SyrusModel
namespace RepairVocabulary

inductive Operation where
  | retryStep | retryFromSource | resumeSession | answerQuestion | rerunGraders
  | repairCi | newAttempt | rebase | resolveDivergence | rebuildTrain | ejectMember
  | releaseLock | recheckExternal | switchProvider | overridePlacement | overrideGate
  | hold | closeNoChange | abandon | reconcile | fixConfig | deployFix | wait
  | breakGlass | approve | reopen
  deriving DecidableEq, Repr

inductive Gate where
  | workflowFailed | latestWorkflow | workspacePresent | changeNeeded
  | ordinaryWorkflow | divergenceUnresolved | failedStep | remediationAllows
  | noActiveJobRun | noActiveBranchRun | noActiveLock | trainDispatchable
  | capableWorker | resumeSupported | sessionPresent | parkedQuestion
  | newAttemptEligible | implemented | ordinaryJob | autoMergeEnabled
  | revisionFresh | closed | transitionAllowed | executorPresent
  deriving DecidableEq, Repr

structure State where
  passes : Gate → Bool

def gates : Operation → List Gate
  | .retryStep => [.workflowFailed, .latestWorkflow, .workspacePresent, .changeNeeded,
      .ordinaryWorkflow, .divergenceUnresolved, .failedStep, .remediationAllows,
      .noActiveJobRun, .noActiveBranchRun, .noActiveLock, .trainDispatchable,
      .capableWorker]
  | .resumeSession => [.resumeSupported, .workflowFailed, .latestWorkflow,
      .workspacePresent, .noActiveJobRun, .noActiveLock, .sessionPresent]
  | .answerQuestion => [.parkedQuestion]
  | .newAttempt => [.newAttemptEligible]
  | .approve => [.implemented, .ordinaryJob, .autoMergeEnabled, .revisionFresh]
  | .reopen => [.closed, .ordinaryJob, .transitionAllowed]
  | _ => [.executorPresent]

def firstFailure : List Gate → State → Option Gate
  | [], _ => none
  | gate :: rest, state =>
      if state.passes gate then firstFailure rest state else some gate

/-- The surface offers an operation only when no ordered gate fails. -/
def offered (operation : Operation) (state : State) : Bool :=
  (firstFailure (gates operation) state).isNone

/-- The executor independently requires every declared preflight observation. -/
def executorAccepts (operation : Operation) (state : State) : Bool :=
  (gates operation).all state.passes

theorem firstFailure_none_iff_all (checks : List Gate) (state : State) :
    (firstFailure checks state).isNone = checks.all state.passes := by
  induction checks with
  | nil => rfl
  | cons gate rest ih =>
      simp only [firstFailure, List.all_cons]
      cases state.passes gate <;> simp [ih]

/-- Agreement holds for all 26 operations and every assignment of their
    Boolean observations; this is symbolic, not a bounded trace search. -/
theorem offered_iff_accepted (operation : Operation) (state : State) :
    offered operation state = executorAccepts operation state := by
  exact firstFailure_none_iff_all (gates operation) state

/-- A locked executor observes the same state as the earlier availability read
    when no writer committed between them. The locked recheck therefore accepts
    exactly the repairs that the read-side service offered. -/
def lockedObservation (read current : State) (interveningWrite : Bool) : State :=
  if interveningWrite then current else read

theorem accepted_under_lock_iff_offered_at_read
    (operation : Operation) (read current : State) :
    executorAccepts operation (lockedObservation read current false) = offered operation read := by
  simpa [lockedObservation] using (offered_iff_accepted operation read).symm

theorem disabled_reason_is_failing_gate (checks : List Gate) (state : State) (gate : Gate)
    (h : firstFailure checks state = some gate) : state.passes gate = false := by
  induction checks with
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
