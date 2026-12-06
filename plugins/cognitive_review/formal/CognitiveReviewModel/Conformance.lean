import CognitiveReviewModel.ReviewDebt
import CognitiveReviewModel.LineMapping
import SyrusModel.Oracle.Protocol

/-!
# The cognitive_review decisions as oracle models (formal/ORACLE.md)

Served by `cognitive_review_oracle` (`CognitiveReviewModel.Oracle`). Each
model's answer is the model's own definition; `formal/regenerate-fixtures`
writes `plugins/cognitive_review/formal/fixtures/<name>.json`, which the specs
under `plugins/cognitive_review/spec/formal/` compare with the Ruby.
-/

namespace CognitiveReviewModel
namespace Conformance

open Lean SyrusModel.Oracle

/-- The name a table gives a value (every table here is total). -/
def nameOf {α : Type} [BEq α] (table : List (α × String)) (a : α) : String :=
  ((table.find? (·.1 == a)).map (·.2)).getD ""

def decodeName {α : Type} (what : String) (table : List (α × String)) (name : String) : Except String α :=
  enumFromJson what table (toJson name)

/-! ## `review_debt`: `Note` operations, and the sidebar, rollup and diff-view debt -/

def noteStateTable : List (ReviewDebt.NoteState × String) :=
  [(.open_, "open"), (.acknowledged, "acknowledged"), (.discussed, "discussed"), (.dismissed, "dismissed")]

def opTable : List (ReviewDebt.Op × String) :=
  [(.acknowledge, "acknowledge"), (.startDiscussion, "start_discussion"),
   (.addEntry, "add_discussion_entry"), (.resubmit, "resubmit")]

def commentStateTable : List (ReviewDebt.CommentState × String) :=
  [(.draft, "draft"), (.submitted, "submitted"), (.resolved, "resolved"), (.superseded, "superseded")]

def versionTable : List (ReviewDebt.Version × String) :=
  [(.own, "own"), (.included, "included"), (.earlierUnmoved, "earlier_unmoved"),
   (.earlierMoved, "earlier_moved"), (.later, "later")]

structure CommentInput where
  /-- `DiffReviewComment#state`. -/
  state : String
  /-- The comment's diff version relative to the note's (`ReviewDebt.Version`). -/
  version : String
  /-- Same path, and the side matching the note's. -/
  same_place : Bool
  /-- The commented line is inside the note's range. -/
  in_range : Bool
  deriving ToJson, FromJson

structure ReviewDebtInput where
  /-- The note's state when it is created. -/
  note_state : String
  /-- `Note` operations applied in order, then debt is read. -/
  ops : List String
  /-- The user line comments on the note's Job. -/
  comments : List CommentInput
  deriving ToJson, FromJson

structure ReviewDebtOutput where
  /-- The note's state after the operations. -/
  final_state : String
  /-- `Note.open_for_pr_debt` (the sidebar count): `noteDebt`. -/
  sidebar_debt : Bool
  /-- `DebtRollup#open_unhandled_count`: `rollupDebt`. -/
  rollup_debt : Bool
  /-- The diff view's `open_unhandled` note prop, over `review_comments_for`
  (which drops superseded comments): `noteDebt`. -/
  diff_view_debt : Bool
  deriving ToJson, FromJson

def commentInput (c : ReviewDebt.Comment) : CommentInput :=
  ⟨nameOf commentStateTable c.state, nameOf versionTable c.version, c.samePlace, c.inRange⟩

def decodeComment (c : CommentInput) : Except String ReviewDebt.Comment := do
  pure ⟨← decodeName "comment state" commentStateTable c.state, ← decodeName "version" versionTable c.version,
    c.same_place, c.in_range⟩

def reviewDebtAnswer (i : ReviewDebtInput) : Except String ReviewDebtOutput := do
  let s ← decodeName "note state" noteStateTable i.note_state
  let ops ← i.ops.mapM (decodeName "operation" opTable)
  let cs ← i.comments.mapM decodeComment
  let s' := ReviewDebt.runOps s ops
  pure { final_state := nameOf noteStateTable s', sidebar_debt := ReviewDebt.noteDebt s' cs,
         rollup_debt := ReviewDebt.rollupDebt s' cs, diff_view_debt := ReviewDebt.noteDebt s' cs }

/-- Every note state under every sequence of up to three operations (the
domain of `handled_stays_handled`), with no comments. -/
def opCases : List ReviewDebtInput :=
  ReviewDebt.states.flatMap fun s => (ReviewDebt.seqs 3).map fun l =>
    ⟨nameOf noteStateTable s, l.map (nameOf opTable), []⟩

