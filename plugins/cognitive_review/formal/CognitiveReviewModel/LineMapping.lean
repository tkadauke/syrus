/-!
# Reading "the line did not move" off a unified diff

`CommentCoverage.line_unmoved?(patch, line)` decides, from the patch of one
path between two diff versions, whether old line `line` survives unchanged at
the same number (NY57 C: only then does a comment on the earlier version
cover a note on the later one).

The meaning is the edit script the patch renders: walking the old file, a kept
line advances both numbers, a deleted line only the old one, an inserted line
only the new one; old line `L` did not move when it is kept and its new number
is `L` (`unmoved`).

The Ruby only sees the rendering. Proved for every edit script of up to seven
operations and every old line: the Ruby walk agrees with `unmoved` on the
zero-context rendering git produces with `--unified=0` (one hunk per run of
changes, with git's zero-count header convention) and on a rendering with the
whole file as context (`walk_agrees_unified0`, `walk_agrees_full_context`).
Ignoring the zero-count convention would misplace every insertion
(`before_zero_count_misread`).
-/

namespace CognitiveReviewModel
namespace LineMapping

inductive Op where | keep | del | ins deriving DecidableEq, Repr

/-- Whether old line `l` is kept and keeps its number. -/
def unmovedFrom (o n : Nat) (l : Nat) : List Op → Bool
  | [] => false
  | .keep :: es => if o == l then n == l else unmovedFrom (o + 1) (n + 1) l es
  | .del :: es => if o == l then false else unmovedFrom (o + 1) n l es
  | .ins :: es => unmovedFrom o (n + 1) l es

def unmoved (es : List Op) (l : Nat) : Bool := unmovedFrom 1 1 l es

def oldLen (es : List Op) : Nat := (es.filter (· != .ins)).length
def newLen (es : List Op) : Nat := (es.filter (· != .del)).length

/-- One line of a unified diff. -/
inductive Line where
  | header (oldStart oldCount newStart newCount : Nat)
  | ctx | minus | plus
  deriving DecidableEq, Repr

/-- `CommentCoverage.line_unmoved?`, line by line. `pos` is `(old_no, new_no)`
once a header was read. -/
def walkFrom (conv : Bool) (l : Nat) (delta : Int) (pos : Option (Nat × Nat)) : List Line → Bool
  | [] => delta == 0
  | .header os oc ns nc :: rest =>
    let o := os + (if conv && oc == 0 then 1 else 0)
    let n := ns + (if conv && nc == 0 then 1 else 0)
    if l < o then delta == 0 else walkFrom conv l delta (some (o, n)) rest
  | .ctx :: rest =>
    match pos with
    | none => walkFrom conv l delta pos rest
    | some (o, n) => if o == l then n == l else walkFrom conv l ((n + 1 : Int) - (o + 1 : Int)) (some (o + 1, n + 1)) rest
  | .minus :: rest =>
    match pos with
    | none => walkFrom conv l delta pos rest
    | some (o, n) => if o == l then false else walkFrom conv l ((n : Int) - (o + 1 : Int)) (some (o + 1, n)) rest
  | .plus :: rest =>
    match pos with
    | none => walkFrom conv l delta pos rest
    | some (o, n) => walkFrom conv l ((n + 1 : Int) - (o : Int)) (some (o, n + 1)) rest

def walk (patch : List Line) (l : Nat) : Bool := walkFrom true l 0 none patch

/-- git's header for a run: a zero count names the line before the run. -/
def header (o n dels inss : Nat) : Line :=
  .header (if dels == 0 then o - 1 else o) dels (if inss == 0 then n - 1 else n) inss

/-- `--unified=0`: one hunk per maximal run of changes, deletions first.
`fuel` bounds the recursion (the script's length suffices). -/
def unified0From (o n : Nat) : Nat → List Op → List Line
  | 0, _ => []
  | _, [] => []
  | fuel + 1, .keep :: es => unified0From (o + 1) (n + 1) fuel es
  | fuel + 1, es =>
    let run := es.takeWhile (· != .keep)
    let rest := es.dropWhile (· != .keep)
    let dels := (run.filter (· == .del)).length
    let inss := (run.filter (· == .ins)).length
    header o n dels inss :: (List.replicate dels Line.minus ++ List.replicate inss Line.plus) ++
      unified0From (o + dels) (n + inss) fuel rest

def unified0 (es : List Op) : List Line := unified0From 1 1 es.length es

/-- One hunk with the whole file as context. -/
def fullContext (es : List Op) : List Line :=
  let ol := oldLen es
  let nl := newLen es
  .header (if ol == 0 then 0 else 1) ol (if nl == 0 then 0 else 1) nl ::
    es.map fun | .keep => .ctx | .del => .minus | .ins => .plus

def ops : List Op := [.keep, .del, .ins]

def scripts : Nat → List (List Op)
  | 0 => [[]]
  | n + 1 => [[]] ++ ops.flatMap fun o => (scripts n).map (o :: ·)

theorem walk_agrees_unified0 :
    (scripts 7).all (fun es => (List.range (oldLen es)).all fun i =>
      walk (unified0 es) (i + 1) == unmoved es (i + 1)) = true := by native_decide

theorem walk_agrees_full_context :
    (scripts 7).all (fun es => (List.range (oldLen es)).all fun i =>
      walk (fullContext es) (i + 1) == unmoved es (i + 1)) = true := by native_decide

/-- The walk without git's zero-count convention. -/
def walkNoConvention (patch : List Line) (l : Nat) : Bool := walkFrom false l 0 none patch

/-- Without the convention, an insertion after line 1 reads as covering line 1. -/
theorem before_zero_count_misread :
    walk (unified0 [.keep, .ins]) 1 = true ∧ walkNoConvention (unified0 [.keep, .ins]) 1 = false := by
  native_decide

end LineMapping
end CognitiveReviewModel
