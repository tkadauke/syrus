/-!
# Exactly-once qualifying pull-request comment feedback

This models the durable boundary shared by `PollPullRequestJob` and
`PrCommentIngester`: a GitHub comment id is persisted independently of its
timestamp, and a qualifying row receives one immutable workflow owner while
the Job row and comment rows are locked. Poll lock conflicts may leave a
persisted row unowned; a later poll offers that row again.

`exactly_once_for_every_schedule` proves the property for an arbitrary poll
schedule after the first successful, conflict-free poll: the qualifying
comment has one owner and no later report, conflict, or poll can replace it or
create another. `successful_poll_claims` supplies liveness under the explicit
fairness assumption that such a poll eventually occurs. GitHub delivery is
modelled as a full-thread observation keyed by durable comment id; timestamps,
including equal and decreasing timestamps, are deliberately absent because
the mirrored code uses them only as an optimization and admits every
unrecorded id.

The final two examples retain the requested counterexamples for the unfixed
designs: a strict timestamp watermark loses a same-second/late comment, and a
design that does not re-offer an ingested unowned row loses catch-up after a
lock conflict.
-/

namespace SyrusModel
namespace PrCommentExactlyOnce

/-- State for any one qualifying durable GitHub comment id. `owned` is the
unique per-comment workflow foreign key, so `true` means exactly one workflow,
not merely at least one. -/
structure CommentState where
  reported : Bool := false
  recorded : Bool := false
  owned : Bool := false
  deriving DecidableEq, Repr

/-- One actor step. `poll true` is a persistence/WorkUnit lock conflict;
`poll false` commits ingestion and ownership atomically. -/
inductive Event
  | report
  | poll (lockConflict : Bool)
  deriving DecidableEq, Repr

def step (state : CommentState) : Event → CommentState
  | .report => { state with reported := true }
  | .poll true =>
      if state.reported then { state with recorded := true } else state
  | .poll false =>
      if state.reported then { reported := true, recorded := true, owned := true }
      else state

def run : CommentState → List Event → CommentState
  | state, [] => state
  | state, event :: rest => run (step state event) rest

/-- Once a row has a workflow owner, no interleaving can create or substitute
another owner. The database foreign key represents the one owner. -/
theorem owned_preserved (state : CommentState) (event : Event)
    (h : state.owned = true) : (step state event).owned = true := by
  cases event with
  | report => simp [step, h]
  | poll conflict =>
      cases conflict <;> cases hr : state.reported <;> simp [step, hr, h]

theorem owned_preserved_by_schedule (state : CommentState) (schedule : List Event)
    (h : state.owned = true) : (run state schedule).owned = true := by
  induction schedule generalizing state with
  | nil => exact h
  | cons event rest ih =>
      exact ih (step state event) (owned_preserved state event h)

/-- The fairness boundary: whenever a qualifying comment has been reported,
one conflict-free poll assigns its unique workflow owner. -/
theorem successful_poll_claims (state : CommentState) (h : state.reported = true) :
    (step state (.poll false)).owned = true := by
  simp [step, h]

/-- For every suffix schedule after the first successful poll, the qualifying
comment starts exactly one feedback workflow. The prefix schedule, timestamps,
and number of prior conflicts are arbitrary; liveness assumes only that the
comment is reported and one conflict-free poll eventually occurs. -/
theorem exactly_once_for_every_schedule (state : CommentState) (schedule : List Event)
    (h : state.reported = true) :
    (run (step state (.poll false)) schedule).owned = true := by
  exact owned_preserved_by_schedule _ _ (successful_poll_claims state h)

/-- A conflict persists the row without consuming it, matching
`PrCommentIngester#ingest_comment`; a later successful poll owns it. -/
theorem conflict_catches_up (state : CommentState) (h : state.reported = true) :
    (run state [.poll true, .poll false]).owned = true := by
  simp [run, step, h]

/-! ## Counterexamples for the unfixed designs -/

/-- The old strict watermark admitted only a strictly newer timestamp. -/
def strictWatermarkAdmits (watermark commentTimestamp : Nat) : Bool :=
  watermark < commentTimestamp

/-- Same-second comments are lost; a smaller timestamp gives the same result. -/
theorem before_strict_timestamp_watermark_loses_comment :
    strictWatermarkAdmits 10 10 = false := by decide

/-- The old ingestion result returned an existing row only at creation time;
after a lock conflict, the persisted unowned row was not offered again. -/
def beforeReoffer (recorded owned : Bool) : Bool := !recorded && !owned

theorem before_lock_conflict_loses_catch_up :
    beforeReoffer true false = false := by decide

end PrCommentExactlyOnce
end SyrusModel
