/-!
# Approval eligibility follows Job lifecycle state

Approval availability is determined by the Job lifecycle state, independently
of active Runs, WorkUnits, feedback, rebases, visual review activity, or PR
checks. Those signals remain landing gates. GitHub review ingestion uses the
same state rule and never promotes a running Job to implemented merely because
an approving review exists.

Mirrors:

* `Job#approve!` and the AASM `approve` event: `implemented → approved`,
  guarded by `strict_epic_dependencies_satisfied_for_approval?`. That guard
  is currently the constant `true` (Epic dependencies are a landing gate, not
  an approval gate), modelled as `strictEpicDependenciesSatisfied`.
* `Job#record_github_review_approval!` and `Jobs::ApprovalCommand#persist`:
  `may_approve?`, then `approve!` (`approve`; the vote count is abstracted).
* `PollPullRequestJob#react_to_upstream_pr_reviews_multi` (fork review with a
  multi-person review policy): `may_approve?`, then `approve!`, with no
  feedback guard (`githubMulti`).

**Invariant `RuntimeIndependent`:** for a fixed lifecycle state, changing
runtime activity cannot change the result of an approval path.

Proved: every approval path, the multi-person poll included, is runtime
independent (`approve_runtime_independent`, `githubMulti_runtime_independent`).

History: the multi-person poll path used to return early while
`Job#active_feedback_workflow?` held (`githubMultiBefore`), holding an
implemented Job back while a feedback Workflow was active
(`githubMulti_counterexample`); the single-reviewer path had already dropped
that guard. The guard was removed, so both paths now agree.
-/

namespace SyrusModel
namespace ApprovalPaths

inductive JS where
  | queued | running | implemented | approved
  deriving DecidableEq, Repr

structure Job where
  state : JS
  runtimeActive : Bool
  feedbackActive : Bool
  checksPassing : Bool
  deriving DecidableEq, Repr

/-- `Job#strict_epic_dependencies_satisfied_for_approval?`: the AASM guard on
    `approve`. It returns `true` unconditionally in the current code. -/
def strictEpicDependenciesSatisfied (_ : Job) : Bool := true

/-- `approve!` and every approval entry point: implemented state plus the
    (constant) Epic guard. -/
def approve (j : Job) : Job :=
  if j.state = .implemented ∧ strictEpicDependenciesSatisfied j = true then
    { j with state := .approved }
  else j

/-- `react_to_upstream_pr_reviews_multi`: `may_approve?`, then `approve!`,
    regardless of feedback or runtime activity. -/
def githubMulti (j : Job) : Job :=
  approve j

/-- The multi-person path before the fix: `return if
    @job.active_feedback_workflow?` before `approve!`. -/
def githubMultiBefore (j : Job) : Job :=
  if j.feedbackActive then j else approve j

def RuntimeIndependent (path : Job → Job) : Prop :=
  ∀ j activity feedback checks,
    (path { { { j with runtimeActive := activity } with feedbackActive := feedback }
      with checksPassing := checks }).state = (path j).state

theorem epic_guard_trivial (j : Job) : strictEpicDependenciesSatisfied j = true := rfl

theorem approve_runtime_independent : RuntimeIndependent approve := by
  intro j activity feedback checks
  unfold approve
  by_cases h : j.state = .implemented <;> simp [h, strictEpicDependenciesSatisfied]

theorem implemented_approves_regardless_of_runtime
    (activity feedback checks : Bool) :
    (approve {
      state := .implemented,
      runtimeActive := activity,
      feedbackActive := feedback,
      checksPassing := checks
    }).state = .approved := by
  simp [approve, strictEpicDependenciesSatisfied]

theorem nonimplemented_never_promoted
    (j : Job) (h : j.state ≠ .implemented) :
    (approve j).state = j.state := by
  simp [approve, h]

/-- The multi-person path is the shared approval rule. -/
theorem githubMulti_eq_approve (j : Job) : githubMulti j = approve j := rfl

/-- The multi-person poll path is runtime independent, feedback included. -/
theorem githubMulti_runtime_independent : RuntimeIndependent githubMulti :=
  approve_runtime_independent

/-- Record of the bug: the multi-person path with the feedback guard was not
    runtime independent. An implemented Job with an active feedback Workflow
    stayed implemented, while the same Job without one was approved. -/
theorem githubMulti_counterexample : ¬ RuntimeIndependent githubMultiBefore := by
  intro h
  have := h ⟨.implemented, false, false, false⟩ false true false
  simp [githubMultiBefore, approve, strictEpicDependenciesSatisfied] at this

/-- With feedback activity held fixed, the multi-person path ignores runtime
    activity and checks. -/
theorem githubMulti_runtime_independent_fixed_feedback (j : Job) (activity checks : Bool) :
    (githubMulti { { j with runtimeActive := activity } with checksPassing := checks }).state
      = (githubMulti j).state := by
  have := githubMulti_runtime_independent j activity j.feedbackActive checks
  simpa using this

/-- The guarded path ignored runtime activity and checks once feedback
    activity was fixed: the guard was its only dependence. -/
theorem githubMultiBefore_runtime_independent_fixed_feedback (j : Job) (activity checks : Bool) :
    (githubMultiBefore { { j with runtimeActive := activity } with checksPassing := checks }).state
      = (githubMultiBefore j).state := by
  unfold githubMultiBefore approve
  by_cases hf : j.feedbackActive = true <;>
    by_cases h : j.state = .implemented <;> simp [hf, h, strictEpicDependenciesSatisfied]

theorem githubMulti_eq_approve_without_feedback (j : Job) (_h : j.feedbackActive = false) :
    githubMulti j = approve j := rfl

/-- The fix changes nothing when no feedback Workflow is active. -/
theorem githubMultiBefore_eq_approve_without_feedback (j : Job) (h : j.feedbackActive = false) :
    githubMultiBefore j = approve j := by
  simp [githubMultiBefore, h]

/-- The multi-person path never approves anything `approve` would not. -/
theorem githubMulti_approves_only_like_approve (j : Job)
    (h : (githubMulti j).state = .approved) : (approve j).state = .approved := h

end ApprovalPaths
end SyrusModel
