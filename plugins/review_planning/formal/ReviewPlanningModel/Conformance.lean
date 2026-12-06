import ReviewPlanningModel.BestEffort
import SyrusModel.Oracle.Protocol

/-!
# The review-plan step as an oracle model (formal/ORACLE.md)

Served by `review_planning_oracle` (`ReviewPlanningModel.Oracle`). The answer
is `BestEffort.outcome`, `BestEffort.workflowFailed` under the step kind's
`:advance` policy, and `BestEffort.upsert` for the PR comment;
`formal/regenerate-fixtures` writes
`plugins/review_planning/formal/fixtures/review_plan_best_effort.json`, which
`plugins/review_planning/spec/formal/review_plan_best_effort_conformance_spec.rb`
compares with `ReviewPlanning::Step#call`.
-/

namespace ReviewPlanningModel
namespace Conformance

open Lean SyrusModel.Oracle BestEffort

def agentTable : List (Agent × String) :=
  [(.submits, "submits"), (.noToolCall, "no_tool_call"), (.stepFailed, "step_failed"),
   (.resumeGoneThenSubmits, "resume_gone_then_submits"), (.otherError, "other_error"), (.parks, "parks")]
instance : ToJson Agent := ⟨enumToJson agentTable⟩
instance : FromJson Agent := ⟨enumFromJson "agent" agentTable⟩

def outcomeTable : List (Outcome × String) :=
  [(.skipped, "skipped"), (.succeeded, "succeeded"), (.failedAdvanced, "failed_advanced"), (.parked, "parked")]
instance : ToJson Outcome := ⟨enumToJson outcomeTable⟩
instance : FromJson Outcome := ⟨enumFromJson "outcome" outcomeTable⟩

structure BestEffortInput where
  pr_opened : Bool
  enabled : Bool
  plan_recorded : Bool
  agent : Agent
  /-- The PR already has a comment carrying the review-plan marker. -/
  existing_comment : Bool
  deriving ToJson, FromJson

structure BestEffortOutput where
  outcome : Outcome
  /-- The workflow fails, under the step kind's `fail_policy: :advance`. -/
  workflow_failed : Bool
  /-- Review-plan comments on the PR afterwards. -/
  comments : Nat
  deriving ToJson, FromJson

/-- The agent submitted a plan in this run, so `call` posts it. -/
def submitted : Agent → Bool
  | .submits | .resumeGoneThenSubmits => true
  | _ => false

def bestEffortAnswer (i : BestEffortInput) : BestEffortOutput :=
  let m : In := ⟨i.pr_opened, i.enabled, i.plan_recorded, i.agent⟩
  let o := outcome m
  let before := if i.existing_comment then 1 else 0
  { outcome := o
    workflow_failed := workflowFailed .advance o
    comments := if o == .succeeded && submitted i.agent then upsert before else before }

/-- Every input of `BestEffort.ins`, with and without a marked comment. -/
def bestEffort : Model :=
  Model.ofFn "review_plan_best_effort" .fixture bestEffortAnswer
    (ins.flatMap fun m => [true, false].map fun c => ⟨m.prOpened, m.enabled, m.planRecorded, m.agent, c⟩)

/-- The review_planning models, in fixture order. -/
def models : List Model := [bestEffort]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard models.map (·.fixtureInputs.length) == [96]
-- No input fails the workflow, and no input leaves two comments.
#guard (ins.flatMap fun m => [true, false].map fun c => bestEffortAnswer ⟨m.prOpened, m.enabled, m.planRecorded, m.agent, c⟩).all
  fun o => !o.workflow_failed && o.comments ≤ 1
-- An opted-in run that submits adds the first comment.
#guard (bestEffortAnswer ⟨true, true, false, .submits, false⟩).comments == 1

end Conformance
end ReviewPlanningModel
