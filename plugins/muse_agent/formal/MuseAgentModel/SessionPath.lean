/-!
# Muse session ids never name a path outside their directory (F240)

`MuseInvocation` builds two paths from a session id: the activity probe's
glob `<sessions>/*/*/*/<id>/session.jsonl` and the transcript export file
`<transcript_dir>/muse-<id>-<policy>.jsonl`. The probe accepted any id
matching `\A[0-9A-Za-z._-]+\z`, which includes `.` and `..` (a `..`
segment climbs a directory), and the export did not check the id at all
(`before_unsafe_ids`). The pattern is now the Codex/agy one
(`\A[A-Za-z0-9][A-Za-z0-9._-]{0,200}\z`) and the export checks it too.

A character is a letter (`[A-Za-z0-9]`), a dot, a slash, a dash (`-` or
`_`, allowed after the first character), or any other character (a space, a
glob, control or non-ASCII character), which the pattern refuses anywhere.
The body after the first character is at most 200 characters (`maxBody`).

Proved for every id of up to three characters over those five classes: an accepted id has no path separator and does not start
with a dot, so it is never `.`, `..` or a multi-segment path
(`accepted_id_is_one_plain_segment`), and both path builders accept exactly
the same ids (`probe_and_export_agree`).
-/

namespace MuseAgentModel
namespace SessionPath

inductive C where | letter | dot | slash | dash | other deriving DecidableEq, Repr

/-- The `{0,200}` bound on the characters after the first. -/
def maxBody : Nat := 200

/-- The pattern now. -/
def accepted : List C → Bool
  | [] => false
  | c :: cs => c == .letter && cs.all (fun c => c != .slash && c != .other) && cs.length ≤ maxBody

/-- The probe pattern before: any non-empty run of letters, dots and dashes. -/
def acceptedBefore (id : List C) : Bool := !id.isEmpty && id.all fun c => c != .slash && c != .other

/-- The export before: no check. -/
def exportBefore (_ : List C) : Bool := true

def probe (id : List C) : Bool := accepted id
def export_ (id : List C) : Bool := accepted id

def ids : Nat → List (List C)
  | 0 => [[]]
  | n + 1 => [] :: (ids n).flatMap fun s => [C.letter, .dot, .slash, .dash, .other].map (· :: s)

theorem accepted_id_is_one_plain_segment :
    (ids 3).all (fun id => !accepted id ||
      (!id.contains .slash && id.head? != some .dot && id != [.dot] && id != [.dot, .dot])) = true := by
  native_decide

theorem probe_and_export_agree : (ids 3).all (fun id => probe id == export_ id) = true := by native_decide

theorem before_unsafe_ids :
    acceptedBefore [.dot, .dot] = true ∧ exportBefore [.dot, .dot, .slash, .letter] = true := by decide

end SessionPath
end MuseAgentModel
