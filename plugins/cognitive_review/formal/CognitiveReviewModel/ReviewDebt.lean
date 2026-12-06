/-!
# Review debt only goes down, and both counts of it agree

Cognitive-review notes are agent-authored "look here" ranges on a diff
version. A note is debt while it is `open` and no user line comment on the
same diff version, path and side falls inside its range. Acknowledging or
discussing it hands it off; nothing moves a note back to `open`, and
resubmitting the same note (`upsert_from_submission!`, unique per run,
version and idempotency key) keeps its state.

The debt is counted twice: `Note#open_for_pr_debt?` (with
`review_comments_for`, which drops `superseded` comments) and
`DebtRollup#open_unhandled_count` (which keeps `draft`, `submitted` and
`resolved` comments). Comment states are exactly those four.

Which comment covers a note is NY57 (C): a comment's line number belongs to
its own diff version, so it covers a note on its own version, on an
explicitly included aggregate version, or on a later version where the
commented line did not move (`LineMapping.lean` proves the patch reading).
Both counts now ask one `CommentCoverage`. Before, the sidebar took only its
own or an included version while the rollup took any fetched version, and
the two disagreed (`before_counts_disagree`).

Proved: every note operation (acknowledge, start a discussion, add a
discussion entry, resubmit) leaves a handled note handled (`handled_stays_handled`);
for every note state, comment state and comment placement, the two counts
agree on whether a note is debt (`counts_agree`); and adding a covering user
comment never adds debt (`comment_never_adds_debt`); and no comment covers a
note on an earlier version or across a moved line
(`line_numbers_stay_in_their_version`).
-/

namespace CognitiveReviewModel
namespace ReviewDebt

inductive NoteState where | open_ | acknowledged | discussed | dismissed
  deriving DecidableEq, Repr

inductive Op where | acknowledge | startDiscussion | addEntry | resubmit
  deriving DecidableEq, Repr

def apply : Op → NoteState → NoteState
  | .acknowledge, .open_ => .acknowledged
  | .acknowledge, s => s
  | .startDiscussion, _ => .discussed
  | .addEntry, _ => .discussed
  | .resubmit, s => s

def handled : NoteState → Bool
  | .acknowledged | .discussed => true
  | _ => false

def ops : List Op := [.acknowledge, .startDiscussion, .addEntry, .resubmit]
def states : List NoteState := [.open_, .acknowledged, .discussed, .dismissed]

def runOps (s : NoteState) : List Op → NoteState
  | [] => s
  | o :: os => runOps (apply o s) os

def seqs : Nat → List (List Op)
  | 0 => [[]]
  | n + 1 => [] :: (seqs n).flatMap fun l => ops.map (· :: l)

theorem handled_stays_handled :
    states.all (fun s => (seqs 3).all fun l => !handled s || handled (runOps s l)) = true := by decide

inductive CommentState where | draft | submitted | resolved | superseded
  deriving DecidableEq, Repr

/-- Which diff version a user comment is on, relative to the note's. -/
inductive Version where
  /-- The note's own version. -/
  | own
  /-- A version the caller explicitly includes (the aggregate "all changes" view). -/
  | included
  /-- An earlier version, and the commented line did not move up to the note's
  version (`LineMapping.unmoved`). -/
  | earlierUnmoved
  /-- An earlier version, and the line moved or changed, or the two versions
  could not be compared. -/
  | earlierMoved
  /-- A later version. -/
  | later
  deriving DecidableEq, Repr

def versions : List Version := [.own, .included, .earlierUnmoved, .earlierMoved, .later]

/-- Where a user comment sits: its version, then same path and side, and
inside the range at its own version's numbering. -/
structure Comment where
  state : CommentState
  version : Version
  samePlace : Bool
  inRange : Bool
  deriving DecidableEq, Repr

/-- `CommentCoverage#covers?` (NY57 C). -/
def covers (c : Comment) : Bool :=
  c.samePlace && c.inRange && (c.version == .own || c.version == .included || c.version == .earlierUnmoved)

/-- `Note#open_for_pr_debt?` over `review_comments_for` (drops superseded). -/
def noteDebt (s : NoteState) (cs : List Comment) : Bool :=
  s == .open_ && !(cs.any fun c => c.state != .superseded && covers c)

/-- `DebtRollup`: open and not among the user-commented open notes (comments
in draft, submitted or resolved). -/
def rollupDebt (s : NoteState) (cs : List Comment) : Bool :=
  s == .open_ && !(cs.any fun c => (c.state == .draft || c.state == .submitted || c.state == .resolved) && covers c)

/-- Before NY57: the sidebar took only its own or an included version; the
rollup took any version it had fetched, which in the all-changes view is
every version with a note shown. -/
def noteDebtBefore (s : NoteState) (cs : List Comment) : Bool :=
  s == .open_ && !(cs.any fun c => c.state != .superseded && c.samePlace && c.inRange &&
    (c.version == .own || c.version == .included))

def rollupDebtBefore (s : NoteState) (cs : List Comment) : Bool :=
  s == .open_ && !(cs.any fun c => c.state != .superseded && c.samePlace && c.inRange)

def bools : List Bool := [true, false]
def comments : List Comment :=
  [CommentState.draft, .submitted, .resolved, .superseded].flatMap fun st =>
    versions.flatMap fun v => bools.flatMap fun b => bools.map fun c => ⟨st, v, b, c⟩

def commentSets : List (List Comment) := [[]] ++ comments.map ([·]) ++
  comments.flatMap fun a => comments.map fun b => [a, b]

theorem counts_agree :
    states.all (fun s => commentSets.all fun cs => noteDebt s cs == rollupDebt s cs) = true := by native_decide

theorem comment_never_adds_debt :
    states.all (fun s => commentSets.all fun cs => comments.all fun c =>
      !noteDebt s (c :: cs) || noteDebt s cs) = true := by native_decide

/-- A comment never covers a note on an earlier version, nor one where the
commented line moved, changed, or could not be traced. -/
theorem line_numbers_stay_in_their_version :
    comments.all (fun c => !covers c || (c.version != .later && c.version != .earlierMoved)) = true := by
  native_decide

/-- Before: notes on two versions with one comment on the earlier version,
where the line moved, gave the sidebar one open note and the rollup none. -/
theorem before_counts_disagree :
    let c : Comment := ⟨.draft, .earlierMoved, true, true⟩
    noteDebtBefore .open_ [c] = true ∧ rollupDebtBefore .open_ [c] = false := by decide

end ReviewDebt
end CognitiveReviewModel
