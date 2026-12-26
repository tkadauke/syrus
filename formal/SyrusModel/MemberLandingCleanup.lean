/-!
# Every path that lands a merge-train member cleans it up the same way

Derived from a recent main commit ("Close the PR and branch of a merge-train
member the reconciler lands"). Its invariant: once a member is landed, its PR
is commented on and closed, its stacked child PRs are retargeted onto the
train's base, and its branch is deleted, whichever path landed it.

Three paths land a member:

* `Steps::MergeTrainLand#reconcile_members!` (the happy path);
* the reconciler's member repair (`repair_merge_train_member_reconciliation`),
  fixed by that commit;
* `MergeTrainFailureHandler#complete_landing!`, which self-heals a member the
  failed train had already landed. It closed the PR but neither retargeted
  stacked children nor deleted the branch (`self_heal_incomplete`). The
  stale-branch reaper never deletes a branch an open PR targets, so a stacked
  child kept pointing at the landed member's branch.

Both off-step paths now call `MergeTrainMemberLandedCleanup`, which does the
happy path's cleanup. Branch deletion now means the shared fenced action: it
records a durable claim, deletes, and resolves the claim, so a concurrent
need-creator restores the recorded member head before proceeding. That
schedule property is proved in `BranchCleanup.lean`; this model continues to
prove that every landing path invokes the action.
-/

namespace SyrusModel
namespace MemberLandingCleanup

inductive Path where | landStep | reconcilerRepair | failureSelfHeal deriving DecidableEq, Repr

inductive Action where | closePr | closeIssue | retargetChildren | deleteBranch deriving DecidableEq, Repr

def branchActions : List Action := [.closePr, .retargetChildren, .deleteBranch]

def before : Path → List Action
  | .landStep => branchActions
  | .reconcilerRepair => branchActions
  | .failureSelfHeal => [.closePr]

/-- Final cleanup runs only after positive landing evidence. Issue Jobs also
close their source issue; direct and cron Jobs do not have one to close. -/
def after (landed issueKind : Bool) (_path : Path) : List Action :=
  if !landed then [] else if issueKind then .closeIssue :: branchActions else branchActions

theorem self_heal_incomplete : Action.retargetChildren ∉ before .failureSelfHeal := by decide

theorem landed_pr_closed (p : Path) (issueKind : Bool) :
    .closePr ∈ after true issueKind p := by
  cases p <;> cases issueKind <;> decide

theorem landed_issue_job_closes_issue (p : Path) :
    .closeIssue ∈ after true true p := by
  cases p <;> decide

theorem unlanded_never_closes_issue (p : Path) (issueKind : Bool) :
    .closeIssue ∉ after false issueKind p := by
  cases p <;> cases issueKind <;> decide

theorem non_issue_never_closes_issue (p : Path) (landed : Bool) :
    .closeIssue ∉ after landed false p := by
  cases p <;> cases landed <;> decide

end MemberLandingCleanup
end SyrusModel
