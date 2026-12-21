import CoworkersModel.BackgroundRunPersistence
import CoworkersModel.GrantEscalation
import SyrusModel.Oracle.Protocol

/-!
# The coworkers decisions as oracle models (formal/ORACLE.md)

Served by `coworkers_oracle` (`CoworkersModel.Oracle`). Each model's answer
is the model's own definition; `formal/regenerate-fixtures` writes
`plugins/coworkers/formal/fixtures/<name>.json`, which the specs under
`plugins/coworkers/spec/formal/` compare with the Ruby.
-/

namespace CoworkersModel
namespace Conformance

open Lean SyrusModel.Oracle BackgroundRunPersistence

/-! ## `coworker_grant_escalation`: the three detectors and confirmation -/

open GrantEscalation

structure GrantInput where
  detector : String
  current : Nat
  target : Nat
  maximum : Nat
  escalated : Bool
  confirmed : Bool
  deriving ToJson, FromJson

structure GrantOutput where
  applied : Bool
  policy_after : Nat
  deriving ToJson, FromJson

def grantAnswer (i : GrantInput) : Except String GrantOutput := do
  if i.current > i.maximum then throw "current policy exceeds maximum"
  let before : Grant ←
    match i.detector with
    | "policy" => pure ⟨i.current, false, false⟩
    | "scope" => pure ⟨i.current, false, false⟩
    | "constraints" => pure ⟨i.current, false, false⟩
    | other => throw s!"unknown detector {other.quote}"
  let target : Grant :=
    match i.detector with
    | "policy" => ⟨i.target, false, false⟩
    | "scope" => ⟨i.target, i.escalated, false⟩
    | "constraints" => ⟨i.target, false, i.escalated⟩
    | _ => before
  let result := update { maximum := i.maximum, grant := before } ⟨target, i.confirmed⟩
  pure { applied := result.applied.length == 1, policy_after := result.grant.policy }

def grantCases : List GrantInput :=
  let ranks := [0, 2, 3]
  ["policy", "scope", "constraints"].flatMap fun detector =>
    ranks.flatMap fun current =>
      ranks.flatMap fun target =>
        (ranks.filter (current ≤ ·)).flatMap fun maximum =>
          [false, true].flatMap fun escalated => [false, true].map fun confirmed =>
            { detector, current, target, maximum, escalated, confirmed }

def grantEscalation : Model :=
  Model.ofPartial "coworker_grant_escalation" .fixture grantAnswer grantCases

/-! ## `coworker_background_persistence`: one operation from any state

`RunStep#call` (through `persist_workspace!`), `PostToChat#call` and
`PostToChat.post_failure!`, each started from a recorded merge state and
message flag, with `finalize_background!` returning a given outcome. -/

/-- `coworker_merge_state` values. -/
def recordTable : List (Merge × String) :=
  [(.merged, "merged"), (.pendingResolution, "pending_resolution"), (.conflict, "conflict"),
   (.unavailable, "unavailable"), (.failed, "failed")]

/-- What `finalize_background!` does: return an outcome, or (`failed`) raise
a push `GitError`. -/
def outcomeTable : List (Merge × String) :=
  [(.merged, "merged"), (.pendingResolution, "pending_resolution"), (.conflict, "conflict"),
   (.unavailable, "unavailable"), (.failed, "git_error")]

def name {α : Type} [BEq α] (table : List (α × String)) (a : α) : String :=
  ((table.find? (·.1 == a)).map (·.2)).getD ""

structure PersistenceInput where
  /-- `persist` (`RunStep#call`), `post_success` (`PostToChat#call`) or
  `post_failure` (`PostToChat.post_failure!`). -/
  op : String
  /-- `coworker_merge_state` before the operation; `none` when unset. -/
  record : Option String
  /-- `coworker_chat_message_id` is already set. -/
  message_posted : Bool
  /-- What `finalize_background!` would do if called. -/
  outcome : String
  /-- The run's claimed paths check out (`persist` only). -/
  claims_ok : Bool
  deriving ToJson, FromJson

structure PersistenceOutput where
  /-- `coworker_merge_state` after the operation. -/
  record_after : Option String
  /-- `finalize_background!` was called. -/
  finalized : Bool
  /-- Chat messages the operation posted. -/
  posted : Nat
  /-- `persist` only: whether the step succeeded. -/
  succeeded : Option Bool
  deriving ToJson, FromJson

def persistenceAnswer (i : PersistenceInput) : Except String PersistenceOutput := do
  let record ← match i.record with
    | none => pure none
    | some r => some <$> enumFromJson "merge state" recordTable (toJson r)
  let o ← enumFromJson "outcome" outcomeTable (toJson i.outcome)
  let s : S := ⟨record, 0, if i.message_posted then 1 else 0, i.message_posted⟩
  let (s', succeeded) ← match i.op with
    | "persist" => let (s', ok) := persist s o i.claims_ok; pure (s', some ok)
    | "post_success" => pure (postSuccess s o, none)
    | "post_failure" => pure (postFailure s o, none)
    | other => throw s!"unknown op {other.quote}"
  pure { record_after := s'.record.map (name recordTable), finalized := s'.finalizes > 0,
         posted := s'.messages - s.messages, succeeded }

def recordOptions : List (Option String) := none :: allMerges.map fun m => some (name recordTable m)

/-- `persist` over every record, outcome (a push error included) and claims
verdict; each post over every record, every outcome `finalize_background!`
returns, and whether the message was already posted. -/
def persistenceCases : List PersistenceInput :=
  (recordOptions.flatMap fun r => allMerges.flatMap fun o => [true, false].map fun c =>
    { op := "persist", record := r, message_posted := false, outcome := name outcomeTable o, claims_ok := c }) ++
  (["post_success", "post_failure"].flatMap fun op => recordOptions.flatMap fun r =>
    (allMerges.filter (· != .failed)).flatMap fun o => [false, true].map fun p =>
      { op, record := r, message_posted := p, outcome := name outcomeTable o, claims_ok := true })

def persistence : Model :=
  Model.ofPartial "coworker_background_persistence" .fixture persistenceAnswer persistenceCases

/-- The coworkers models, in fixture order. -/
def models : List Model := [persistence, grantEscalation]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard models.map (·.fixtureInputs.length) == [6 * 5 * 2 + 2 * 6 * 4 * 2, 3 * 18 * 2 * 2]
/-- One operation's answer, for the checks below. -/
def ask (op : String) (record : Option String) (outcome : String) : Option Json :=
  (persistence.answer (toJson ({ op, record, message_posted := false, outcome, claims_ok := true } : PersistenceInput))).toOption

def expect (record_after : Option String) (finalized : Bool) (posted : Nat) (succeeded : Option Bool) : Option Json :=
  some (toJson ({ record_after, finalized, posted, succeeded } : PersistenceOutput))

-- The production retry: a failed record is forgotten and the new output finalized.
#guard ask "persist" (some "failed") "merged" == expect (some "merged") true 0 (some true)
-- The failure post never merges after a persistence failure.
#guard ask "post_failure" (some "failed") "merged" == expect (some "failed") false 1 none
-- A conflict waiting for resolution posts nothing.
#guard ask "post_success" none "pending_resolution" == expect (some "pending_resolution") true 0 none
#guard (ask "rerun" none "merged").isNone

end Conformance
end CoworkersModel
