import SyrusModel.WorkspaceCheckoutSource
import SyrusModel.CheckpointLineage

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
For a credential probe, a lost registration race yields repair_unavailable
on the Job page and a moot confirmation in chat. Both represent a refused
transition. ProviderRoutingHolds models registration and claim separately.
For grader reruns, capableWorker combines the per-shard resolver decisions
against one inventory per evaluation. Each target keeps its own requirements.
RunQueueRouting.batch_requires_eligible_worker covers explicit capabilities.
Default shared-queue decisions remain resolver observations.
On Epic detail, the merge-train repair offer comes from MergeTrainStatus.
The Recovery picker observes preloaded train members at discovery and
rechecks membership from fresh records before execution.
Preloading pending proposals and deployment stages for the dependency
summary does not change the member authority or repair gates modelled here.
-/

namespace SyrusModel
namespace RepairVocabulary

/-- Visibility includes repository and origin restrictions. The invocation
scope additionally constrains chat proposals, including admin proposals.
Each observation belongs to a single Job at one point in time. -/
structure Authority where
  admin : Bool
  visible : Bool
  effectiveOwner : Bool

def manages (a : Authority) : Bool :=
  a.admin || (a.visible && a.effectiveOwner)

def confirmedRepair (proposal locked : Authority) : Bool :=
  manages proposal && manages locked

theorem locked_repair_requires_authority (proposal locked : Authority)
    (accepted : confirmedRepair proposal locked = true) (ordinary : locked.admin = false) :
    locked.visible = true ∧ locked.effectiveOwner = true := by
  simp only [confirmedRepair, Bool.and_eq_true] at accepted
  simpa [manages, ordinary] using accepted.2

def trainProposal (members : List (Authority × Bool)) : Bool :=
  members.all (fun member => member.2 && manages member.1)

theorem train_proposal_covers_every_member (members : List (Authority × Bool))
    (accepted : trainProposal members = true) :
    ∀ member ∈ members, member.2 = true ∧ manages member.1 = true := by
  simpa [trainProposal, List.all_eq_true] using accepted

/-- Only repair operations belong here. The shared MCP card registry also
covers Data Invariants tools. Listing or binding saved connections,
acting on rules and filing Jobs offer no repair on an existing Job. -/
inductive Operation where
  | retryStep | retryFromSource | resumeSession | answerQuestion | rerunGraders
  | repairCi | newAttempt | rebase | resolveDivergence | rebuildTrain | ejectMember
  | releaseLock | increaseBudget | recheckExternal | switchProvider | overridePlacement | overrideGate
  | hold | closeNoChange | abandon | reconcile | fixConfig | deployFix | wait
  | breakGlass | approve | reopen
  deriving DecidableEq, Repr

inductive Gate where
  | reusableAuthority | managesExecution
  | latestFailedTrain | repositoryFree | orderedMembers | approvedHeads | namedConflict
  | operatorChoice | immutableBatch
  | sourceNeeded | sourceResolves | eligibilityAllows | pinnedTarget
  | workflowFailed | latestWorkflow | workspacePresent | changeNeeded
  | ordinaryWorkflow | divergenceUnresolved | failedStep | remediationAllows
  | noActiveJobRun | noActiveBranchRun | noActiveLock | trainDispatchable
  | capableWorker | resumeSupported | sessionPresent | parkedQuestion
  | newAttemptEligible | implemented | ordinaryJob | autoMergeEnabled
  | openJob | noDeliveryEvidence | noPullRequest | noChangeEvidence | relaunchPending | unpaused
  | boundLock | inactiveOrStale | noLiveRun
  | revisionFresh | closed | transitionAllowed | executorPresent
  deriving DecidableEq, Repr

structure State where
  observed : Gate → Bool
  holderGone : Bool
  /-- An earlier automatic repair failed or the source named a missing commit. -/
  restoreRequired : Bool := false
  /-- The selected durable checkout matches any required commit. -/
  requiredRevisionMatches : Bool := true

/-- A timeout or worker failure alone says nothing about whether the
workspace is still usable on its current holder. -/
def State.passes (s : State) : Gate → Bool
  | .sourceNeeded => !(s.observed .workspacePresent) || s.holderGone || s.restoreRequired
  | .sourceResolves => s.observed .sourceResolves && s.requiredRevisionMatches
  | gate => s.observed gate

/-- The stored mode selects the workspace gate after MCP resolves a recommendation.
    A stored auto action launches a new workflow. -/
inductive RetryMode where
  | auto | failedStep | implementation | refreshBase | fromSource | rerunGraders

def retryOperation : RetryMode → Operation
  | .failedStep => .retryStep
  | .fromSource => .retryFromSource
  | .rerunGraders => .rerunGraders
  | _ => .newAttempt

