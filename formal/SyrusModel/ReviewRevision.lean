/-!
# A Review-workspace decision applies only to the revision the operator reviewed

Derived from recent main commits (the Review workspace plugin, "Harden Review
workspace freshness"). The workspace sends `expected_revision: job.revision`
with approve and feedback, and the app API rejects a mismatch. Feedback
(`JobsController#chat_feedback`) goes through
`Api::V1::App::BaseController#reject_stale_job_revision?` (`accepted`).
Approve (`JobLifecycleController#approve`) first requires `expected_revision`,
then passes it into `Jobs::ApprovalCommand.call`; `ApprovalCommand#persist` checks it under the Job
row lock, after the idempotent-replay check: an approval already applied
(recorded, Job approved/landing/closed) is `:already_applied` whatever the
revision, otherwise a mismatch is `:stale` (409 `approval_revision_mismatch`), otherwise the
approval lands on the current diff (`approvePersist`). A blank
`expected_revision` (`none`) is refused by the interactive controller before
the command runs. `ApprovalCommand` retains its optional argument for
non-interactive callers that do not pass through this endpoint.

The controller first applies its review-authorization gate. A denied request
returns without calling `ApprovalCommand`; an authorized request has the same
revision behavior modelled below (`controllerApprove`). Execution ownership is
therefore not an additional precondition for applying a review decision.

The revision is `Job#entity_revision` (`Revisionable`): incremented on every
save of the Job row. Callback-skipping writes (`update_column(s)`) leave it
unchanged; the ones on Job touch only post-landing fields (`landed_sha`,
`branch_deleted_at`, ...), never the reviewable diff. Every change to the
diff happens inside a Workflow, whose state transitions save the Job.

Model: a history of events after the review. A `save` bumps the revision
and may change the diff; a `columnWrite` changes neither (the audited
assumption `columnWrite` never touches the diff is built into the type).
Proved: the interactive controller refuses a missing revision
(`controller_requires_revision`). If the revision the operator saw is still current when the decision
arrives, the diff is exactly the one they reviewed
(`same_revision_same_diff`, `accepted_acts_on_reviewed_diff`). The lower-level
optional guard still demonstrates why a blank revision carries no guarantee
(`blank_counterexample`). An approve that
lands acts on the reviewed diff, whatever was saved between the review and the
row lock (`approve_acts_on_reviewed_diff`); a replay of an applied approval is
a no-op (`approve_replay_noop`).

History: the controller used to check the revision (and `applied?`) itself
before `persist` took the lock, and `persist` did not recheck it
(`approveAcceptedBefore`, `approveActs`). A save between the two
(`approve_check_then_act_counterexample`), or an unapprove between a replay's
`applied?` and the lock (`approve_replay_counterexample`), let the approval
land on a diff the operator did not review.
-/

namespace SyrusModel
namespace ReviewRevision

inductive Event where
  /-- A Job save: revision + 1, the diff becomes `diff`. -/
  | save (diff : Nat)
  /-- `update_column(s)` on a non-diff field. -/
  | columnWrite
  deriving DecidableEq, Repr

structure JobState where
  revision : Nat
  diff : Nat
  deriving DecidableEq, Repr

def step (j : JobState) : Event → JobState
  | .save d => ⟨j.revision + 1, d⟩
  | .columnWrite => j

def run (j : JobState) (es : List Event) : JobState := es.foldl step j

theorem run_revision_ge (j : JobState) (es : List Event) : j.revision ≤ (run j es).revision := by
  induction es generalizing j with
  | nil => exact Nat.le_refl _
  | cons e es ih =>
    show j.revision ≤ (run (step j e) es).revision
    cases e with
    | save d => exact Nat.le_trans (Nat.le_succ _) (ih (step j (.save d)))
    | columnWrite => exact ih _

/-- Unchanged revision means no save happened, so the diff is unchanged. -/
theorem same_revision_same_diff (j : JobState) (es : List Event)
    (h : (run j es).revision = j.revision) : (run j es).diff = j.diff := by
  induction es generalizing j with
  | nil => rfl
  | cons e es ih =>
    cases e with
    | save d =>
      exfalso
      have := run_revision_ge (step j (.save d)) es
      simp only [run, List.foldl, step] at h this
      omega
    | columnWrite => exact ih j h

/-- `reject_stale_job_revision?` (negated): a blank `expected_revision` is
    accepted; otherwise the revision must still be current. -/
def accepted (expected : Option Nat) (current : JobState) : Bool :=
  match expected with
  | none => true
  | some r => current.revision == r

/-- `ApproveJobTool.reviewed_head_current?`: the HEAD captured in the
    coworker's verdict must still be the current reviewed HEAD. -/
def reviewedHeadCurrent (expected : Option Nat) (current : Nat) : Bool :=
  match expected with
  | none => true
  | some judged => judged == current

theorem reviewed_head_fence_allows_absent_expectation (current : Nat) :
    reviewedHeadCurrent none current = true := by rfl

theorem reviewed_head_fence_refuses_changed_head (expected current : Nat)
    (h : expected ≠ current) : reviewedHeadCurrent (some expected) current = false := by
  simp [reviewedHeadCurrent, h]

theorem reviewed_head_fence_accepts_only_judged_head (expected current : Nat)
    (h : reviewedHeadCurrent (some expected) current = true) : current = expected := by
  have hsame : expected = current := by simpa [reviewedHeadCurrent] using h
  exact hsame.symm

theorem accepted_acts_on_reviewed_diff (j : JobState) (es : List Event)
    (h : accepted (some j.revision) (run j es) = true) : (run j es).diff = j.diff :=
  same_revision_same_diff j es (by simpa [accepted] using h)

/-- A blank revision is accepted whatever happened since the review. -/
theorem blank_counterexample :
    let j : JobState := ⟨0, 0⟩
    accepted none (run j [.save 1]) = true ∧ (run j [.save 1]).diff ≠ j.diff := by
  decide

/-- What `ApprovalCommand#persist` returns to the approve endpoint. -/
inductive Outcome where
  /-- The interactive endpoint requires the revision the operator reviewed. -/
  | revisionRequired
  /-- `:already_applied`: an idempotent replay; nothing new is recorded. -/
  | alreadyApplied
  /-- `:stale`: the expected revision is not current under the lock (409). -/
  | stale
  /-- `:approved`: the approval lands on this diff. -/
  | approved (diff : Nat)
  deriving DecidableEq, Repr

/-- `ApprovalCommand#persist` under the Job row lock, with `expected_revision`
    passed in: `applied` is `applied_to_durable_job?` read under the lock,
    `current` is the Job row as locked. -/
def approvePersist (expected : Option Nat) (applied : Bool) (current : JobState) : Outcome :=
  if applied then .alreadyApplied
  else match expected with
    | none => .approved current.diff
    | some r => if current.revision = r then .approved current.diff else .stale

/-- The autonomous command's authoritative checks under the Job lock. An
    already-applied replay returns before freshness checks because it records
    no new approval. Otherwise Ruby checks revision, then HEAD; the earlier
    tool fence is only an early refusal. -/
def autonomousApprovePersist (expectedHead : Option Nat) (currentHead : Nat)
    (expectedRevision : Option Nat) (applied : Bool) (current : JobState) : Outcome :=
  if applied then .alreadyApplied
  else if accepted expectedRevision current then
    if reviewedHeadCurrent expectedHead currentHead then .approved current.diff else .stale
  else .stale

theorem autonomous_approve_refuses_changed_head (expected current : Nat)
    (h : expected ≠ current) (revision : Option Nat) (job : JobState) :
    autonomousApprovePersist (some expected) current revision false job = .stale := by
  simp [autonomousApprovePersist, reviewedHeadCurrent, accepted, h]

theorem autonomous_approve_replay_is_noop (head : Option Nat) (currentHead : Nat)
    (revision : Option Nat) (job : JobState) :
    autonomousApprovePersist head currentHead revision true job = .alreadyApplied := by
  rfl

/-- The approve endpoint's review-authorization gate around
    `ApprovalCommand#persist`. `authorized` is the result of `JobPolicy#review?`;
    a denied request returns before the command can act. -/
def controllerApprove (authorized : Bool) (expected : Option Nat) (applied : Bool)
    (current : JobState) : Option Outcome :=
  if authorized then
    match expected with
    | none => some .revisionRequired
    | some r => some (approvePersist (some r) applied current)
  else none

theorem denied_approve_does_not_act (expected : Option Nat) (applied : Bool)
    (current : JobState) : controllerApprove false expected applied current = none := by
  rfl

/-- An authorized interactive approve without a reviewed revision is refused
    before `ApprovalCommand#persist` can act. -/
theorem controller_requires_revision (applied : Bool) (current : JobState) :
    controllerApprove true none applied current = some .revisionRequired := by
  rfl

/-- The controller's inline check before the fix; `applied` is
    `Jobs::ApprovalCommand.applied?` read at check time, before the lock. -/
def approveAcceptedBefore (expected : Option Nat) (current : JobState) (applied : Bool) : Bool :=
  match expected with
  | none => true
  | some r => current.revision == r || applied

/-- `ApprovalCommand#persist` under the row lock before the fix:
    `:already_applied` (no new approval) when the approval is applied at that
    moment, otherwise the approval lands on the diff current then, with no
    revision recheck. -/
def approveActs (applied : Bool) (current : JobState) : Option Nat :=
  if applied then none else some current.diff

/-- A replay of an applied approval is `:already_applied`, whatever the
    revision, both now and before the fix. -/
theorem approve_replay_noop (expected : Option Nat) (current : JobState) :
    approvePersist expected true current = .alreadyApplied ∧ approveActs true current = none :=
  ⟨rfl, rfl⟩

/-- An approve carrying the revision the operator reviewed lands only on the
    reviewed diff, whatever happened between the review and the row lock
    (`es`): there is no window left between a check and the act. -/
theorem approve_acts_on_reviewed_diff (j : JobState) (es : List Event)
    (applied : Bool) (d : Nat)
    (hact : approvePersist (some j.revision) applied (run j es) = .approved d) : d = j.diff := by
  unfold approvePersist at hact
  cases applied with
  | true => simp at hact
  | false =>
    by_cases hr : (run j es).revision = j.revision
    · simp [hr] at hact
      rw [← hact, same_revision_same_diff j es hr]
    · simp [hr] at hact

/-- A save after the review makes the approve `:stale`, unless the approval is
    already applied. -/
theorem approve_stale_after_save (j : JobState) (es : List Event) (d : Nat) :
    approvePersist (some j.revision) false (run j (.save d :: es)) = .stale := by
  have := run_revision_ge (step j (.save d)) es
  have hne : (run j (.save d :: es)).revision ≠ j.revision := by
    simp only [run, List.foldl, step] at this ⊢; omega
  simp [approvePersist, hne]

/-- Record of the bug: a stale approve accepted as a replay (applied at check
    time), then unapproved before the lock, landed on a changed diff. The fixed
    `persist` answers `:stale` instead. -/
theorem approve_replay_counterexample :
    let j : JobState := ⟨0, 0⟩
    let c := run j [.save 1]
    (approveAcceptedBefore (some j.revision) c true = true ∧ approveActs false c = some 1 ∧
      1 ≠ j.diff) ∧
      approvePersist (some j.revision) false c = .stale := by
  decide

/-- Record of the bug: fresh at check time, then a save before the lock, and
    the approval landed on a diff the operator never saw. The fixed `persist`
    answers `:stale` instead. -/
theorem approve_check_then_act_counterexample :
    let j : JobState := ⟨0, 0⟩
    (approveAcceptedBefore (some j.revision) j false = true ∧
      approveActs false (run j [.save 1]) = some 1 ∧ 1 ≠ j.diff) ∧
      approvePersist (some j.revision) false (run j [.save 1]) = .stale := by
  decide

end ReviewRevision
end SyrusModel
