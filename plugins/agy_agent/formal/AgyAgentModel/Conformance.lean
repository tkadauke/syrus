import AgyAgentModel.SessionPaths
import SyrusModel.Oracle.Protocol

/-!
# The agy_agent decisions as oracle models (formal/ORACLE.md)

Served by `agy_agent_oracle` (`AgyAgentModel.Oracle`). Each model's answer
is the model's own definition; `formal/regenerate-fixtures` writes
`plugins/agy_agent/formal/fixtures/<name>.json`, which the specs under
`plugins/agy_agent/spec/formal/` compare with the Ruby.
-/

namespace AgyAgentModel
namespace Conformance

open Lean SyrusModel.Oracle SessionPaths

/-! ## `agy_session_paths`: `SessionPaths.reachesPath` over concrete ids

`AgyAgent::SessionPaths` reads the canonical transcript, searches the two
conversation roots, and restores a transcript only for a valid id. A
concrete id is mapped character by character onto the model's classes. -/

/-- The model's class of one character. `[A-Za-z0-9]` is a letter (ASCII
only, as in the Ruby character class); `-` and `_` may follow it. -/
def classify (c : Char) : C :=
  if c.isAlphanum then .letter
  else if c == '.' then .dot
  else if c == '-' || c == '_' then .dash
  else if c == '/' then .slash
  else if "*?[]{}".contains c then .star
  else .other

structure SessionPathsInput where
  session_id : String
  deriving ToJson, FromJson

structure SessionPathsOutput where
  /-- The canonical transcript path is built and read. -/
  read : Bool
  /-- The conversation roots are searched for `<id>.jsonl`. -/
  search : Bool
  /-- A transcript is restored to the canonical path. -/
  restore : Bool
  deriving ToJson, FromJson

def sessionPathsAnswer (i : SessionPathsInput) : SessionPathsOutput :=
  let id := i.session_id.toList.map classify
  { read := reachesPath .read id, search := reachesPath .search id, restore := reachesPath .restore id }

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
    "a.jsonl", "a..b", "**", "11111111-2222-4333-8444-555555555555",
    "019e7a3c-5d2f-7b10-9c4e-2f1a6b8d0e93", "A_B-c.9",
    String.ofList (List.replicate 201 'a'), String.ofList (List.replicate 202 'a'),
    String.ofList (List.replicate 200 'a') ++ ".", String.ofList (List.replicate 240 'a') ]

def sessionPaths : Model :=
  Model.ofFn "agy_session_paths" .fixture sessionPathsAnswer
    ((shortIds ++ adversarialIds).map fun s => ⟨s⟩)

/-- The agy_agent models, in fixture order. -/
def models : List Model := [sessionPaths]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard sessionPaths.fixtureInputs.length == 133 + adversarialIds.length
-- `only_plain_ids_reach_a_path` on every concrete id: an id that reaches a
-- path has no slash or glob character and does not start with a dot.
#guard (shortIds ++ adversarialIds).all fun s =>
  let o := sessionPathsAnswer ⟨s⟩
  (o.read == o.search && o.search == o.restore) &&
    (!o.read || (!s.contains '/' && !s.toList.any ("*?[]{}".contains ·) && !s.startsWith "."))
#guard !(sessionPathsAnswer ⟨"../a"⟩).restore
#guard (sessionPathsAnswer ⟨"11111111-2222-4333-8444-555555555555"⟩).restore

end Conformance
end AgyAgentModel
