import CodexAgentModel.RolloutPath
import CodexAgentModel.FailureOutcome
import SyrusModel.Oracle.Protocol

/-!
# The codex_agent decisions as oracle models (formal/ORACLE.md)

Served by `codex_agent_oracle` (`CodexAgentModel.Oracle`). Each model's
answer is the model's own definition; `formal/regenerate-fixtures` writes
`plugins/codex_agent/formal/fixtures/<name>.json`, which the specs under
`plugins/codex_agent/spec/formal/` compare with the Ruby.
-/

namespace CodexAgentModel
namespace Conformance

open Lean SyrusModel.Oracle RolloutPath

/-! ## `codex_rollout_path`: `RolloutPath.accepted` over concrete ids

`CodexInvocation#restore_resume_transcript` finds, restores and resumes a
rollout only for an accepted id; for any other id it starts a fresh Codex
session. A concrete id is mapped character by character onto the model's
classes. -/

/-- The model's class of one character. `[A-Za-z0-9]` is a letter (ASCII
only, as in the Ruby character class); `-` and `_` may follow it. -/
def classify (c : Char) : C :=
  if c.isAlphanum then .letter
  else if c == '-' || c == '_' then .dash
  else if c == '.' then .dot
  else if c == '/' then .slash
  else if "*?[]{}".contains c then .star
  else .other

structure RolloutPathInput where
  session_id : String
  deriving ToJson, FromJson

structure RolloutPathOutput where
  /-- The rollout is restored under its canonical name and resumed. -/
  accepted : Bool
  deriving ToJson, FromJson

def rolloutPathAnswer (i : RolloutPathInput) : RolloutPathOutput :=
  { accepted := accepted (i.session_id.toList.map classify) }

/-- One concrete character per class, plus characters only `other` covers:
a space, a backslash and a non-ASCII letter. -/
def alphabet : List Char := ['a', 'Z', '0', '_', '-', '.', '/', '*', ' ', '\\', 'é']

/-- Every id of up to two characters over `alphabet`. -/
def shortIds : List String :=
  [""] ++ alphabet.map toString ++ alphabet.flatMap fun a => alphabet.map fun b => String.ofList [a, b]

/-- Adversarial ids: traversal, separators, glob and control characters,
non-ASCII look-alikes, real session ids, and ids at and past the length
bound. -/
def adversarialIds : List String :=
  [ "...", "./a", "../a", "../../a", "a/..", "a/../b", "a/b", "/a", "a/", "a\\b",
    "a?", "[a]", "{a,b}", "a b", " a", "a\n", "\na", "a\t", "a\r", "a\x00b",
    "aé", "ａ", "a​b", "%2e%2e", "~", "~/a", "-a", "_a", ".a", "a.", "a-", "a_",
    "a.jsonl", "a..b", "019e-test", "11111111-2222-4333-8444-555555555555",
    "019e7a3c-5d2f-7b10-9c4e-2f1a6b8d0e93", "A_B-c.9",
    String.ofList (List.replicate 201 'a'), String.ofList (List.replicate 202 'a'),
    String.ofList (List.replicate 200 'a') ++ ".", String.ofList (List.replicate 240 'a') ]

def rolloutPath : Model :=
  Model.ofFn "codex_rollout_path" .fixture rolloutPathAnswer
    ((shortIds ++ adversarialIds).map fun s => ⟨s⟩)

structure FailureInput where
  code : String
  status : Nat
  prior : String
  incoming : String
  deriving ToJson, FromJson

structure FailureOutput where
  outcome : String
  action : String
  deriving ToJson, FromJson

def outcomeName : FailureOutcome.Outcome → String
  | .usage => "provider_usage_limit" | .auth => "provider_auth_expired"
  | .serverError => "server_error" | .generic => "turn_failed"

def failureAnswer (i : FailureInput) : FailureOutput :=
  let classified := FailureOutcome.classify i.code i.status
  let prior := if i.prior == "provider_auth_expired" then FailureOutcome.Outcome.auth else if i.prior == "provider_usage_limit" then .usage else .generic
  let incoming := if i.incoming == "generic" then .generic else classified
  let outcome := FailureOutcome.merge prior incoming
  { outcome := outcomeName outcome, action := FailureOutcome.action outcome }

def failureOutcome : Model := Model.ofFn "codex_failure_outcome" .fixture failureAnswer [
  ⟨"token_expired", 0, "", "structured"⟩, ⟨"", 401, "", "structured"⟩,
  ⟨"usage_limit_reached", 0, "", "structured"⟩, ⟨"server_error", 500, "", "structured"⟩,
  ⟨"", 0, "provider_auth_expired", "generic"⟩ ]

/-- The codex_agent models, in fixture order. -/
def models : List Model := [rolloutPath, failureOutcome]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard rolloutPath.fixtureInputs.length == 133 + adversarialIds.length
-- `accepted_id_is_a_plain_name` on every concrete id: an accepted id has no
-- slash or glob character and does not start with a dot.
#guard (shortIds ++ adversarialIds).all fun s =>
  !(rolloutPathAnswer ⟨s⟩).accepted ||
    (!s.contains '/' && !s.toList.any ("*?[]{}".contains ·) && !s.startsWith ".")
#guard (rolloutPathAnswer ⟨String.ofList (List.replicate 201 'a')⟩).accepted
#guard !(rolloutPathAnswer ⟨String.ofList (List.replicate 202 'a')⟩).accepted
#guard !(rolloutPathAnswer ⟨"../bad-session"⟩).accepted

end Conformance
end CodexAgentModel
