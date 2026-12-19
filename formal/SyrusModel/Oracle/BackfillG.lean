import SyrusModel.StackReplayRestore
import SyrusModel.Agreement
import SyrusModel.IssueIngestion
import SyrusModel.ExecutionRouting
import SyrusModel.Oracle.Protocol

/-!
# Conformance backfill: replay restore, retry enqueue, issue ingestion, routing

Four `fixture` models (formal/ORACLE.md). Each answer is the model's own
definition on decoded input, each fixture is every small input, and the field
names are the ones the specs under `spec/formal/` read.

* `stack_replay_restore`: `StackReplayRestore.run true` from a validated head
  on parent version 0, over every sequence of up to two pr_open passes against
  parent versions 0 to 2 with either validator outcome.
* `retry_enqueue`: `Agreement.schedule true`, whether a scheduled
  AutoRetryAttempt is left pending and whether a pending one has a driver.
* `issue_ingestion`: `IssueIngestion.run true` over each of the six
  interleavings of two polls of one new issue.
* `execution_routing`: `ExecutionRouting.route` over every list of up to three
  provider answers, fail-closed or not.
-/

namespace SyrusModel
namespace Oracle

open Lean

/-! ## `stack_replay_restore`: `StackBaseFreshness#ensure_fresh!` -/

deriving instance ToJson, FromJson for StackReplayRestore.Tree

structure StackReplayPass where
  /-- The parent version the pass fetches as the live parent head. -/
  parent : Nat
  /-- What post-rebase validation answers if this pass replays. -/
  validates : Bool
  deriving ToJson, FromJson

structure StackReplayInput where
  /-- pr_open passes in order, from the initial head: validated, on version 0. -/
  passes : List StackReplayPass
  deriving ToJson, FromJson

structure StackReplayOutput where
  /-- Per pass, the published tree, or none when the pass raised. -/
  published : List (Option StackReplayRestore.Tree)
  /-- The checked-out tree after the last pass. -/
  head : StackReplayRestore.Tree
  deriving ToJson, FromJson

def stackReplayAnswer (i : StackReplayInput) : StackReplayOutput :=
  let (head, outcomes) :=
    StackReplayRestore.run true ⟨0, true⟩ (i.passes.map fun p => (p.parent, p.validates))
  { published := outcomes.map fun
      | .published t => some t
      | .raised => none
    head }

def stackReplayPasses : List StackReplayPass :=
  [0, 1, 2].flatMap fun p => [true, false].map fun v => ⟨p, v⟩

/-- Every sequence of up to two passes. -/
def stackReplayInputs : List StackReplayInput :=
  ⟨[]⟩ :: (stackReplayPasses.map fun a => ⟨[a]⟩) ++
    stackReplayPasses.flatMap fun a => stackReplayPasses.map fun b => ⟨[a, b]⟩

def stackReplayRestore : Model :=
  Model.ofFn "stack_replay_restore" .fixture stackReplayAnswer stackReplayInputs

#guard stackReplayRestore.fixtureInputs.length == 43
-- The regression: a failed replay is restored, so the rerun replays and validates again.
#guard (stackReplayAnswer ⟨[⟨1, false⟩, ⟨1, true⟩]⟩).published == [none, some ⟨1, true⟩]
-- `published_validated`, on every fixture case.
#guard stackReplayInputs.all fun i =>
  let o := stackReplayAnswer i
  o.head.validated && o.published.all fun t => t.all StackReplayRestore.Tree.validated

/-! ## `retry_enqueue`: `AutoRetryAttempt#enqueue_retry_job!` -/

structure RetryEnqueueInput where
  /-- The queue accepts the AutoRetryJob (`perform_later` answers truthy). -/
  accepted : Bool
  deriving ToJson, FromJson

structure RetryEnqueueOutput where
  /-- The attempt is still pending. -/
  pending : Bool
  /-- `Agreement.Driven`: a pending attempt has a job that will run it. -/
  driven : Bool
  deriving ToJson, FromJson

def retryEnqueueAnswer (i : RetryEnqueueInput) : RetryEnqueueOutput :=
  match Agreement.schedule true i.accepted with
  | .pending d => { pending := true, driven := d }
  | _ => { pending := false, driven := true }

def retryEnqueue : Model :=
  Model.ofFn "retry_enqueue" .fixture retryEnqueueAnswer [⟨true⟩, ⟨false⟩]