def gates : Operation → List Gate
  | .rebuildTrain => [.latestFailedTrain, .repositoryFree, .orderedMembers, .approvedHeads, .trainDispatchable]
  | .ejectMember => [.latestFailedTrain, .repositoryFree, .namedConflict, .orderedMembers, .approvedHeads, .trainDispatchable]
  | .increaseBudget | .switchProvider | .recheckExternal =>
    [.operatorChoice, .openJob, .workflowFailed, .latestWorkflow, .workspacePresent, .changeNeeded,
      .ordinaryWorkflow, .divergenceUnresolved, .failedStep, .remediationAllows, .noActiveJobRun,
      .noActiveBranchRun, .noActiveLock, .trainDispatchable, .capableWorker, .eligibilityAllows]
  | .retryStep => [.openJob, .workflowFailed, .reusableAuthority, .latestWorkflow, .workspacePresent, .changeNeeded,
      .ordinaryWorkflow, .divergenceUnresolved, .failedStep, .remediationAllows,
      .noActiveJobRun, .noActiveBranchRun, .noActiveLock, .trainDispatchable,
      .capableWorker]
  | .retryFromSource => [.openJob, .workflowFailed, .latestWorkflow, .changeNeeded,
      .ordinaryWorkflow, .divergenceUnresolved, .failedStep, .remediationAllows, .pinnedTarget,
      .noActiveJobRun, .noActiveBranchRun, .noActiveLock, .trainDispatchable,
      .capableWorker, .sourceNeeded, .eligibilityAllows, .sourceResolves]
  | .rerunGraders => [.workflowFailed, .openJob, .latestWorkflow, .changeNeeded,
      .ordinaryWorkflow, .divergenceUnresolved, .immutableBatch, .noActiveJobRun,
      .noActiveLock, .trainDispatchable, .eligibilityAllows, .capableWorker]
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
theorem train_repairs_independent_of_workspace :
    Gate.workspacePresent ∉ gates .rebuildTrain ∧ Gate.workspacePresent ∉ gates .ejectMember ∧
    Gate.namedConflict ∈ gates .ejectMember := by decide

theorem rerun_independent_of_workspace : Gate.workspacePresent ∉ gates .rerunGraders := by decide

/-- A missing ref may be created only from a verified exact commit. The
    create-only lease also rejects a competing writer's different SHA. -/
def verifiedRef (expected : Nat) (remote fetched : Option Nat) (created : Bool) : Bool :=
  match remote with
  | some sha => sha == expected
  | none => fetched == some expected && created

theorem republish_requires_exact_object (expected : Nat) (object : Option Nat) (created : Bool)
    (h : verifiedRef expected none object created) : object = some expected ∧ created := by
  simpa [verifiedRef] using h

def firstFailure : List Gate → State → Option Gate
  | [], _ => none
  | gate :: rest, state =>
      if state.passes gate then firstFailure rest state else some gate

/-- The surface offers an operation only when no ordered gate fails. -/
def offered (operation : Operation) (state : State) : Bool :=
  (firstFailure (gates operation) state).isNone

/-- The Summary card receives a rerun action only for a writable Job with
    an eligible batch. The original recovery decision remains the fallback. -/
def summaryRecommendation (s : State) (writable : Bool) (fallback : Operation) : Operation :=
  if writable && offered .rerunGraders s then .rerunGraders else fallback

theorem summary_prefers_rerun_to_restart (s : State) (writable : Bool) :
    summaryRecommendation s writable .newAttempt = .rerunGraders ↔
      writable = true ∧ offered .rerunGraders s = true := by
  simp [summaryRecommendation]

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

theorem usable_workspace_prevents_source_retry (s : State)
    (usable : s.observed .workspacePresent = true) (live : s.holderGone = false)
    (ordinary : s.restoreRequired = false) :
    offered .retryFromSource s = false := by
  have unnecessary : s.passes .sourceNeeded = false := by simp [State.passes, usable, live, ordinary]
  rw [offered_iff_accepted]
  simp [executorAccepts, gates, unnecessary]

theorem missing_required_revision_prevents_source_retry (s : State)
    (missing : s.requiredRevisionMatches = false) : offered .retryFromSource s = false := by
  have refused : s.passes .sourceResolves = false := by simp [State.passes, missing]
  rw [offered_iff_accepted]
  simp [executorAccepts, gates, refused]

theorem closed_job_prevents_retry_and_resume (s : State) (h : s.passes .openJob = false) :
    offered .retryStep s = false ∧ offered .resumeSession s = false := by
  simp [offered, gates, firstFailure, h]

/-- A session lookup can be absent for the entire observation, including
    when there is no recovery workflow to search. -/
theorem resume_requires_workflow_and_session (s : State)
    (h : offered .resumeSession s = true) :
    s.passes .workflowFailed = true ∧ s.passes .sessionPresent = true := by
  rw [offered_iff_accepted] at h
  simp [executorAccepts, gates] at h
  grind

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
    only when the underlying no-change evidence is still actionable.
    This models the server decision. For an abandonment recommendation,
    the recovery card explains the options and the Job header offers
    Abandon in its overflow menu subject to authority and availability.
    Plugin links can also open that menu without making Abandon available. -/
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

