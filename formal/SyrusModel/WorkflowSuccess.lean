/-!
# Workflow success

This models `StepDispatcher#finish_workflow!` and the three Workflow decisions
it calls. A Step is reduced to the facts those methods read: its terminal
state, whether retry handling superseded its terminal outcome, whether the
retry-until marker superseded it as a barrier, whether its kind is a retry
barrier, whether that kind's failure policy permits the dispatcher to
continue, and whether a declared Try branch handled its failure. Ruby
deliberately has two supersession predicates: a manual grade
loop restart supersedes terminal outcome selection but does not clear a retry
barrier.

The theorem is over lists of every length, not a bounded search. Publication
and live-descendant checks are facts because they do not inspect Step outcome
ordering; the conformance fixture drives every short-circuit of the Ruby
publication method.
-/

namespace SyrusModel
namespace WorkflowSuccess

inductive State | succeeded | failed | cancelled | skipped | other
  deriving DecidableEq, Repr

structure Step where
  state : State
  terminalSuperseded : Bool
  barrierSuperseded : Bool
  barrier : Bool
  advancesOnFailure : Bool
  handledByTryBranch : Bool
  deriving DecidableEq, Repr

def latestRelevant? (s : Step) : Bool := !s.terminalSuperseded

def unclearedBarrier (steps : List Step) : Bool :=
  steps.any fun s => !s.barrierSuperseded && s.barrier && s.state != .succeeded

def disallowedFailure (steps : List Step) : Bool :=
  steps.any fun s =>
    latestRelevant? s && s.state == .failed && !s.advancesOnFailure && !s.handledByTryBranch

def terminalRelevant? (s : Step) : Bool :=
  latestRelevant? s && (s.state != .skipped || s.advancesOnFailure)

def terminalStep (steps : List Step) : Option Step :=
  steps.reverse.find? terminalRelevant?

inductive Outcome | succeeded | failed | unfinished
  deriving DecidableEq, Repr

/-- The old Ruby decision, kept as the reachable counterexample requested by
the issue. It considered only the last relevant Step and retry barriers. -/
def terminalOutcomeBefore (steps : List Step) : Outcome :=
  if unclearedBarrier steps then .failed
  else match terminalStep steps with
    | some s => match s.state with
      | .succeeded => .succeeded
      | .skipped => if s.advancesOnFailure then .succeeded else .unfinished
      | .failed | .cancelled => .failed
      | .other => .unfinished
    | none => .unfinished

def terminalOutcome (steps : List Step) : Outcome :=
  if unclearedBarrier steps || disallowedFailure steps then .failed
  else terminalOutcomeBefore steps

inductive Finish | wait | hardFail | succeed | unchanged
  deriving DecidableEq, Repr

def finish (liveDescendants publicationMissing maySucceed : Bool) (steps : List Step) : Finish :=
  if liveDescendants then .wait
  else if unclearedBarrier steps || publicationMissing then .hardFail
  else if terminalOutcome steps == .failed then .hardFail
  else if terminalOutcome steps != .succeeded then .unchanged
  else if maySucceed then .succeed
  else .unchanged

def beforeCounterexample : List Step :=
  [⟨.failed, false, false, false, false, false⟩,
   ⟨.succeeded, false, false, false, false, false⟩]

theorem before_default_failure_succeeds :
    terminalOutcomeBefore beforeCounterexample = .succeeded := by decide

/-- A Workflow that succeeds has a semantically successful last relevant Step
(succeeded, or skipped under an advancing kind policy), clear retry barriers,
and no non-superseded failed Step for which both the kind policy and a
materialized Try branch refuse continuation. This holds for lists of every
length and all input facts. -/
theorem success_requires_safe_descendants
    (live publication may : Bool) (steps : List Step)
    (h : finish live publication may steps = .succeed) :
    unclearedBarrier steps = false ∧
    disallowedFailure steps = false ∧
    (terminalStep steps).map (fun s => s.state == .succeeded || (s.state == .skipped && s.advancesOnFailure)) = some true := by
  cases live <;> cases publication <;> cases may <;>
    cases hb : unclearedBarrier steps <;> cases hd : disallowedFailure steps <;>
      cases ht : terminalStep steps with
      | none => simp_all [finish, terminalOutcome, terminalOutcomeBefore]
      | some s =>
          cases hs : s.state <;> cases ha : s.advancesOnFailure <;>
            simp_all [finish, terminalOutcome, terminalOutcomeBefore]

end WorkflowSuccess
end SyrusModel
