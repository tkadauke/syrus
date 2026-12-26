import MuseAgentModel.SessionPath
import MuseAgentModel.FailureOutcome
import SyrusModel.Oracle.Protocol

/-!
# The muse_agent decisions as oracle models (formal/ORACLE.md)

Served by `muse_agent_oracle` (`MuseAgentModel.Oracle`). Each model's
answer is the model's own definition; `formal/regenerate-fixtures` writes
`plugins/muse_agent/formal/fixtures/<name>.json`, which the specs under
`plugins/muse_agent/spec/formal/` compare with the Ruby.
-/

namespace MuseAgentModel
namespace Conformance

open Lean SyrusModel.Oracle SessionPath

/-! ## `muse_session_path`: `SessionPath.probe` and `export_` over concrete ids

`MuseInvocation` builds the activity probe's session-log glob and the
transcript export file from the session id only for an accepted id. A
concrete id is mapped character by character onto the model's classes. -/

/-- The model's class of one character. `[A-Za-z0-9]` is a letter (ASCII
only, as in the Ruby character class); `-` and `_` may follow it. -/
def classify (c : Char) : C :=
  if c.isAlphanum then .letter
  else if c == '-' || c == '_' then .dash
  else if c == '.' then .dot
  else if c == '/' then .slash
  else .other

structure SessionPathInput where
  session_id : String
  deriving ToJson, FromJson

structure SessionPathOutput where
  /-- The activity probe globs for this id's session log. -/
  probe : Bool
  /-- The transcript is exported to a file named after this id. -/
  export_file : Bool
  deriving ToJson, FromJson

def sessionPathAnswer (i : SessionPathInput) : SessionPathOutput :=
  let id := i.session_id.toList.map classify
  { probe := probe id, export_file := export_ id }

/-- One concrete character per class, plus characters only `other` covers:
a glob star, a space, a backslash and a non-ASCII letter. -/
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
    "a.jsonl", "a..b", "muse-session", "11111111-2222-4333-8444-555555555555",
    "019e7a3c-5d2f-7b10-9c4e-2f1a6b8d0e93", "A_B-c.9",
    String.ofList (List.replicate 201 'a'), String.ofList (List.replicate 202 'a'),
    String.ofList (List.replicate 200 'a') ++ ".", String.ofList (List.replicate 240 'a') ]

def sessionPath : Model :=
  Model.ofFn "muse_session_path" .fixture sessionPathAnswer
    ((shortIds ++ adversarialIds).map fun s => ⟨s⟩)

structure FailureInput where
  started : Bool
  code : String
  error_type : String
  deriving ToJson, FromJson
structure FailureOutput where
  outcome : String
  action : String
  deriving ToJson, FromJson
def outcomeName : FailureOutcome.Outcome → String
  | .usage => "provider_usage_limit" | .auth => "provider_auth_expired"
  | .neverStarted => "process_start_failed" | .generic => "run_failed"
def failureAnswer (i : FailureInput) : FailureOutput :=
  let o := FailureOutcome.classify i.started i.code i.error_type
  { outcome := outcomeName o, action := FailureOutcome.action o }
def failureOutcome : Model := Model.ofFn "muse_failure_outcome" .fixture failureAnswer [
  ⟨false, "", ""⟩, ⟨true, "quota_exhausted", ""⟩,
  ⟨true, "", "authentication_error"⟩, ⟨true, "server_error", ""⟩ ]

/-- The muse_agent models, in fixture order. -/
def models : List Model := [sessionPath, failureOutcome]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard sessionPath.fixtureInputs.length == 133 + adversarialIds.length
-- `accepted_id_is_one_plain_segment` and `probe_and_export_agree` on every
-- concrete id.
#guard (shortIds ++ adversarialIds).all fun s =>
  let o := sessionPathAnswer ⟨s⟩
  o.probe == o.export_file && (!o.probe || (!s.contains '/' && !s.startsWith "."))
#guard [".", "..", "../x", "*"].all fun s => !(sessionPathAnswer ⟨s⟩).probe
#guard (sessionPathAnswer ⟨"11111111-2222-4333-8444-555555555555"⟩).export_file

end Conformance
end MuseAgentModel
