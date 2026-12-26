/-!
# Remote branch deletion safety

This models the common decision used before the branch deletion paths in
`PullRequestMergeCloser`, `WorkflowWorkspacePruneJob`,
`BranchCleanup.JobBranch`, `AbandonedJobCleanup`, and the Coding Mode takeover
and cancellation paths.  The database and GitHub
lookups are represented by Boolean facts because only their answers affect the
decision.  A caller-bound invocation passes the Job's recorded branch and
repository to the reconciler; that binding is established by the four call
sites and is an explicit premise of the snapshot theorem.

The pure decision theorem is over one lookup snapshot.  The second half of the
model makes the following GitHub/database interleaving explicit: cleanup reads
all guards, another actor starts using the branch, then cleanup deletes it.
Ruby has no lock or compare-and-delete spanning those systems, so the full
schedule-independent property is false.  The coverage item is consequently
partial rather than claiming this snapshot theorem proves deletion safety.
-/

namespace SyrusModel
namespace BranchCleanup

/-- The facts read by `BranchCleanup::Reconciler#unsafe_reason`. -/
structure Facts where
  externalJob : Bool
  syrusNamespace : Bool
  defaultBranch : Bool
  liveJob : Bool
  activeWorkflow : Bool
  activeTrain : Bool
  requiredByOpenWork : Bool
  openPullRequest : Bool
  deriving DecidableEq, Repr

/-- The current Ruby decision: no unsafe reason means deletion may proceed. -/
def mayDelete (f : Facts) : Bool :=
  !f.externalJob && f.syrusNamespace && !f.defaultBranch && !f.liveJob &&
    !f.activeWorkflow && !f.activeTrain && !f.requiredByOpenWork &&
    !f.openPullRequest

/-- Facts promised by one successful decision snapshot.  `callerBound` is an
explicit assumption that the repository and branch arguments are the Job's
recorded values; it does not prove that Syrus created the remote ref. -/
def snapshotSafe (callerBound : Bool) (f : Facts) : Bool :=
  callerBound && !f.externalJob && f.syrusNamespace && !f.liveJob &&
    !f.activeWorkflow && !f.activeTrain && !f.requiredByOpenWork &&
    !f.openPullRequest

/-- For every lookup snapshot, a caller-bound candidate has no user visible in
that snapshot.  This deliberately makes no remote-creation claim. -/
theorem candidate_is_snapshot_safe (f : Facts) (hBound : callerBound = true)
    (hDelete : mayDelete f = true) : snapshotSafe callerBound f = true := by
  simp only [mayDelete, Bool.and_eq_true] at hDelete
  simp [snapshotSafe, hBound, hDelete]

/-- A minimal interleaving of the real cleanup protocol.  `useAppears` models
any Job, Workflow, train, dependency, stacked child, or PR becoming live after
the last corresponding lookup and before GitHub processes the deletion. -/
structure Schedule where
  checkedSafe : Bool
  useAppears : Bool
  deriving DecidableEq, Repr

def deletes (s : Schedule) : Bool := s.checkedSafe
def neededAtDelete (s : Schedule) : Bool := s.useAppears
def scheduleSafe (s : Schedule) : Bool := !deletes s || !neededAtDelete s

/-- Reachable counterexample: check; concurrent publication/use; delete. -/
def useAfterCheck : Schedule := { checkedSafe := true, useAppears := true }

theorem current_unfenced_schedule_deletes_needed_branch :
    deletes useAfterCheck = true ∧ neededAtDelete useAfterCheck = true ∧
      scheduleSafe useAfterCheck = false := by decide

/-- Before the external-Job guard, a merged fork external PR whose head ref
also named a base-repository `syrus/` branch was a deletion candidate. -/
def beforeExternalGuard (f : Facts) : Bool :=
  f.syrusNamespace && !f.defaultBranch && !f.liveJob && !f.activeWorkflow &&
    !f.activeTrain && !f.requiredByOpenWork && !f.openPullRequest

def mergedForkExternalPr : Facts :=
  { externalJob := true
    syrusNamespace := true
    defaultBranch := false
    liveJob := false
    activeWorkflow := false
    activeTrain := false
    requiredByOpenWork := false
    openPullRequest := false }

theorem before_external_guard_deletes_merged_fork_ref :
    beforeExternalGuard mergedForkExternalPr = true := by decide

theorem current_guard_protects_merged_fork_ref :
    mayDelete mergedForkExternalPr = false := by decide

/-! ## Specialized lifecycle deleters

Some deletion sites run at an irreversible lifecycle boundary and therefore
cannot use `Reconciler`: a reset still has a live Job while it removes the old
attempt, and a merge train is still active while its just-landed integration
ref is retired.  These are the complete, deliberately small alternatives to
the ownership snapshot above.  Each Boolean is a fact established by the Ruby
guard named in the mirror manifest; keeping them separate makes omissions in a
new deletion path visible in the decision fixture.
-/

inductive LifecyclePath where
  | graceExpiry | forkPrClosed | reset | autoMerge | trainLanded
  | trainFailed | trainMemberLanded
  deriving DecidableEq, Repr

structure LifecycleGuard where
  jobClosed : Bool
  correctRepository : Bool
  prClosed : Bool
  noLiveStackedChild : Bool
  trainTerminal : Bool
  landingRecorded : Bool
  deriving DecidableEq, Repr

