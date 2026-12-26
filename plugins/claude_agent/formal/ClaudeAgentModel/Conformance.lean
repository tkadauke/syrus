import ClaudeAgentModel.SessionLineage
import ClaudeAgentModel.FailureOutcome
import SyrusModel.Oracle.Protocol

/-!
# The claude_agent decisions as oracle models (formal/ORACLE.md)

Served by `claude_agent_oracle` (`ClaudeAgentModel.Oracle`). Each model's
answer is the model's own definition; `formal/regenerate-fixtures` writes
`plugins/claude_agent/formal/fixtures/<name>.json`, which the specs under
`plugins/claude_agent/spec/formal/` compare with the Ruby.
-/

namespace ClaudeAgentModel
namespace Conformance

open Lean SyrusModel.Oracle SessionLineage

/-! ## `claude_session_path`: `SessionLineage.accepted` over concrete ids

`AgentProviders::Claude#session_capture` and
`ClaudeAgent::SessionPaths.canonical_transcript_jsonl` read
`~/.claude/projects/<project>/<id>.jsonl` only for an accepted id. A concrete
id is mapped character by character onto the model's classes. -/

/-- The model's class of one character. `[A-Za-z0-9_]` is a letter (ASCII
only, as in the Ruby character class). -/
def classify (c : Char) : C :=
  if c.isAlphanum || c == '_' then .letter
  else if c == '-' then .dash
  else if c == '/' then .slash
  else if c == '.' then .dot
  else .other

structure SessionPathInput where
  session_id : String
  deriving ToJson, FromJson

structure SessionPathOutput where
  /-- The transcript path is built and read for this id. -/
  accepted : Bool
  deriving ToJson, FromJson

def sessionPathAnswer (i : SessionPathInput) : SessionPathOutput :=
  { accepted := accepted (i.session_id.toList.map classify) }

/-- One concrete character per class, plus characters only `other` covers:
a glob star, a space, a backslash and a non-ASCII letter. -/
def alphabet : List Char := ['a', 'Z', '0', '_', '-', '.', '/', '*', ' ', '\\', 'é']

/-- Every id of up to two characters over `alphabet`. -/
def shortIds : List String :=
  [""] ++ alphabet.map toString ++ alphabet.flatMap fun a => alphabet.map fun b => String.ofList [a, b]

/-- Adversarial ids: traversal, separators, glob and control characters,
non-ASCII look-alikes, real session ids and long ids. -/
def adversarialIds : List String :=
  [ "...", "./a", "../a", "../../a", "a/..", "a/../b", "a/b", "/a", "a/", "a\\b",
    "a?", "[a]", "{a,b}", "a b", " a", "a\n", "\na", "a\t", "a\r", "a\x00b",
    "aé", "ａ", "a​b", "%2e%2e", "~", "~/a", "-a", "_a", ".a", "a.", "a-", "a_",
    "a.jsonl", "S-captured", "11111111-2222-4333-8444-555555555555",
    "019e7a3c-5d2f-7b10-9c4e-2f1a6b8d0e93", "A_B-c_9",
    String.ofList (List.replicate 200 'a'), String.ofList (List.replicate 240 'a'),
    String.ofList (List.replicate 239 'a') ++ "." ]

def sessionPath : Model :=
  Model.ofFn "claude_session_path" .fixture sessionPathAnswer
    ((shortIds ++ adversarialIds).map fun s => ⟨s⟩)

structure FailureInput where
  error : String
  status : Nat
  window_status : String
  window_type : String
  deriving ToJson, FromJson
structure FailureOutput where
  outcome : String
  action : String
  deriving ToJson, FromJson
def outcomeName (fallback : String) : FailureOutcome.Outcome → String
  | .usage => "provider_usage_limit" | .auth => "provider_auth_expired"
  | .generic => if fallback == "" then "api_error" else fallback
def failureAnswer (i : FailureInput) : FailureOutput :=
  let o := FailureOutcome.classify i.error i.status i.window_status i.window_type
  { outcome := outcomeName i.error o, action := FailureOutcome.action o }
def failureOutcome : Model := Model.ofFn "claude_failure_outcome" .fixture failureAnswer [
  ⟨"authentication_failed", 0, "", ""⟩, ⟨"", 401, "", ""⟩,
  ⟨"rate_limit", 429, "rejected", "five_hour"⟩, ⟨"rate_limit", 429, "allowed", "five_hour"⟩,
  ⟨"rate_limit", 429, "rejected", "requests_per_minute"⟩ ]

/-- The claude_agent models, in fixture order. -/
def models : List Model := [sessionPath, failureOutcome]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard sessionPath.fixtureInputs.length == 133 + adversarialIds.length
-- `accepted_id_stays_in_project` on every concrete id: an accepted id has
-- no slash and no dot.
#guard (shortIds ++ adversarialIds).all fun s =>
  !(sessionPathAnswer ⟨s⟩).accepted || (!s.contains '/' && !s.contains '.')
#guard !(sessionPathAnswer ⟨".."⟩).accepted
#guard (sessionPathAnswer ⟨"11111111-2222-4333-8444-555555555555"⟩).accepted

end Conformance
end ClaudeAgentModel
