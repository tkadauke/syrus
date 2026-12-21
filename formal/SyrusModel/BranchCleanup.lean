/-!
# Remote branch deletion safety

This models the common decision used before the branch deletion paths in
`PullRequestMergeCloser`, `WorkflowWorkspacePruneJob`,
`BranchCleanup.JobBranch`, and `AbandonedJobCleanup`.  The database and GitHub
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

theorem before_no_cross_system_fence_deletes_needed_branch :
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

end BranchCleanup
end SyrusModel
