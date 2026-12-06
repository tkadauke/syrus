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

Proved: every note operation (acknowledge, start a discussion, add a
discussion entry, resubmit) leaves a handled note handled (`handled_stays_handled`);
for every note state, comment state and comment placement, the two counts
agree on whether a note is debt (`counts_agree`); and adding a covering user
comment never adds debt (`comment_never_adds_debt`).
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

/-- Where a user comment sits relative to the note: same version, path and
side, and inside the range, or not. -/
structure Comment where
  state : CommentState
  sameVersion : Bool
  samePlace : Bool
  inRange : Bool
  deriving DecidableEq, Repr

def placed (c : Comment) : Bool := c.sameVersion && c.samePlace && c.inRange

/-- `Note#open_for_pr_debt?` over `review_comments_for` (drops superseded). -/
def noteDebt (s : NoteState) (cs : List Comment) : Bool :=
  s == .open_ && !(cs.any fun c => c.state != .superseded && placed c)

/-- `DebtRollup`: open and not among the user-commented open notes (comments
in draft, submitted or resolved). -/
def rollupDebt (s : NoteState) (cs : List Comment) : Bool :=
  s == .open_ && !(cs.any fun c => (c.state == .draft || c.state == .submitted || c.state == .resolved) && placed c)

def bools : List Bool := [true, false]
def comments : List Comment :=
  [CommentState.draft, .submitted, .resolved, .superseded].flatMap fun st =>
    bools.flatMap fun a => bools.flatMap fun b => bools.map fun c => ⟨st, a, b, c⟩

def commentSets : List (List Comment) := [[]] ++ comments.map ([·]) ++
  comments.flatMap fun a => comments.map fun b => [a, b]

theorem counts_agree :
    states.all (fun s => commentSets.all fun cs => noteDebt s cs == rollupDebt s cs) = true := by native_decide

theorem comment_never_adds_debt :
    states.all (fun s => commentSets.all fun cs => comments.all fun c =>
      !noteDebt s (c :: cs) || noteDebt s cs) = true := by native_decide

end ReviewDebt
end CognitiveReviewModel