/-- Every note state against every single comment (state, version relation,
placement, range). -/
def commentCases : List ReviewDebtInput :=
  ReviewDebt.states.flatMap fun s => ReviewDebt.comments.map fun c =>
    ⟨nameOf noteStateTable s, [], [commentInput c]⟩

/-- An open note against every pair of in-place, in-range comments, draft or
superseded, over every version relation: one comment covering is enough. -/
def pairCases : List ReviewDebtInput :=
  let candidates := ReviewDebt.comments.filter fun c =>
    c.samePlace && c.inRange && (c.state == .draft || c.state == .superseded)
  candidates.flatMap fun a => candidates.map fun b =>
    ⟨"open", [], [commentInput a, commentInput b]⟩

def reviewDebt : Model :=
  Model.ofPartial "review_debt" .fixture reviewDebtAnswer (opCases ++ commentCases ++ pairCases)

#guard [opCases.length, commentCases.length, pairCases.length] == [340, 320, 100]
-- The three callers agree on every case (`counts_agree`).
#guard (opCases ++ commentCases ++ pairCases).all fun i =>
  match reviewDebtAnswer i with
  | .ok o => o.sidebar_debt == o.rollup_debt && o.rollup_debt == o.diff_view_debt
  | .error _ => false

/-! ## `line_mapping`: `CommentCoverage.line_unmoved?` -/

def opChar : LineMapping.Op → Char
  | .keep => 'k'
  | .del => 'd'
  | .ins => 'i'

def scriptText (es : List LineMapping.Op) : String := String.ofList (es.map opChar)

def parseScript (s : String) : Except String (List LineMapping.Op) :=
  s.toList.mapM fun
    | 'k' => pure .keep
    | 'd' => pure .del
    | 'i' => pure .ins
    | c => throw s!"unknown edit {c}; known: k, d, i"

/-- Whether both files may end without a newline and still mean the same
edit script to git: git compares a last line without a newline as different
from the same text with one, so the old and the new last line must be the same
kept line, or both changed. -/
def noNewlineOk (es : List LineMapping.Op) : Bool :=
  let trailing := es.reverse.takeWhile (· != .keep)
  !es.contains .keep || trailing.isEmpty || (trailing.contains .del && trailing.contains .ins)

/-- git omits a count of one. -/
def rangeText (start count : Nat) : String :=
  if count == 1 then toString start else s!"{start},{count}"

def noNewlineMarker : String := "\\ No newline at end of file\n"

/-- The patch text of `lines`. Positions follow the zero-count convention, so
a `\ No newline at end of file` marker follows the old file's and the new
file's last line where the patch shows it. -/
def renderFrom (oldLen newLen : Nat) (noNewline heading : Bool) :
    Option (Nat × Nat) → List LineMapping.Line → String
  | _, [] => ""
  | _, .header os oc ns nc :: rest =>
    let o := os + (if oc == 0 then 1 else 0)
    let n := ns + (if nc == 0 then 1 else 0)
    s!"@@ -{rangeText os oc} +{rangeText ns nc} @@" ++ (if heading then " def section" else "") ++ "\n" ++
      renderFrom oldLen newLen noNewline heading (some (o, n)) rest
  | pos, .ctx :: rest =>
    let (o, n) := pos.getD (0, 0)
    " kept\n" ++ (if noNewline && (o == oldLen || n == newLen) then noNewlineMarker else "") ++
      renderFrom oldLen newLen noNewline heading (some (o + 1, n + 1)) rest
  | pos, .minus :: rest =>
    let (o, n) := pos.getD (0, 0)
    "-deleted\n" ++ (if noNewline && o == oldLen then noNewlineMarker else "") ++
      renderFrom oldLen newLen noNewline heading (some (o + 1, n)) rest
  | pos, .plus :: rest =>
    let (o, n) := pos.getD (0, 0)
    "+inserted\n" ++ (if noNewline && n == newLen then noNewlineMarker else "") ++
      renderFrom oldLen newLen noNewline heading (some (o, n + 1)) rest

structure LineMappingInput where
  /-- The edit script, one of `k` (keep), `d` (delete), `i` (insert) per line. -/
  script : String
  /-- `unified0` (`git diff --unified=0`) or `full_context` (one hunk). -/
  rendering : String
  /-- Neither file ends with a newline. -/
  no_newline_at_end : Bool
  /-- Hunk headers carry a section heading after the closing `@@`. -/
  heading : Bool
  deriving ToJson, FromJson