def lifecycleMayDelete : LifecyclePath → LifecycleGuard → Bool
  | .graceExpiry, g => g.jobClosed && g.correctRepository
  | .forkPrClosed, g => g.jobClosed && g.correctRepository && g.prClosed
  | .reset, g => g.correctRepository && g.prClosed && g.noLiveStackedChild
  | .autoMerge, g => g.jobClosed && g.correctRepository && g.prClosed && g.landingRecorded
  | .trainLanded, g => g.correctRepository && g.prClosed && g.landingRecorded
  | .trainFailed, g => g.correctRepository && g.trainTerminal
  | .trainMemberLanded, g =>
      g.jobClosed && g.correctRepository && g.prClosed && g.landingRecorded

/-- Every specialized authorization at least binds the deletion to the
repository that owns the ref.  The path-specific conjuncts above state the
additional lifecycle evidence; the unfenced scheduling counterexample still
applies after those facts are read. -/
theorem lifecycle_candidate_is_repository_bound (p : LifecyclePath)
    (g : LifecycleGuard) (h : lifecycleMayDelete p g = true) :
    g.correctRepository = true := by
  cases p <;> simp [lifecycleMayDelete, Bool.and_eq_true] at h
  case graceExpiry => exact h.2
  case forkPrClosed => exact h.1.2
  case reset => exact h.1.1
  case autoMerge => exact h.1.1.2
  case trainLanded => exact h.1.1
  case trainFailed => exact h.1
  case trainMemberLanded => exact h.1.1.2


/-! ## Coding Mode cancellation

The protocol below abstracts branch names to the only distinction used by the
three Coding Mode operations: the branch recorded on the Job, and a scratch
branch created by chat.  A successful takeover records the Job branch as the
checkout; push publishes the checked-out branch; and cancel applies the
cleanup decision before clearing the checkout.  Failed validation, git, and
GitHub calls are represented by `stutter`, because they cannot turn an
existing remote branch into a missing one.

The Job remains nonterminal throughout this protocol.  That is the domain in
which `CancelTakeover` can own it in state `coding`, and makes the real
reconciler's `live_job_branch?` guard true for the Job branch.  Other actors
and the cross-system race are outside this protocol and remain covered by the
partial result above.
-/

inductive CodingBranch where
  | job
  | scratch
  deriving DecidableEq, Repr

structure CodingState where
  checkout : Option CodingBranch
  jobRemote : Bool
  scratchRemote : Bool
  deriving DecidableEq, Repr

inductive CodingAction where
  | takeover
  | push
  | cancel
  | stutter
  deriving DecidableEq, Repr

/-- A successful `JobCodingMode::Takeover#call` records `job.branch_name`. -/
def codingTakeover (s : CodingState) : CodingState :=
  { s with checkout := some .job }

/-- A successful Coding Mode push publishes exactly the recorded checkout. -/
def codingPush (s : CodingState) : CodingState :=
  match s.checkout with
  | some .job => { s with jobRemote := true }
  | some .scratch => { s with scratchRemote := true }
  | none => s

/-- `ChatWorkspace#cancel_coding_checkout!` asks the ownership decision about
the recorded checkout.  The Job branch has a live Job and is protected;
the otherwise-unowned scratch branch is deleted. -/
def codingCancel (s : CodingState) : CodingState :=
  match s.checkout with
  | some .job => { s with checkout := none }
  | some .scratch => { s with checkout := none, scratchRemote := false }
  | none => s

def codingStep (s : CodingState) : CodingAction → CodingState
  | .takeover => codingTakeover s
  | .push => codingPush s
  | .cancel => codingCancel s
  | .stutter => s

def codingRun : CodingState → List CodingAction → CodingState
  | s, [] => s
  | s, action :: rest => codingRun (codingStep s action) rest

theorem coding_step_preserves_job_branch (s : CodingState)
    (hExists : s.jobRemote = true) (action : CodingAction) :
    (codingStep s action).jobRemote = true := by
  cases action <;> simp only [codingStep]
  · simp [codingTakeover, hExists]
  · cases h : s.checkout with
    | none => simp [codingPush, h, hExists]
    | some branch => cases branch <;> simp [codingPush, h, hExists]
  · cases h : s.checkout with
    | none => simp [codingCancel, h, hExists]
    | some branch => cases branch <;> simp [codingCancel, h, hExists]
  · exact hExists

/-- No schedule of successful takeover, push, and cancel operations (with
arbitrary failures between them) removes a remote branch recorded on the Job. -/
theorem coding_cancel_preserves_job_branch (initial : CodingState)
    (hExists : initial.jobRemote = true) (actions : List CodingAction) :
    (codingRun initial actions).jobRemote = true := by
  induction actions generalizing initial with
  | nil => exact hExists
  | cons action rest ih =>
      exact ih (codingStep initial action)
        (coding_step_preserves_job_branch initial hExists action)

/-- Cancellation can make a present modeled remote branch absent only when
the recorded checkout is the chat-created scratch branch. -/
theorem coding_cancel_only_deletes_scratch (s : CodingState)
    (hJob : s.jobRemote = true) :
    (codingCancel s).jobRemote = true ∧
      ((s.scratchRemote = true ∧ (codingCancel s).scratchRemote = false) →
        s.checkout = some .scratch) := by
  cases h : s.checkout with
  | none => simp [codingCancel, h, hJob]
  | some branch => cases branch <;> simp [codingCancel, h, hJob]

end BranchCleanup
end SyrusModel
