/-!
# Job-state reconciliation never restores an approval for another HEAD

This models the `failed`/`failed` arm of `ReconcileJobStatesJob::Plan.for`,
`failed_landing_start_blocker_with_ready_pr?`, and
`successful_publication_for_branch?`.  The Ruby searches older succeeded
Workflows; `publishedCurrentHead` is the existential result of that search:
one older Workflow published the Job's branch, its last implementation HEAD is
the PR's current observed HEAD, and every required immutable-HEAD review gate
is satisfied for that Workflow.

The finite fixture covers every combination of the eight decision facts.  The
theorems themselves quantify over all inputs in this Boolean abstraction.
-/

namespace SyrusModel
namespace JobStateReapproval

structure Input where
  failedPair : Bool
  landingStartBlocker : Bool
  approvalRecorded : Bool
  readyPr : Bool
  currentHeadKnown : Bool
  publishedCurrentHead : Bool
  immutableReviewsSatisfied : Bool
  evidenceValidAtApply : Bool
  deriving DecidableEq, Repr

/-- The old branch-only publication test. -/
def successfulPublicationBefore (i : Input) : Bool :=
  i.publishedCurrentHead

/-- A successful publication is evidence for this exact current HEAD and its
required reviews, rather than merely for a branch name. -/
def successfulPublication (i : Input) : Bool :=
  i.currentHeadKnown && i.publishedCurrentHead && i.immutableReviewsSatisfied

/-- The landing-start-blocker predicate after the fix. -/
def landingBlockerWithBoundApproval (i : Input) : Bool :=
  i.failedPair && i.landingStartBlocker && i.approvalRecorded && i.readyPr && successfulPublication i

/-- The only `Plan.for` arm that targets `approved`. -/
def plansApproved (i : Input) : Bool :=
  landingBlockerWithBoundApproval i

/-- `Plan#apply!` revalidates the evidence after taking the Job lock. -/
def restoresApproved (i : Input) : Bool :=
  plansApproved i && i.evidenceValidAtApply

/-- Headline property: every reconciler restoration carries a publication and
required-review proof for the currently observed implementation HEAD. -/
theorem restore_implies_current_head_reviewed (i : Input)
    (h : restoresApproved i = true) :
    i.currentHeadKnown = true ∧ i.publishedCurrentHead = true ∧
      i.immutableReviewsSatisfied = true ∧ i.evidenceValidAtApply = true := by
  simp_all [restoresApproved, plansApproved, landingBlockerWithBoundApproval, successfulPublication]

/-- Before the fix, a branch publication plus otherwise-ready PR could restore
approval even when the current HEAD had no immutable review evidence. -/
theorem before_restore_without_current_head_review :
    let i : Input := ⟨true, true, true, true, false, true, false, true⟩
    (i.failedPair && i.landingStartBlocker && i.approvalRecorded && i.readyPr &&
      successfulPublicationBefore i) = true ∧ restoresApproved i = false := by
  decide

/-- Without lock-time revalidation, a plan made for the reviewed HEAD can
restore approval after a concurrent poll replaces that HEAD. -/
theorem before_apply_restores_after_head_moves :
    let i : Input := ⟨true, true, true, true, true, true, true, false⟩
    plansApproved i = true ∧ restoresApproved i = false := by
  decide

end JobStateReapproval
end SyrusModel