structure LineMappingOutput where
  /-- The patch text the Ruby reads. -/
  patch : String
  /-- `unmoved` for each old line, 1 to the old file's length. -/
  unmoved : List Bool
  deriving ToJson, FromJson

def renderingLines (rendering : String) (es : List LineMapping.Op) : Except String (List LineMapping.Line) :=
  match rendering with
  | "unified0" => pure (LineMapping.unified0 es)
  | "full_context" => pure (LineMapping.fullContext es)
  | r => throw s!"unknown rendering {r.quote}; known: unified0, full_context"

def lineMappingAnswer (i : LineMappingInput) : Except String LineMappingOutput := do
  let es ← parseScript i.script
  let lines ← renderingLines i.rendering es
  if i.no_newline_at_end && !noNewlineOk es then
    throw "the files cannot both end without a newline under this edit script"
  pure { patch := renderFrom (LineMapping.oldLen es) (LineMapping.newLen es) i.no_newline_at_end i.heading none lines,
         unmoved := (List.range (LineMapping.oldLen es)).map fun k => LineMapping.unmoved es (k + 1) }

/-- Hunks at the file's start and end, adjacent hunks one kept line apart,
pure insertions and deletions, an unchanged file, a file deleted to nothing,
the zero-count misread (`before_zero_count_misread`), and files without a
final newline; each in both renderings. -/
def lineMappingBoundary : List LineMappingInput :=
  let scripts : List (String × Bool × Bool) :=
    [("ik", false, false), ("ki", false, false), ("dk", false, false), ("kd", false, true),
     ("kik", false, false), ("kdk", false, false), ("kkdkikdik", false, true), ("dkdkd", false, false),
     ("ikiki", false, false), ("dikk", false, false), ("kkdi", false, false), ("ddd", false, false),
     ("kkk", false, false), ("kdikdikdik", false, true), ("kkkkkkkiiik", false, false),
     ("kkdi", true, false), ("kik", true, true), ("ddii", true, false), ("ddd", true, false),
     ("kdik", true, false), ("kkkdddiii", true, true)]
  scripts.flatMap fun (s, nl, h) => ["unified0", "full_context"].map fun r => ⟨s, r, nl, h⟩

def drawEdit (g : Rng) : LineMapping.Op × Rng :=
  let (x, g) := g.below 4
  (if x < 2 then .keep else if x == 2 then .del else .ins, g)

/-- An edit script of 1 to 24 operations, half of them kept lines, with at
least one old line; a rendering; whether the files end without a newline
(when that keeps the script's meaning); whether headers carry a heading. -/
def drawLineMapping (g : Rng) : LineMappingInput × Rng :=
  let (len, g) := g.below 24
  let (es, g) := g.list (len + 1) drawEdit
  let es := if LineMapping.oldLen es == 0 then LineMapping.Op.keep :: es else es
  let (full, g) := g.bool
  let (nl, g) := g.bool
  let (h, g) := g.bool
  (⟨scriptText es, if full then "full_context" else "unified0", nl && noNewlineOk es, h⟩, g)

def lineMappingSample (seed count : Nat) : List LineMappingInput :=
  (Rng.list (Rng.ofSeed seed) count drawLineMapping).1

def lineMapping : Model :=
  { Model.ofPartial "line_mapping" .sampled lineMappingAnswer lineMappingBoundary with
    sample := fun seed count => (lineMappingSample seed count).map toJson
    committed := (57, 300) }

-- Every committed input has an answer.
#guard (lineMapping.fixtureCases lineMapping.fixtureInputs).toOption.isSome
-- On the committed inputs, longer than the theorems' seven operations, the
-- model's own walk of each rendering still agrees with `unmoved`.
#guard (lineMappingBoundary ++ lineMappingSample 57 300).all fun i =>
  match parseScript i.script, renderingLines i.rendering (match parseScript i.script with | .ok es => es | _ => []) with
  | .ok es, .ok lines => (List.range (LineMapping.oldLen es)).all fun k =>
      LineMapping.walk lines (k + 1) == LineMapping.unmoved es (k + 1)
  | _, _ => false
-- The rendering of the zero-count case: an insertion after line 1.
#guard (lineMappingAnswer ⟨"ki", "unified0", false, false⟩).toOption.map (·.patch) == some "@@ -1,0 +2 @@\n+inserted\n"

/-- The cognitive_review models, in fixture order. -/
def models : List Model := [lineMapping, reviewDebt]

end Conformance
end CognitiveReviewModel
