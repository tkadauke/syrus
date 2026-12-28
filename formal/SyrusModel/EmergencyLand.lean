/-!
# Emergency land is bound to the confirmed commit and merge success is final

This model follows pending-action creation, `EmergencyLandConfirmJob#perform`,
and `EmergencyLand::Lander#land`. SHA values are opaque naturals: only exact
equality is observable. `ready` abstracts the lander's guards before its head
check (feature, permission, eligible/idle/unambiguous Job, commits, PR identity
and mergeability, and merge-lock acquisition). `githubMerged` is the merge API
result. The post-merge schedule contains every later fallible operation; those
events may occur in any order and any number of times.

The model deliberately excludes GitHub violating its documented atomic
expected-SHA merge contract, database corruption, and process loss. It proves
the Ruby protocol's decisions for every SHA, guard/API result, direct/existing
Job choice, and finite post-merge schedule in that domain.

`Outcome` intentionally abstracts the pending card's terminal classification:
pre-merge guard, exact-head, and mergeability refusals now cancel the Ruby card
as typed moot, while transport and API failures fail it. Both classes have the
same modeled merge and Job effects, and PendingActionRefusal models the card
classification separately.
-/

namespace SyrusModel
namespace EmergencyLand

inductive PostMergeEvent where
  | mergeLockCleanupFailure | auditFailure | confirmationFailure | reportingFailure
  deriving DecidableEq, Repr

structure Input where
  direct : Bool
  confirmedSha : Nat
  capturedSha : Nat
  currentSha : Nat
  ready : Bool
  githubMerged : Bool
  schedule : List PostMergeEvent
  deriving DecidableEq, Repr

structure Outcome where
  mergeAttempted : Bool
  mergeSha : Option Nat
  merged : Bool
  jobFailed : Bool
  deriving DecidableEq, Repr

/-- The fixed confirmation job requires exact equality for a direct capture. -/
def captureMatches (i : Input) : Bool := !i.direct || i.capturedSha == i.confirmedSha

/-- State immediately after the merge response, before merge-lock cleanup,
audit, confirmation, or chat reporting. GitHub receives the confirmed SHA as
its atomic merge precondition. -/
def land (i : Input) : Outcome :=
  let mayMerge := captureMatches i && i.ready && i.currentSha == i.confirmedSha
  let merged := mayMerge && i.githubMerged
  { mergeAttempted := mayMerge
    mergeSha := if mayMerge then some i.confirmedSha else none
    merged := merged
    jobFailed := i.direct && !merged }

/-- Once merge success is known, every later error is reporting/finalization
only. Before merge, the confirmation job may fail a newly captured Job. -/
def applyPostMergeEvent (o : Outcome) (_ : PostMergeEvent) : Outcome :=
  if o.merged then { o with jobFailed := false } else o

def run (i : Input) : Outcome := i.schedule.foldl applyPostMergeEvent (land i)

theorem post_events_preserve_merge_sha (events : List PostMergeEvent) (o : Outcome) :
    (events.foldl applyPostMergeEvent o).mergeSha = o.mergeSha := by
  induction events generalizing o with
  | nil => rfl
  | cons event events ih =>
    simp only [List.foldl_cons]
    rw [ih]
    unfold applyPostMergeEvent
    split <;> rfl

/-- For every input and post-merge schedule, any merge call is pinned to the
operator-confirmed SHA. -/
theorem merge_only_confirmed (i : Input) (sha : Nat) (h : (run i).mergeSha = some sha) :
    sha = i.confirmedSha := by
  unfold run at h
  rw [post_events_preserve_merge_sha] at h
  simp only [land] at h
  split at h
  · exact (Option.some.inj h).symm
  · contradiction

theorem post_events_preserve_merged (events : List PostMergeEvent) (o : Outcome) :
    (events.foldl applyPostMergeEvent o).merged = o.merged := by
  induction events generalizing o with
  | nil => rfl
  | cons event events ih =>
    simp only [List.foldl_cons]
    rw [ih]
    unfold applyPostMergeEvent
    split <;> rfl

theorem post_events_keep_success_final (events : List PostMergeEvent) (o : Outcome)
    (hm : o.merged = true) (hf : o.jobFailed = false) :
    (events.foldl applyPostMergeEvent o).jobFailed = false := by
  induction events generalizing o with
  | nil =>
    exact hf
  | cons event events ih =>
    simp only [List.foldl_cons]
    apply ih (applyPostMergeEvent o event)
    unfold applyPostMergeEvent
    simp [hm]
    unfold applyPostMergeEvent
    simp [hm]

/-- A successful merge is final: no later merge-lock cleanup, audit,
confirmation, or reporting failure marks the newly captured Job failed, for
every event schedule. -/
theorem merged_never_failed (i : Input) (h : (run i).merged = true) :
    (run i).jobFailed = false := by
  unfold run at h ⊢
  rw [post_events_preserve_merged] at h
  apply post_events_keep_success_final i.schedule (land i) h
  simp only [land] at h ⊢
  simp_all

/-! The unfixed confirmation guard accepted either SHA as a prefix of the
other, then replaced the confirmed SHA with the captured SHA. The decimal
encoding below exhibits the same information-loss bug: 12 is accepted as a
prefix of 123 and the unconfirmed 123 is sent to merge. -/
def beforeCaptureMatches (captured confirmed : Nat) : Bool := captured / 10 == confirmed

def beforeMergeSha (captured confirmed : Nat) : Option Nat :=
  if beforeCaptureMatches captured confirmed then some captured else none

theorem before_prefix_match_can_merge_unconfirmed :
    beforeMergeSha 123 12 = some 123 ∧ 123 ≠ 12 := by decide

end EmergencyLand
end SyrusModel
