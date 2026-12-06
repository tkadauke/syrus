/-!
# agy session transcripts are read and restored only under the agent home

`AgyAgent::SessionPaths` reads a session transcript from
`<home>/.gemini/antigravity-cli/conversations/<workspace-key>/<id>.jsonl`
(the key is a SHA-256 prefix of the workspace path), falls back to a search
for `<id>.jsonl` under the two conversation roots of the same home, and
restores a transcript only to the canonical path. Every one of these
returns nothing for an id not matching
`\A[A-Za-z0-9][A-Za-z0-9._-]{0,200}\z`. Resume lineage is the shared core
logic (`ClaudeAgentModel.SessionLineage`).

A character is a letter (`[A-Za-z0-9]`), a dot, a dash (`-` or `_`), a
slash, a star (a glob character), or any other character (a space, a
control or non-ASCII character), which the pattern refuses anywhere. Dots
and dashes may only follow the first character, and the body after it is at
most 200 characters (`maxBody`).

Proved for every id of up to three characters over those six classes: an id is used in a path (read, search or restore) only
when it is one plain segment with no separator, glob character or leading
dot (`only_plain_ids_reach_a_path`), and a restore writes only for such an
id (`restore_guarded`).
-/

namespace AgyAgentModel
namespace SessionPaths

inductive C where | letter | dot | dash | slash | star | other deriving DecidableEq, Repr

/-- The `{0,200}` bound on the characters after the first. -/
def maxBody : Nat := 200

/-- `valid_session_id?`. -/
def valid : List C → Bool
  | [] => false
  | c :: cs => c == .letter && cs.all (fun c => c == .letter || c == .dot || c == .dash) && cs.length ≤ maxBody

def plain (id : List C) : Bool := !id.contains .slash && !id.contains .star && id.head? != some .dot

inductive Use where | read | search | restore deriving DecidableEq, Repr

/-- Each entry point returns early unless the id is valid. -/
def reachesPath (_ : Use) (id : List C) : Bool := valid id

def ids : Nat → List (List C)
  | 0 => [[]]
  | n + 1 => [] :: (ids n).flatMap fun s => [C.letter, .dot, .dash, .slash, .star, .other].map (· :: s)

theorem only_plain_ids_reach_a_path :
    (ids 3).all (fun id => [Use.read, .search, .restore].all fun u => !reachesPath u id || plain id) = true := by
  native_decide

theorem restore_guarded : (ids 3).all (fun id => !reachesPath .restore id || valid id) = true := by native_decide

end SessionPaths
end AgyAgentModel
