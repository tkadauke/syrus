/-!
# Auto-approval waits for a PR and for the graded commits to reach it

`AutoApprovalRule#approve_after_grader_success!` runs when a grading Step
(`grade`, `grader_collect`) succeeds, and again from the Workflow's success
(`JobLifecyclePropagation#apply_deferred_auto_approval!`).

Two production shapes approved a Job too early:

1. **No PR yet.** In the initial Workflow the grade loop runs *before*
   `summarize`, `test_plan` and `pr_open`, so the Job was approved while it
   had no PR. If `pr_open` then failed, failure propagation skipped the
   approved Job: approved, no PR, nothing working on it (`old_strands`).
   Fixed earlier: approve only with a PR.
2. **Commits not pushed yet** (F217). A follow-up Workflow (PR feedback, chat
   feedback) grades before `summarize_amend` and `push`. The Job already has
   a PR, so the rule approved it, and landing could start before the graded
   commits reached the PR. If the push then failed, failure propagation
   (`mark_failed` only leaves `running`) skipped the approved Job, which went
   on to land the head the feedback asked to change
   (`pr_only_strands_follow_up`). Fixed: approve only when no Step of the
   grader's Workflow is left to run; the Workflow's success re-evaluates.

A third decline, a pending visual-review evidence warning (NY56 B), is
modelled in `EvidenceHold.lean`; no case here has such a warning.

The decision (`approve`) is what `formal/fixtures/auto_approval.json` checks
against the Ruby. The lifecycle below checks it in both Workflow shapes.
-/

namespace SyrusModel
namespace AutoApproval

inductive J where | running | implemented | approved | failed deriving DecidableEq, Repr

def allJ : List J := [.running, .implemented, .approved, .failed]

/-- `mark_implemented!` (from running) then `approve!` (from implemented). -/
def approvable (j : J) : Bool := j = .running ∨ j = .implemented

/-- The rule as it is: a PR, and nothing of the grader's Workflow left to run. -/
def approve (pr stepsRemaining : Bool) (j : J) : J :=
  if pr ∧ ¬ stepsRemaining ∧ approvable j then .approved else j

/-- After the first fix, before F217: a PR is enough. -/
def approvePrOnly (pr : Bool) (j : J) : J := if pr ∧ approvable j then .approved else j

/-- Originally: no condition. -/
def approveOld (j : J) : J := if approvable j then .approved else j

/-! ## The lifecycle of one Workflow that grades and then publishes -/

structure S where
  job : J
  /-- The Job has a PR. -/
  pr : Bool
  /-- The graded commits are on the PR (`pr_open` or `push` done). -/
  pushed : Bool
  gradersPassed : Bool
  /-- The Workflow is still active. -/
  active : Bool
  deriving DecidableEq, Repr

inductive Rule where | old | prOnly | current deriving DecidableEq, Repr

def ruleDecision (r : Rule) (s : S) (stepsRemaining : Bool) : J :=
  match r with
  | .old => approveOld s.job
  | .prOnly => approvePrOnly s.pr s.job
  | .current => approve s.pr stepsRemaining s.job

inductive Op where
  /-- The grading Step succeeds; publishing Steps are still queued. -/
  | graderSuccess
  /-- `pr_open` or `push` succeeds. -/
  | publish
  /-- A Step after grading fails before publishing. Failure propagation
  moves only a `running` Job to `failed`. -/
  | laterStepFails
  /-- Every Step succeeded; the success re-evaluates the rule. -/
  | workflowSucceeds
  deriving DecidableEq, Repr

def step (r : Rule) (s : S) : Op → S
  | .graderSuccess =>
    if s.active then { s with gradersPassed := true, job := ruleDecision r s true } else s
  | .publish => if s.active then { s with pr := true, pushed := true } else s
  | .laterStepFails =>
    if s.active ∧ ¬ s.pushed then
      { s with active := false, job := if s.job = .running then .failed else s.job }
    else s
  | .workflowSucceeds =>
    if s.active ∧ s.pushed then
      let t : S := { s with active := false, job := if s.job = J.running then J.implemented else s.job }
      if t.gradersPassed then { t with job := ruleDecision r t false } else t
    else s

def run (r : Rule) (s : S) : List Op → S
  | [] => s
  | o :: os => run r (step r s o) os

/-- The initial Workflow: no PR yet. -/
def initial : S := ⟨.running, false, false, false, true⟩
/-- A follow-up Workflow: the PR exists, the new commits are not on it yet. -/
def followUp : S := ⟨.running, true, false, false, true⟩

/-- Approved, the graded commits never reached the PR, and nothing is left
working on it. -/
def stranded (s : S) : Bool := s.job = .approved ∧ ¬ s.pushed ∧ ¬ s.active

theorem old_strands : stranded (run .old initial [.graderSuccess, .laterStepFails]) = true := by decide

/-- F217: with only the PR check, a follow-up Workflow strands its Job. -/
theorem pr_only_strands_follow_up :
    stranded (run .prOnly followUp [.graderSuccess, .laterStepFails]) = true := by decide

/-- The PR check still protected the initial Workflow. -/
theorem pr_only_holds_for_initial :
    (run .prOnly initial [.graderSuccess, .laterStepFails]).job ≠ .approved := by decide

def ops : List Op := [.graderSuccess, .publish, .laterStepFails, .workflowSucceeds]

def seqs : Nat → List (List Op)
  | 0 => [[]]
  | n + 1 => (seqs n) ++ ((seqs n).filter (·.length = n)).flatMap fun l => ops.map (· :: l)

/-- Every operation sequence of length up to 6, from either Workflow shape:
an approved Job has a PR carrying the graded commits. -/
theorem approved_only_when_pushed :
    ([initial, followUp].all fun i =>
      (seqs 6).all fun os => let s := run .current i os; s.job ≠ .approved ∨ (s.pr ∧ s.pushed)) = true := by
  native_decide

/-- Approval is not lost: graders pass, the commits are published, the
Workflow succeeds, and the Job is approved. -/
theorem still_approves_initial :
    (run .current initial [.graderSuccess, .publish, .workflowSucceeds]).job = .approved := by decide

theorem still_approves_follow_up :
    (run .current followUp [.graderSuccess, .publish, .workflowSucceeds]).job = .approved := by decide

/-- The decision itself: approval needs a PR and no Step left to run. -/
theorem approve_needs_pr_and_nothing_left (pr remaining : Bool) (j : J) :
    approve pr remaining j = .approved → j = .approved ∨ (pr = true ∧ remaining = false) := by
  cases pr <;> cases remaining <;> cases j <;> decide

end AutoApproval
end SyrusModel
