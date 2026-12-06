import SyrusModel.StackConflictRecovery
import SyrusModel.Oracle.Protocol

/-!
# Conformance backfill: stack-base conflict and validation recovery

One `fixture` model (formal/ORACLE.md). The answer is the model's own
definition on decoded input, the fixture is every small input, and the field
names are the ones `spec/formal/stack_conflict_recovery_conformance_spec.rb`
reads.

* `stack_conflict_recovery`: one run of pr_open's stack-base recovery.
  `trigger` is what the first pr_open's replay onto the restacked parent hit:
  `"conflict"` answers `StackConflictRecovery.after`, `"validation"` (a clean
  replay whose combined tree fails post-rebase validation) answers
  `StackConflictRecovery.validationAfter`. `agentResolves` is the agent's
  answer to a conflicting replay, `gradeLoopPasses` the grade loop's verdict
  (`validates` / `repairs`), and `parentMovesAgain` whether the parent moves
  into a fresh conflict before the trailing pr_open. A validation world never
  asks the agent, so both of its `agentResolves` values answer the same.
-/

namespace SyrusModel
namespace Oracle

open Lean

/-! ## `stack_conflict_recovery`: pr_open's Try branch, end to end -/

def stackOutcomeTable : List (StackConflictRecovery.Outcome × String) :=
  [(.published, "published"), (.failedFinal, "failed_final"), (.budgetExhausted, "budget_exhausted")]
instance stackOutcomeToJson : ToJson StackConflictRecovery.Outcome := ⟨enumToJson stackOutcomeTable⟩
instance stackOutcomeFromJson : FromJson StackConflictRecovery.Outcome :=
  ⟨enumFromJson "stack recovery outcome" stackOutcomeTable⟩

structure StackRecoveryInput where
  /-- `"conflict"` or `"validation"`: what the first pr_open's replay hit. -/
  trigger : String
  agentResolves : Bool
  gradeLoopPasses : Bool
  parentMovesAgain : Bool
  deriving ToJson, FromJson

structure StackRecoveryOutput where
  outcome : StackConflictRecovery.Outcome
  /-- pr_open attempts the run makes. -/
  prOpens : Nat
  deriving ToJson, FromJson, BEq

def stackRecoveryAnswer (i : StackRecoveryInput) : StackRecoveryOutput :=
  let (outcome, prOpens) :=
    if i.trigger == "validation" then
      StackConflictRecovery.validationAfter ⟨i.gradeLoopPasses, i.parentMovesAgain⟩
    else
      StackConflictRecovery.after ⟨i.agentResolves, i.gradeLoopPasses, i.parentMovesAgain⟩
  { outcome, prOpens }

def stackRecoveryInputs : List StackRecoveryInput :=
  ["conflict", "validation"].flatMap fun t =>
    [true, false].flatMap fun a => [true, false].flatMap fun v => [true, false].map fun p => ⟨t, a, v, p⟩

def stackConflictRecovery : Model :=
  Model.ofFn "stack_conflict_recovery" .fixture stackRecoveryAnswer stackRecoveryInputs

#guard stackConflictRecovery.fixtureInputs.length == 16
-- `after_resolved_publishes` and `validation_after_repaired_publishes`.
#guard (stackRecoveryAnswer ⟨"conflict", true, true, false⟩).outcome == .published
#guard (stackRecoveryAnswer ⟨"validation", false, true, false⟩).outcome == .published
-- `after_terminates` and `validation_after_terminates`, on every fixture case.
#guard stackRecoveryInputs.all fun i =>
  let o := stackRecoveryAnswer i
  o.prOpens ≤ 2 && o.outcome != .budgetExhausted
-- A validation world never asks the agent.
#guard stackRecoveryInputs.all fun i =>
  i.trigger != "validation" || stackRecoveryAnswer i == stackRecoveryAnswer { i with agentResolves := !i.agentResolves }

/-- The core models this module serves. -/
def backfillLModels : List Model := [stackConflictRecovery]

end Oracle
end SyrusModel
