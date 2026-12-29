/-!
# Repair vocabulary availability

This model enumerates the repair operations and the guards used by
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
  | reusableAuthority | managesExecution | workflowFailed | latestWorkflow | workspacePresent | changeNeeded
  | ordinaryWorkflow | divergenceUnresolved | failedStep | remediationAllows
  | noActiveJobRun | noActiveBranchRun | noActiveLock | trainDispatchable
  | capableWorker | resumeSupported | sessionPresent | parkedQuestion
  | newAttemptEligible | implemented | ordinaryJob | autoMergeEnabled
  | openJob | noDeliveryEvidence | noPullRequest | noChangeEvidence | relaunchPending | unpaused
  | boundLock | inactiveOrStale | noLiveRun
  | revisionFresh | closed | transitionAllowed | executorPresent
  deriving DecidableEq, Repr

structure State where
  passes : Gate → Bool

/-- The stored mode selects the workspace gate after MCP resolves a recommendation.
    A stored auto action launches a new workflow. -/
inductive RetryMode where
  | auto | failedStep | implementation | refreshBase

def retryOperation : RetryMode → Operation
  | .failedStep => .retryStep
  | _ => .retryFromSource

def gates : Operation → List Gate
  | .retryStep => [.openJob, .workflowFailed, .reusableAuthority, .latestWorkflow, .workspacePresent, .changeNeeded,
      .ordinaryWorkflow, .divergenceUnresolved, .failedStep, .remediationAllows,
      .noActiveJobRun, .noActiveBranchRun, .noActiveLock, .trainDispatchable,
      .capableWorker]
  | .resumeSession => [.openJob, .resumeSupported, .workflowFailed, .reusableAuthority, .latestWorkflow,
      .workspacePresent, .noActiveJobRun, .noActiveLock, .sessionPresent]
  | .answerQuestion => [.parkedQuestion]
  | .newAttempt => [.newAttemptEligible]
  | .approve => [.implemented, .ordinaryJob, .autoMergeEnabled, .revisionFresh]
  | .reopen => [.closed, .ordinaryJob, .transitionAllowed]
  | .closeNoChange => [.managesExecution, .openJob, .transitionAllowed, .noDeliveryEvidence, .noPullRequest, .workflowFailed, .latestWorkflow, .noChangeEvidence]
  | .abandon => [.managesExecution, .openJob, .transitionAllowed, .noDeliveryEvidence]
  | .hold => [.managesExecution, .openJob, .unpaused, .relaunchPending]
  | .releaseLock => [.boundLock, .inactiveOrStale, .noLiveRun]
  | _ => [.executorPresent]

theorem only_failed_step_reuses_workspace (mode : RetryMode) :
    Gate.workspacePresent ∈ gates (retryOperation mode) ↔ mode = .failedStep := by
  cases mode <;> simp [retryOperation, gates]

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

theorem closed_job_prevents_retry_and_resume (s : State) (h : s.passes .openJob = false) :
    offered .retryStep s = false ∧ offered .resumeSession s = false := by
  simp [offered, gates, firstFailure, h]

theorem privileged_repair_requires_confirmation (s : State) (h : s.passes .reusableAuthority = false) :
    executorAccepts .retryStep s = false ∧ executorAccepts .resumeSession s = false := by
  simp [executorAccepts, gates, h]

theorem reassignment_blocks_hold (read current : State) (h : current.passes .managesExecution = false) :
    executorAccepts .hold (lockedObservation read current true) = false := by
  simp [executorAccepts, gates, lockedObservation, h]

/-- Ordinary chat closure and both recovery closures share the locked ownership check. -/
def ordinaryCloseAllowed (current : State) : Bool :=
  current.passes .managesExecution && current.passes .transitionAllowed

theorem reassignment_blocks_closure (read current : State) (h : current.passes .managesExecution = false) :
    let locked := lockedObservation read current true
    ordinaryCloseAllowed locked = false ∧ executorAccepts .abandon locked = false ∧
      executorAccepts .closeNoChange locked = false := by
  simp [ordinaryCloseAllowed, executorAccepts, gates, lockedObservation, h]

theorem existing_pull_request_prevents_successful_closure (s : State)
    (pr : s.passes .noPullRequest = false) : offered .closeNoChange s = false := by
  rw [offered_iff_accepted]
  simp [executorAccepts, gates, pr]

/-- A successful no-change close and an unsuccessful abandonment are both
    operator decisions. Runaway protection changes the suggested outcome
    only when the underlying no-change evidence is still actionable. -/
def closureRecommendation (s : State) (runaway : Bool) : Option Operation :=
  if offered .closeNoChange s then
    some (if runaway then .abandon else .closeNoChange)
  else none

theorem recommended_closure_available (s : State) (runaway : Bool) (op : Operation)
    (h : closureRecommendation s runaway = some op) : executorAccepts op s = true := by
  unfold closureRecommendation at h
  split at h
  · rename_i eligible
    rw [offered_iff_accepted] at eligible
    cases runaway <;> simp at h <;> subst op
    · exact eligible
    · simp [executorAccepts, gates] at eligible ⊢
      exact ⟨eligible.1, eligible.2.1, eligible.2.2.1, eligible.2.2.2.1⟩
  · contradiction

inductive HoldReason where
  | runawayProtection | scheduledRetry | queuedRelaunch

def holdReason (runaway scheduled queued : Bool) : Option HoldReason :=
  if runaway then some .runawayProtection
  else if scheduled then some .scheduledRetry
  else if queued then some .queuedRelaunch else none

theorem hold_has_trigger (runaway scheduled queued : Bool) :
    (holdReason runaway scheduled queued).isSome = (runaway || scheduled || queued) := by
  cases runaway <;> cases scheduled <;> cases queued <;> rfl

end RepairVocabulary
end SyrusModel
