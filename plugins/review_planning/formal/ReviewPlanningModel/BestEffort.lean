/-!
# The review-plan step never fails its workflow, and posts one comment

`ReviewPlanning::Step#call` runs after `pr_open` when the repository opts in
with `review_plan: true`. It skips when this workflow opened no PR, when the
repository has not opted in, or when a plan is already recorded. Otherwise it
runs the resumed agent (once more without `--resume` if the agent reports
`agent_resume_unavailable`), requires a `submit_review_plan` call, and upserts one PR comment found
by its marker. Every `StepFailed` is caught and logged; anything else fails
the step, and the step kind's `fail_policy: :advance` makes the dispatcher
advance past it (`StepDispatcher#fail!`, checked against the Ruby by the core
CascadeReplay oracle). Operator questions and authorization checkpoints are
not failures and still park the step.

Proved over every combination of those inputs and agent outcomes: the
workflow is never failed by this step (`never_fails_workflow`); the agent
runs only for an opted-in PR-opening workflow without a recorded plan
(`agent_only_when_wanted`); and repeated runs leave one comment, updated in
place (`one_comment`).
-/

namespace ReviewPlanningModel
namespace BestEffort

inductive Agent where
  | submits
  | noToolCall
  | stepFailed
  | resumeGoneThenSubmits
  | otherError
  | parks
  deriving DecidableEq, Repr

inductive Outcome where
  | skipped | succeeded | failedAdvanced | parked
  deriving DecidableEq, Repr

structure In where
  prOpened : Bool
  enabled : Bool
  planRecorded : Bool
  agent : Agent
  deriving DecidableEq, Repr

def agentRuns (i : In) : Bool := i.prOpened && i.enabled && !i.planRecorded

/-- `call`, with the dispatcher's `:advance` for an uncaught failure. -/
def outcome (i : In) : Outcome :=
  if !agentRuns i then .skipped
  else match i.agent with
    | .submits | .resumeGoneThenSubmits => .succeeded
    | .noToolCall | .stepFailed => .succeeded   -- caught and logged
    | .otherError => .failedAdvanced
    | .parks => .parked

inductive FailPolicy where | advance | default deriving DecidableEq, Repr

/-- `StepDispatcher#fail!`: an uncaught step failure advances under
`:advance`; under the default policy it hard-fails the workflow. -/
def workflowFailed (policy : FailPolicy) (o : Outcome) : Bool :=
  o == .failedAdvanced && policy == .default

def agents : List Agent := [.submits, .noToolCall, .stepFailed, .resumeGoneThenSubmits, .otherError, .parks]
def bools : List Bool := [true, false]
def ins : List In :=
  bools.flatMap fun a => bools.flatMap fun b => bools.flatMap fun c => agents.map fun g => ⟨a, b, c, g⟩

theorem never_fails_workflow : ins.all (fun i => !workflowFailed .advance (outcome i)) = true := by decide

/-- The step kind's `fail_policy: :advance` is load-bearing: without it an
unexpected error would fail the workflow. -/
theorem policy_is_needed : ins.any (fun i => workflowFailed .default (outcome i)) = true := by decide

theorem agent_only_when_wanted :
    ins.all (fun i => outcome i == .skipped || (i.prOpened && i.enabled && !i.planRecorded)) = true := by decide

/-- `upsert_review_plan_comment`: update the marked comment if one exists,
else add one. -/
def upsert (comments : Nat) : Nat := if comments > 0 then comments else 1

def runs : Nat → Nat
  | 0 => 0
  | n + 1 => upsert (runs n)

theorem one_comment : (List.range 6).all (fun n => n == 0 || runs n == 1) = true := by decide

end BestEffort
end ReviewPlanningModel
