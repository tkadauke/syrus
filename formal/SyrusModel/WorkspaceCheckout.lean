/-!
# Workspace checkout source selection

`WorkflowWorkspace` first reuses an existing checkout or reconstructs a missing
one from a checkpoint, the published Job branch, or the base. A Step whose
Workflow records `workspace_required_branch` has a stronger contract: after
either path, verification must leave it on that branch or fail. Merge trains
also record an expected integration SHA; for them, a stale branch is reset
from the expected local object or a published checkpoint, and its name alone
is not sufficient. Other producers, including Coworker Workflows, have the
branch-only contract Ruby applies when they do not carry a `merge_train_id`.

The model represents the presence of that stronger contract explicitly with
`expectedShaPresent`, then models exact object identity through
`requiredTipMatches` and the two sources from which the expected object can be
restored. It abstracts the database and git lookups that produce those
Booleans. It covers ordinary setup, not clone transport, local-source Jobs,
external PRs, exact-SHA snapshot modes (main grader, deploy, visual diff),
recovery overrides, or the deliberate `git_operation_in_progress?`
preservation path. That last path belongs to a conflict-resolution Step whose
required source is the in-progress Git state; switching or resetting it would
destroy the state the next agent must resolve.
-/

namespace SyrusModel
namespace WorkspaceCheckout

inductive Source where
  | priorWorkspace | checkpoint | publishedHead | base
  | requiredBranchOnly | requiredTip | restoredLocalObject | restoredCheckpoint | unavailable
  deriving DecidableEq, Repr

structure Input where
  workspaceExists : Bool
  checkpointExists : Bool
  publishedHeadExists : Bool
  requiredBranch : Bool
  alreadyOnRequired : Bool
  requiredBranchAvailable : Bool
  expectedShaPresent : Bool
  requiredTipMatches : Bool
  expectedObjectPresent : Bool
  requiredCheckpointPresent : Bool
  deriving DecidableEq, Repr

/-- The ordinary reconstruction choice, before a Step-specific required branch
is enforced. -/
def reconstructedSource (i : Input) : Source :=
  if i.workspaceExists then .priorWorkspace
  else if i.checkpointExists then .checkpoint
  else if i.publishedHeadExists then .publishedHead
  else .base

/-- Enforce the recorded integration SHA after reaching the required branch. -/
def enforceRequiredTip (i : Input) : Source :=
  if i.requiredTipMatches then .requiredTip
  else if i.expectedObjectPresent then .restoredLocalObject
  else if i.requiredCheckpointPresent then .restoredCheckpoint
  else .unavailable

/-- Fixed behavior: a required source is selected at its exact recorded tip,
restored to that tip, or setup fails. A same-named stale branch is never
accepted as the required tree. -/
def selectedSource (i : Input) : Source :=
  if i.requiredBranch then
    if i.alreadyOnRequired || i.requiredBranchAvailable then
      if i.expectedShaPresent then enforceRequiredTip i else .requiredBranchOnly
    else .unavailable
  else reconstructedSource i

/-- Old behavior from the production wrong-tree run: a missing workspace could
reconstruct an ordinary member/base checkout without enforcing the train's
local-only integration branch. -/
def selectedSourceBefore (i : Input) : Source := reconstructedSource i

theorem old_merge_train_can_select_base :
    selectedSourceBefore ⟨false, false, false, true, false, false, true, false, false, false⟩ = .base := by decide

/-- For every input in the model domain, successful required-source setup ends
at the recorded exact tree, whether it was already checked out or restored
from either durable source. Otherwise setup reports the source unavailable. -/
theorem required_sha_source_never_substituted (i : Input)
    (required : i.requiredBranch = true) (expected : i.expectedShaPresent = true) :
    selectedSource i = .requiredTip ∨
    selectedSource i = .restoredLocalObject ∨
    selectedSource i = .restoredCheckpoint ∨
    selectedSource i = .unavailable := by
  rcases i with ⟨workspace, checkpoint, published, required, onRequired,
    branchAvailable, expectedPresent, tipMatches, objectPresent, checkpointPresent⟩
  cases onRequired <;> cases branchAvailable <;> cases tipMatches <;>
    cases objectPresent <;> cases checkpointPresent <;>
    simp_all [selectedSource, enforceRequiredTip]

/-- A required-branch producer without a recorded expected SHA gets exactly
the branch-only contract implemented by Ruby: setup reaches the named branch
or reports it unavailable, but makes no stronger object-identity claim. -/
theorem branch_only_source_never_substituted (i : Input)
    (required : i.requiredBranch = true) (expected : i.expectedShaPresent = false) :
    selectedSource i = .requiredBranchOnly ∨ selectedSource i = .unavailable := by
  rcases i with ⟨workspace, checkpoint, published, required, onRequired,
    branchAvailable, expectedPresent, tipMatches, objectPresent, checkpointPresent⟩
  cases onRequired <;> cases branchAvailable <;>
    simp_all [selectedSource]

theorem ordinary_source_precedence (i : Input) (h : i.requiredBranch = false) :
    selectedSource i = reconstructedSource i := by simp [selectedSource, h]

end WorkspaceCheckout
end SyrusModel