-- An unaccepted enqueue skips the attempt; an accepted one is driven.
#guard !(retryEnqueueAnswer ⟨false⟩).pending
#guard (retryEnqueueAnswer ⟨true⟩).driven

/-! ## `issue_ingestion`: `InputSources::Github#poll!` (`ingest`, `create_issue_job_once`) -/

structure IngestionEvent where
  /-- Which of the two polls, 0 or 1. -/
  poll : Nat
  /-- `"snapshot"`: the poll reads its existing Jobs. `"create"`: it ingests the issue. -/
  event : String
  deriving ToJson, FromJson

structure IssueIngestionInput where
  events : List IngestionEvent
  deriving ToJson, FromJson

structure IssueIngestionOutput where
  /-- Jobs for the issue after both polls. -/
  jobs : Nat
  deriving ToJson, FromJson

def ingestionEventOf (e : IngestionEvent) : Except String IssueIngestion.Ev :=
  if h : e.poll < 2 then
    match e.event with
    | "snapshot" => pure (.snapshot ⟨e.poll, h⟩)
    | "create" => pure (.create ⟨e.poll, h⟩)
    | other => throw s!"unknown event {other.quote}"
  else throw s!"poll {e.poll} out of range"

def ingestionEventToJson : IssueIngestion.Ev → IngestionEvent
  | .snapshot p => ⟨p.val, "snapshot"⟩
  | .create p => ⟨p.val, "create"⟩

def issueIngestionAnswer (i : IssueIngestionInput) : Except String IssueIngestionOutput := do
  let es ← i.events.mapM ingestionEventOf
  pure { jobs := (IssueIngestion.run true IssueIngestion.init es).jobs }

def issueIngestion : Model :=
  Model.ofPartial "issue_ingestion" .fixture issueIngestionAnswer
    (IssueIngestion.interleavings.map fun es => ⟨es.map ingestionEventToJson⟩)

#guard issueIngestion.fixtureInputs.length == 6
-- `issue_gets_a_job` and `at_most_one_job`: every interleaving ends with one Job.
#guard IssueIngestion.interleavings.all fun es =>
  (issueIngestionAnswer ⟨es.map ingestionEventToJson⟩).toOption.map (·.jobs) == some 1

/-! ## `execution_routing`: `Execution::Router#run` (`backend_for`, `authorize!`) -/

def routingAnswerTable : List (ExecutionRouting.Ans × String) :=
  [(.yes, "available"), (.no, "unavailable"), (.dbError, "database_error"), (.otherError, "other_error")]
instance : ToJson ExecutionRouting.Ans := ⟨enumToJson routingAnswerTable⟩
instance : FromJson ExecutionRouting.Ans := ⟨enumFromJson "provider answer" routingAnswerTable⟩

structure ExecutionRoutingInput where
  /-- The request's workload policy is fail-closed. -/
  fail_closed : Bool
  /-- Each enabled `:execution_backend` provider's `available_for?`, in registry order. -/
  providers : List ExecutionRouting.Ans
  deriving ToJson, FromJson

structure ExecutionRoutingOutput where
  /-- `"provider"`, `"local"`, `"backend_unavailable"` or `"provider_error"`. -/
  outcome : String
  /-- The chosen provider's index, for `"provider"`. -/
  provider : Option Nat
  /-- The location `authorize!` gates: `"host"` for local, `"container"` for a
  provider, none when routing raised. -/
  location : Option String
  deriving ToJson, FromJson

def executionRoutingAnswer (i : ExecutionRoutingInput) : ExecutionRoutingOutput :=
  match ExecutionRouting.route i.fail_closed i.providers 0 with
  | .provider n => ⟨"provider", some n, some "container"⟩
  | .local => ⟨"local", none, some "host"⟩
  | .raiseUnavailable => ⟨"backend_unavailable", none, none⟩
  | .raiseOther => ⟨"provider_error", none, none⟩

def executionRouting : Model :=
  Model.ofFn "execution_routing" .fixture executionRoutingAnswer
    ([true, false].flatMap fun fc => (ExecutionRouting.lists 3).map fun l => ⟨fc, l⟩)

#guard executionRouting.fixtureInputs.length == 170
-- `fail_closed_never_local`.
#guard (ExecutionRouting.lists 3).all fun l => (executionRoutingAnswer ⟨true, l⟩).location != some "host"

/-- This module's models, in fixture order. -/
def backfillGModels : List Model := [stackReplayRestore, retryEnqueue, issueIngestion, executionRouting]

#guard backfillGModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome

end Oracle
end SyrusModel