/-- A stored snapshot, checkpoint or PR head has a recorded revision. A
published Job branch qualifies only by matching the last successful mutation.
The base is never a source for a failed-step retry. -/
inductive RetrySource where
  | snapshot (sha : Nat) | checkpoint (sha : Nat) | pullRequest (sha : Nat)
  | branch | base

def recordedRevision (source : RetrySource) (mutation : Option Nat) : Option Nat :=
  match source with
  | .snapshot sha | .checkpoint sha | .pullRequest sha => some sha
  | .branch => mutation
  | .base => none

def resolves (source : RetrySource) (mutation remote : Option Nat) (pin : Nat) : Bool :=
  recordedRevision source mutation == some pin && remote == some pin &&
    (mutation.isNone || mutation == some pin)

theorem cannot_retry_base (mutation remote : Option Nat) (pin : Nat) :
    resolves .base mutation remote pin = false := by simp [resolves, recordedRevision]

/-- Placement is that of the effective target after remediation redirects
(e.g. a collect redirected to its failed grader). Only a pinned target may
stage a pin. All non-pinned placements are refused, including immutable
graders which would otherwise read an independent snapshot. -/
inductive Placement where
  | pinned | immutable | control | external
  deriving DecidableEq

/-- The preparation lock serializes the checkout. A missing or mismatched
HEAD leaves the pin pending. Transport, quarantine and lock failures are
represented by no fetched HEAD since none can consume a pin. -/
inductive RetryOutcome where
  | refused | pending | consumed

def prepareRetry (target : Placement) (pin : Nat) (fetched : Option Nat) : RetryOutcome :=
  if target ≠ .pinned then .refused
  else if WorkspaceCheckoutSource.retryCheckout pin fetched = .unavailable then .pending
  else .consumed

theorem immutable_retry_refused (pin : Nat) (fetched : Option Nat) :
    prepareRetry .immutable pin fetched = .refused := by simp [prepareRetry]

/-- The dialog can be offered before feedback is supplied. The retry mode
checks the submitted context at preflight and execution. The no-progress
observation comes from the structured failure reason or stop artifact,
independently of the cleanup shape that can mask it in the decision. -/
structure Guidance where
  required : Bool
  operatorOnlyOrWait : Bool
  noProgress : Bool
  supplied : Bool

def guidanceAccepted (g : Guidance) : Bool :=
  g.supplied || !(g.noProgress || (g.required && !g.operatorOnlyOrWait))

theorem no_progress_needs_guidance (g : Guidance) (stopped : g.noProgress = true)
    (accepted : guidanceAccepted g = true) : g.supplied = true := by
  simpa [guidanceAccepted, stopped] using accepted

/-- The locked checks may observe a different target from the earlier offer.
Candidate ordering is abstracted by quantifying over every chosen source.
The worker can see any later revision, independently of the remote probe. -/
def retryOutcome (s : State) (guidance : Guidance) (attempts : List CheckpointLineage.Attempt)
    (requested pinned : Nat) (target : Placement) (source : RetrySource)
    (mutation remote fetched : Option Nat) : RetryOutcome :=
  if guidanceAccepted guidance && executorAccepts .retryFromSource s &&
      CheckpointLineage.retryFromSource attempts requested &&
      resolves source mutation remote pinned then prepareRetry target pinned fetched
  else .refused

theorem retry_from_source_uses_required_tree (s : State) (guidance : Guidance)
    (attempts : List CheckpointLineage.Attempt) (requested pinned : Nat)
    (target : Placement) (source : RetrySource) (mutation remote fetched : Option Nat)
    (started : retryOutcome s guidance attempts requested pinned target source mutation remote fetched = .consumed) :
    target = .pinned ∧ attempts.getLast?.map (·.id) = some requested ∧
    fetched = recordedRevision source mutation ∧ fetched = remote ∧
    (mutation ≠ none → fetched = mutation) := by
  unfold retryOutcome at started
  split at started
  next admitted =>
    simp only [Bool.and_eq_true] at admitted
    obtain ⟨⟨_, latest⟩, verified⟩ := admitted
    unfold prepareRetry at started
    split at started
    · contradiction
    next pinnedTarget =>
      split at started
      · contradiction
      next checked =>
        refine ⟨by simpa using pinnedTarget, ?_⟩
        have exactHead := (WorkspaceCheckoutSource.retry_selection_is_required pinned fetched checked).1
        simp [resolves] at verified
        obtain ⟨⟨recorded, observed⟩, matchesHead⟩ := verified
        exact ⟨CheckpointLineage.retry_from_source_newest attempts requested latest,
          exactHead.trans recorded.symm, exactHead.trans observed.symm,
          fun present => exactHead.trans (matchesHead.resolve_left present).symm⟩
  next => contradiction

def refreshPush (coding attached writable active : Bool) : Bool :=
  coding && attached && writable && active

theorem refresh_requires_checkout_authority (coding attached writable active : Bool)
    (h : refreshPush coding attached writable active) : attached ∧ writable := by
  simp [refreshPush] at h
  exact ⟨h.1.1.2, h.1.2⟩

end RepairVocabulary
end SyrusModel
