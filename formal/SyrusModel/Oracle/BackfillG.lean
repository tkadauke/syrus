import SyrusModel.StackReplayRestore
import SyrusModel.Agreement
import SyrusModel.Oracle.Protocol

/-!
# Conformance backfill: replay restore, retry enqueue

Two `fixture` models (formal/ORACLE.md). Each answer is the model's own
definition on decoded input, each fixture is every small input, and the field
names are the ones the specs under `spec/formal/` read.

* `stack_replay_restore`: `StackReplayRestore.run true` from a validated head
  on parent version 0, over every sequence of up to two pr_open passes against
  parent versions 0 to 2 with either validator outcome.
* `retry_enqueue`: `Agreement.schedule true`, whether a scheduled
  AutoRetryAttempt is left pending and whether a pending one has a driver.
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

/-- This module's models, in fixture order. -/
def backfillGModels : List Model := [stackReplayRestore, retryEnqueue]

#guard backfillGModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome

end Oracle
end SyrusModel
