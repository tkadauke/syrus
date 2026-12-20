/-!
# Workspace checkout source selection

`WorkflowWorkspace` first reuses an existing checkout or reconstructs a missing
one from a checkpoint, the published Job branch, or the base. A Step whose
Workflow records `workspace_required_branch` has a stronger contract: after
either path, verification must leave it on that branch or fail. Merge-train
build records that requirement after publishing its integration branch.

The model deliberately abstracts git object identity into `requiredAvailable`.
It covers the source-selection order, not clone transport, local-source Jobs,
external PRs, or exact-SHA snapshot modes (main grader, deploy, visual diff).
-/

namespace SyrusModel
namespace WorkspaceCheckout

inductive Source where
  | priorWorkspace | checkpoint | publishedHead | base | requiredBranch | unavailable
  deriving DecidableEq, Repr

structure Input where
  workspaceExists : Bool
  checkpointExists : Bool
  publishedHeadExists : Bool
  requiredBranch : Bool
  requiredAvailable : Bool
  deriving DecidableEq, Repr

/-- The ordinary reconstruction choice, before a Step-specific required branch
is enforced. -/
def reconstructedSource (i : Input) : Source :=
  if i.workspaceExists then .priorWorkspace
  else if i.checkpointExists then .checkpoint
  else if i.publishedHeadExists then .publishedHead
  else .base

/-- Fixed behavior: a required source is either selected or setup fails; it is
never silently replaced by the ordinary reconstruction choice. -/
def selectedSource (i : Input) : Source :=
  if i.requiredBranch then
    if i.requiredAvailable then .requiredBranch else .unavailable
  else reconstructedSource i

/-- Old behavior from the production wrong-tree run: a missing workspace could
reconstruct an ordinary member/base checkout without enforcing the train's
local-only integration branch. -/
def selectedSourceBefore (i : Input) : Source := reconstructedSource i

theorem old_merge_train_can_select_base :
    selectedSourceBefore ⟨false, false, false, true, false⟩ = .base := by decide

/-- For every input in the model domain, setup returns the kind-required source
or reports it unavailable. -/
theorem required_source_never_substituted (i : Input) (h : i.requiredBranch = true) :
    selectedSource i = .requiredBranch ∨ selectedSource i = .unavailable := by
  simp [selectedSource, h]

theorem ordinary_source_precedence (i : Input) (h : i.requiredBranch = false) :
    selectedSource i = reconstructedSource i := by simp [selectedSource, h]

end WorkspaceCheckout
end SyrusModel
