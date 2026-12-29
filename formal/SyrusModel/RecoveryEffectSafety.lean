/-!
# Automatic recovery does not repeat operator-reviewed effects

This models the decision chain from `Recovery::Plan#permitted?` through
`RepairPlanner::RetryableRunFailure.action_for_plan` and
`AutoRetryJob.dispatch_action`, plus the independent in-place scheduling path
in `Runs::LifecyclePropagation#scheduled_in_place_step_retry?`.

The domain is one failed Step with a registered kind and one declared Problem.
Database availability, retry counters, branch movement, provider circuits and
the special grader-collector loop exclusions only remove retries, so they are
represented by the permissive (healthy) case. Publication-aware and rebuild
semantics are grouped as `other`: the claimed theorem is specifically about
`operator_review`, while conformance also samples `deterministic_idempotent`
and every other registered semantic.

`operator_review_never_reexecutes` is over every declaration action, automatic
flag, in-place flag, retry-policy answer, retryability answer and downstream
dispatch preference in this domain. It proves that neither planner/dispatcher
re-execution nor lifecycle in-place scheduling is selected.
-/

namespace SyrusModel
namespace RecoveryEffectSafety

inductive Semantics where
  | operatorReview | deterministicIdempotent | other
  deriving DecidableEq, Repr

inductive Action where
  | operatorOnly | rebuildUnit | wait | freshImplementation | resume | failedStep
  deriving DecidableEq, Repr

inductive PlannerAction where
  | operatorReview | rebuildUnit | retryBudgetExhausted | delayedProviderRetry
  | retryWorkflow | resumeFailedStep | retryFailedStep
  deriving DecidableEq, Repr

inductive DispatchAction where
  | none | retryWorkflow | resumeFailedStep | retryFailedStep | relaunchPreservedMergeTrain
  deriving DecidableEq, Repr

structure Input where
  semantics : Semantics
  declarationAutomatic : Bool
  declarationInPlace : Bool
  policyAllowsInPlace : Bool
  policyAllowsRecovery : Bool
  action : Action
  retryable : Bool
  kindAllowsInPlace : Bool
  deriving DecidableEq, Repr

/-- `Recovery::Plan#automatic_reexecution_permitted?`. -/
def automaticReexecutionPermitted (i : Input) : Bool :=
  !(i.declarationAutomatic && i.semantics == .operatorReview)

/-- `Recovery::Plan#in_place_rerun_permitted?`. -/
def inPlaceRerunPermitted (i : Input) : Bool :=
  i.policyAllowsInPlace && i.declarationInPlace && i.semantics == .deterministicIdempotent

/-- `Recovery::Plan#permitted?`. -/
def permitted (i : Input) : Bool :=
  automaticReexecutionPermitted i && (inPlaceRerunPermitted i || i.policyAllowsRecovery)

/-- `Recovery::Plan::Result#automatic?`: a gated result is not declared. -/
def planAutomatic (i : Input) : Bool := permitted i && i.declarationAutomatic

/-- `RepairPlanner::RetryableRunFailure.action_for_plan`, in the healthy,
budget-available conformance context. -/
def plannerAction (i : Input) : PlannerAction :=
  if !planAutomatic i then .operatorReview
  else match i.action with
    | .rebuildUnit => .rebuildUnit
    | .wait => .delayedProviderRetry
    | .freshImplementation => .retryWorkflow
    | .resume => .resumeFailedStep
    | .failedStep => .retryFailedStep
    | .operatorOnly => .retryWorkflow

/-- `AutoRetryJob.dispatch_action`, with a declaration present. `freshRequired`
and the stored retry kind are arbitrary downstream preferences. -/
def dispatchAction (i : Input) (freshRequired retryKindWorkflow preservedMergeTrain : Bool) : DispatchAction :=
  if i.semantics == .operatorReview then .none
  else if preservedMergeTrain then .relaunchPreservedMergeTrain
  else if !planAutomatic i then .none
  else if freshRequired then .retryWorkflow
  else match i.action with
    | .freshImplementation => .retryWorkflow
    | .wait => if retryKindWorkflow then .retryWorkflow else .retryFailedStep
    | .resume => .resumeFailedStep
    | .failedStep | .rebuildUnit => .retryFailedStep
    | .operatorOnly => .none

/-- Before the dispatch fix, an undeclared plan skipped the declaration guard
and fell back to the stored retry kind. Thus an operator-reviewed effect with
an unknown problem could be re-executed even though its plan was not automatic. -/
def beforeDispatchAction (i : Input) (declared retryKindWorkflow : Bool) : DispatchAction :=
  if !declared then
    if retryKindWorkflow then .retryWorkflow else .retryFailedStep
  else dispatchAction i false retryKindWorkflow false

theorem before_undeclared_dispatch_reexecutes :
    let i : Input := ⟨.operatorReview, false, false, false, false, .operatorOnly, false, true⟩
    beforeDispatchAction i false false = .retryFailedStep := by
  decide

/-- Before the preserved-merge-train dispatch fix, that retry kind was selected
before the operator-review guard and could therefore relaunch an operator-reviewed
effect step. -/
def beforePreservedDispatchAction
    (i : Input) (freshRequired retryKindWorkflow preservedMergeTrain : Bool) : DispatchAction :=
  if preservedMergeTrain then .relaunchPreservedMergeTrain
  else dispatchAction i freshRequired retryKindWorkflow false

theorem before_preserved_merge_train_dispatch_reexecutes :
    let i : Input := ⟨.operatorReview, false, false, false, false, .operatorOnly, false, true⟩
    beforePreservedDispatchAction i false false true = .relaunchPreservedMergeTrain := by
  decide

/-- The retry classification predicate plus the repair-semantics guard in
`scheduled_in_place_step_retry?`. -/
def lifecycleSchedules (i : Input) : Bool :=
  i.retryable && i.declarationInPlace && i.semantics == .deterministicIdempotent && i.kindAllowsInPlace

theorem operator_review_never_reexecutes
    (i : Input) (h : i.semantics = .operatorReview)
    (freshRequired retryKindWorkflow preservedMergeTrain : Bool) :
    plannerAction i = .operatorReview ∧
      dispatchAction i freshRequired retryKindWorkflow preservedMergeTrain = .none ∧
      lifecycleSchedules i = false := by
  cases i with
  | mk semantics automatic inPlace policyInPlace policyRecovery action retryable kindAllowsInPlace =>
    cases semantics <;>
      simp_all [plannerAction, dispatchAction, lifecycleSchedules, planAutomatic, permitted,
        automaticReexecutionPermitted, inPlaceRerunPermitted]

/-- A ladder operation is selected after the operator-review check. Model
its effect abstractly, including operations that start a new workflow. -/
def ladderDispatch (i : Input) (effect : DispatchAction) : DispatchAction :=
  if i.semantics == .operatorReview then .none else effect

theorem ladder_operator_review_never_reexecutes (i : Input)
    (h : i.semantics = .operatorReview) (effect : DispatchAction) :
    ladderDispatch i effect = .none := by simp [ladderDispatch, h]

end RecoveryEffectSafety
end SyrusModel
