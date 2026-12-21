/-!
# Remote branch deletion safety

This models the common decision used before the branch deletion paths in
`PullRequestMergeCloser`, `WorkflowWorkspacePruneJob`,
`BranchCleanup.JobBranch`, and `AbandonedJobCleanup`.  The database and GitHub
lookups are represented by Boolean facts because only their answers affect the
decision.  A caller-bound invocation passes the Job's recorded branch and
repository to the reconciler; that binding is established by the four call
sites and is an explicit premise of the main theorem.

The model's domain is one atomic decision snapshot.  Concurrent creation of a
new Job, PR, Workflow, stacked child, dependency, or merge train between the
last lookup and the GitHub delete is outside it; the Ruby performs no lock or
compare-and-delete spanning those systems.  Within the snapshot, the theorem
is over every combination of lookup answers, not one execution trace.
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

/-- Safety facts promised by the common decision.  `callerBound` means the
repository and branch arguments are the owning Job's own recorded values. -/
def ownedAndUnused (callerBound : Bool) (f : Facts) : Bool :=
  callerBound && !f.externalJob && f.syrusNamespace && !f.liveJob &&
    !f.activeWorkflow && !f.activeTrain && !f.requiredByOpenWork &&
    !f.openPullRequest

/-- For every input in the model domain, a caller-bound deletion candidate is
owned by Syrus for that Job, is in its repository, and has no modelled user. -/
theorem deletion_is_owned_and_unused (f : Facts) (hBound : callerBound = true)
    (hDelete : mayDelete f = true) : ownedAndUnused callerBound f = true := by
  simp only [mayDelete, Bool.and_eq_true] at hDelete
  simp [ownedAndUnused, hBound, hDelete]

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
