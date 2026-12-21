/-!
# Workspace checkout-source selection

Mirrors the source precedence in `WorkflowWorkspace`: an existing checkout is
reused; otherwise a published required branch wins, then a checkpoint, the
Job's published branch, durable prior progress, or the base for genuinely new
work. A required or published source that is unavailable fails closed.

The domain abstracts Git and persistence reads to truthful availability flags.
Clone transport, checkout recovery, local-source jobs, immutable grader
checkouts, deploy/main snapshots, external pull requests and commit-SHA
revisions are outside it. The theorem is unbounded over all Boolean inputs and
all modeled step requirements; there is no schedule bound because selection is
a pure decision made under WorkflowWorkspace's preparation lock.
-/

namespace SyrusModel
namespace WorkspaceCheckoutSource

inductive Requirement where
  | fresh | followUp | checkpoint | recovery | integration
  deriving DecidableEq, Repr

inductive Source where
  | priorWorkspace | requiredBranch | checkpoint | publishedBranch
  | durableProgress | base | unavailable
  deriving DecidableEq, Repr

def select (workspacePresent requiredDeclared requiredAvailable checkpointPresent
    publishedRequired publishedAvailable priorMutation durableAvailable : Bool) : Source :=
  if workspacePresent then .priorWorkspace
  else if requiredDeclared then
    if requiredAvailable then .requiredBranch
    else if checkpointPresent then .checkpoint else .unavailable
  else if checkpointPresent then .checkpoint
  else if publishedRequired then
    if publishedAvailable then .publishedBranch
    else if priorMutation then
      if durableAvailable then .durableProgress else .unavailable
    else .unavailable
  else if priorMutation then
    if durableAvailable then .durableProgress else .unavailable
  else .base

def satisfies (requirement : Requirement) (source : Source) : Prop :=
  source = .priorWorkspace ∨
    match requirement with
    | .fresh => source = .base
    | .followUp => source = .publishedBranch
    | .checkpoint => source = .checkpoint
    | .recovery => source = .durableProgress
    | .integration => source = .requiredBranch ∨ source = .checkpoint

def coherent (requirement : Requirement) (workspacePresent requiredDeclared checkpointPresent
    publishedRequired priorMutation : Bool) : Prop :=
  workspacePresent = true ∨
    match requirement with
    | .fresh => requiredDeclared = false ∧ checkpointPresent = false ∧
        publishedRequired = false ∧ priorMutation = false
    | .followUp => requiredDeclared = false ∧ checkpointPresent = false ∧
        publishedRequired = true ∧ priorMutation = false
    | .checkpoint => requiredDeclared = false ∧ checkpointPresent = true
    | .recovery => requiredDeclared = false ∧ checkpointPresent = false ∧
        publishedRequired = false ∧ priorMutation = true
    | .integration => requiredDeclared = true

/-- Every successful coherent selection uses the source its step requires. -/
theorem successful_selection_is_required (requirement : Requirement)
    (workspacePresent requiredDeclared requiredAvailable checkpointPresent
      publishedRequired publishedAvailable priorMutation durableAvailable : Bool)
    (h : coherent requirement workspacePresent requiredDeclared checkpointPresent
      publishedRequired priorMutation)
    (ok : select workspacePresent requiredDeclared requiredAvailable checkpointPresent
      publishedRequired publishedAvailable priorMutation durableAvailable ≠ .unavailable) :
    satisfies requirement (select workspacePresent requiredDeclared requiredAvailable checkpointPresent
      publishedRequired publishedAvailable priorMutation durableAvailable) := by
  cases requirement <;> cases workspacePresent <;> cases requiredDeclared <;>
    cases requiredAvailable <;> cases checkpointPresent <;> cases publishedRequired <;>
    cases publishedAvailable <;> cases priorMutation <;> cases durableAvailable <;>
    simp [coherent, select, satisfies] at h ok ⊢

/-- The unfixed merge-train path silently selected a member Job branch. -/
theorem before_merge_train_worker_hop_selected_wrong_tree :
    ¬ satisfies .integration .publishedBranch := by simp [satisfies]

end WorkspaceCheckoutSource
end SyrusModel
