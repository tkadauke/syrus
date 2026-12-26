/-!
# Retry is offered only when the executor accepts it

`App::RetryState#retryable?` is the Job-page policy.  Its last two gates are
the same `RetryFailedStepEnqueuer` decisions used by execution: preflight must
find no conflicting owner, and the failed Step's remediation must permit an
in-place resume or WorkUnit rebuild.  Earlier gates describe whether there is
a failed attempt worth retrying at all.

The stored `failure_retryable` family is deliberately represented by
`storedAllows`: `false` is a veto, while absence and `true` both mean "keep
checking".  It is therefore evidence that may hide Retry, never authority to
bypass an executor gate.

The executor's mutation is already modelled by `StepRuns` (one active Run per
Step) and `LockedCleanup` (retry and cleanup serialize on the Job lock).  This
model reuses those results as the post-acceptance boundary and proves the
pure offer/accept agreement before mutation begins.

The first implementation had two reachable gaps: a failed Run could offer
Retry without a failed Workflow, and a failed Workflow could offer Retry after
its workspace was cleaned up.  `before_failed_run_only_can_offer` and
`before_cleaned_workspace_can_offer` retain those pre-fix counterexamples.
The fixture exhausts all 2^11 = 2048 combinations of the Boolean abstraction.
-/

namespace SyrusModel
namespace RetryOffer

structure Input where
  storedAllows : Bool
  failedWorkflow : Bool
  failedRun : Bool
  retryAvailable : Bool
  exhausted : Bool
  nonRetryable : Bool
  jobOpen : Bool
  activeRun : Bool
  preflightClear : Bool
  failedStep : Bool
  resumeEligible : Bool
  deriving DecidableEq, Repr

/-- The executor accepts the retry at its side-effect-free decision boundary. -/
def executorAccepts (i : Input) : Bool :=
  i.failedWorkflow && i.retryAvailable && i.preflightClear && i.failedStep && i.resumeEligible

/-- The old UI policy admitted either a failed Workflow or a failed Run and
did not check whether the Workflow workspace remained retryable. -/
def beforeRetryable (i : Input) : Bool :=
  i.storedAllows && (i.failedWorkflow || i.failedRun) && !i.exhausted && !i.nonRetryable &&
    i.jobOpen && !i.activeRun && i.preflightClear && i.failedStep && i.resumeEligible

/-- `App::RetryState#retryable?`, after projecting classification details to
the booleans that its guards read. -/
def retryable (i : Input) : Bool :=
  i.storedAllows && i.failedWorkflow && i.retryAvailable && !i.exhausted && !i.nonRetryable &&
    i.jobOpen && !i.activeRun && i.preflightClear && i.failedStep && i.resumeEligible

theorem before_failed_run_only_can_offer :
    let i : Input := ⟨true, false, true, false, false, false, true, false, true, true, true⟩
    beforeRetryable i = true ∧ executorAccepts i = false := by decide

theorem before_cleaned_workspace_can_offer :
    let i : Input := ⟨true, true, true, false, false, false, true, false, true, true, true⟩
    beforeRetryable i = true ∧ executorAccepts i = false := by decide

theorem offered_implies_executor_accepts (i : Input) :
    retryable i = true → executorAccepts i = true := by
  obtain ⟨stored, workflow, run, available, exhausted, classified, opened, active, preflight, step, eligible⟩ := i
  cases stored <;> cases workflow <;> cases run <;> cases available <;> cases exhausted <;> cases classified <;>
    cases opened <;> cases active <;> cases preflight <;> cases step <;> cases eligible <;> decide

/-- A stored false can only remove the offer. -/
theorem stored_false_withholds (i : Input) :
    retryable { i with storedAllows := false } = false := by
  simp [retryable]

/-- A stored true cannot grant Retry past any other gate. -/
theorem stored_true_never_grants (i : Input) :
    retryable { i with storedAllows := true } = true → executorAccepts i = true := by
  obtain ⟨stored, workflow, run, available, exhausted, classified, opened, active, preflight, step, eligible⟩ := i
  cases stored <;> cases workflow <;> cases run <;> cases available <;> cases exhausted <;> cases classified <;>
    cases opened <;> cases active <;> cases preflight <;> cases step <;> cases eligible <;> decide

end RetryOffer
end SyrusModel
