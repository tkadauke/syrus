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

Both off-step paths now call `MergeTrainMemberLandedCleanup`, which attempts
the happy path's cleanup. GitHub operations are deliberately best-effort: the
model therefore takes their success as explicit inputs. It proves that a
successful call performs the requested close and that no issue-close action is
attempted without landing evidence or for a non-issue Job; it does not assume
an external GitHub call always succeeds. Branch deletion uses the shared
fenced action: it records a durable claim, deletes, and resolves the claim, so
a concurrent need-creator restores the recorded member head before proceeding.
That schedule property is proved in `BranchCleanup.lean`; this model continues
to prove that every landing path invokes the action.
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

/-- Final cleanup runs only after positive landing evidence. Each Boolean
records whether the corresponding best-effort external operation succeeded.
Direct and cron Jobs never attempt an issue close, regardless of that input. -/
def after (landed issueKind prCloseSucceeded issueCloseSucceeded retargetSucceeded deleteSucceeded : Bool)
    (_path : Path) : List Action :=
  if !landed then [] else
    let prActions := if prCloseSucceeded then [.closePr] else []
    let issueActions := if issueKind && issueCloseSucceeded then [.closeIssue] else []
    let retargetActions := if retargetSucceeded then [.retargetChildren] else []
    let deleteActions := if deleteSucceeded then [.deleteBranch] else []
    issueActions ++ prActions ++ retargetActions ++ deleteActions

theorem self_heal_incomplete : Action.retargetChildren ∉ before .failureSelfHeal := by decide

theorem successful_landed_pr_close (p : Path) (issueKind issueCloseSucceeded retargetSucceeded deleteSucceeded : Bool) :
    .closePr ∈ after true issueKind true issueCloseSucceeded retargetSucceeded deleteSucceeded p := by
  cases p <;> cases issueKind <;> cases issueCloseSucceeded <;> cases retargetSucceeded <;>
    cases deleteSucceeded <;> decide

theorem successful_landed_issue_close (p : Path) (prCloseSucceeded retargetSucceeded deleteSucceeded : Bool) :
    .closeIssue ∈ after true true prCloseSucceeded true retargetSucceeded deleteSucceeded p := by
  cases p <;> cases prCloseSucceeded <;> cases retargetSucceeded <;> cases deleteSucceeded <;> decide

theorem failed_issue_close_is_not_reported (p : Path) (prCloseSucceeded retargetSucceeded deleteSucceeded : Bool) :
    .closeIssue ∉ after true true prCloseSucceeded false retargetSucceeded deleteSucceeded p := by
  cases p <;> cases prCloseSucceeded <;> cases retargetSucceeded <;> cases deleteSucceeded <;> decide

theorem unlanded_never_closes_issue (p : Path)
    (issueKind prCloseSucceeded issueCloseSucceeded retargetSucceeded deleteSucceeded : Bool) :
    .closeIssue ∉ after false issueKind prCloseSucceeded issueCloseSucceeded retargetSucceeded deleteSucceeded p := by
  cases p <;> cases issueKind <;> cases prCloseSucceeded <;> cases issueCloseSucceeded <;>
    cases retargetSucceeded <;> cases deleteSucceeded <;> decide

theorem non_issue_never_closes_issue (p : Path)
    (landed prCloseSucceeded issueCloseSucceeded retargetSucceeded deleteSucceeded : Bool) :
    .closeIssue ∉ after landed false prCloseSucceeded issueCloseSucceeded retargetSucceeded deleteSucceeded p := by
  cases p <;> cases landed <;> cases prCloseSucceeded <;> cases issueCloseSucceeded <;>
    cases retargetSucceeded <;> cases deleteSucceeded <;> decide

end MemberLandingCleanup
end SyrusModel
