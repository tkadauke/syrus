/-!
# A Codex resume restores only this session's rollout, under this user's
# Codex home

`CodexInvocation#restore_resume_transcript` finds the rollout for a session
under `<codex_home>/sessions/**` (the home is per scope and user), sanitizes
it, and resumes from it, or starts a fresh session. It touches a path only
for a session id matching `\A[A-Za-z0-9][A-Za-z0-9._-]{0,200}\z`; the
canonical file is `rollout-<timestamp>-<id>.jsonl`, matched exactly after
the timestamp. Resume lineage (which session a Run resumes) is the same core
logic as for Claude (`ClaudeAgentModel.SessionLineage`).

Proved for every id of up to three characters over a letter, a dot, a slash,
a star and a dash: an accepted id has no path separator or glob character
and does not start with a dot, so it names a file inside the sessions tree
(`accepted_id_is_a_plain_name`), and the canonical match for one id never
selects another id's canonical file (`canonical_match_is_exact`).

Not covered: the salvage path (`noncanonical_rollout_path_for`) matches any
file ending in `<id>.jsonl`, so a different session whose id ends with this
whole id would be picked up. For Codex's 36-character UUIDs that requires
identical ids; recorded, not changed.
-/

namespace CodexAgentModel
namespace RolloutPath

inductive C where | letter | dot | slash | star | dash deriving DecidableEq, Repr

def alnum (c : C) : Bool := c == .letter
def bodyOk (c : C) : Bool := c == .letter || c == .dot || c == .dash

/-- `canonical_rollout_session_id?`. -/
def accepted : List C → Bool
  | [] => false
  | c :: cs => alnum c && cs.all bodyOk

def ids : Nat → List (List C)
  | 0 => [[]]
  | n + 1 => [] :: (ids n).flatMap fun s => [C.letter, .dot, .slash, .star, .dash].map (· :: s)

theorem accepted_id_is_a_plain_name :
    (ids 3).all (fun id => !accepted id ||
      (!id.contains .slash && !id.contains .star && id.head? != some .dot)) = true := by native_decide

/-- The canonical file name is `prefix ++ [dash] ++ id`; the glob for `id`
matches a file exactly when the part after the timestamp dash equals `id`. -/
def canonicalName (id : List C) : List C := [.letter, .dash] ++ id
def canonicalMatches (id file : List C) : Bool := file == canonicalName id

theorem canonical_match_is_exact :
    (ids 3).all (fun a => (ids 3).all fun b =>
      !(accepted a && accepted b) || !canonicalMatches a (canonicalName b) || a == b) = true := by native_decide

end RolloutPath
end CodexAgentModel
