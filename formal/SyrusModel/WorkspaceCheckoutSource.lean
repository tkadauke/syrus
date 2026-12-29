/-!
# Workspace checkout-source selection

Mirrors the source precedence in `WorkflowWorkspace`: an existing checkout is
reused; otherwise an explicit checkpoint wins, then a published required
branch, the Job's published branch, durable prior progress, or the base for
genuinely new work. A required or published source that is unavailable fails
closed.

The domain abstracts Git and persistence reads to truthful availability and
identity flags. `workspaceMatches`, `checkpointMatches`, and `durableMatches`
mean that the selected ref resolves to the exact tree required by the caller;
they are premises, never conclusions inferred merely from a source category.
Clone transport, checkout recovery, local-source jobs, immutable grader
checkouts, deploy/main snapshots, external pull requests and commit-SHA
revisions are outside it. The theorem is unbounded over all Boolean inputs and
all modeled step requirements; there is no schedule bound because selection is
a pure decision made under WorkflowWorkspace's preparation lock.
-/

namespace SyrusModel
namespace WorkspaceCheckoutSource

/-- A failed tree is usable only on its owning storage. A failed snapshot
    must stop the repair. Only absence permits a verified durable retry. -/
inductive RepairSource where
  | snapshot | retryFromSource | unavailable
  deriving DecidableEq, Repr

def repair (blocked localTree snapshotComplete durableAvailable durableMatches : Bool) : RepairSource :=
  if blocked then .unavailable
  else if localTree then
    if snapshotComplete then .snapshot else .unavailable
  else if durableAvailable && durableMatches then .retryFromSource
  else .unavailable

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
  else if checkpointPresent then .checkpoint
  else if requiredDeclared then
    if requiredAvailable then .requiredBranch
    else .unavailable
  else if publishedRequired then
    if publishedAvailable then .publishedBranch
    else if priorMutation then
      if durableAvailable then .durableProgress else .unavailable
    else .unavailable
  else if priorMutation then
    if durableAvailable then .durableProgress else .unavailable
  else .base

def satisfies (requirement : Requirement) (source : Source) (workspaceMatches
    checkpointMatches durableMatches : Bool) : Prop :=
  (source = .priorWorkspace ∧ workspaceMatches = true) ∨
    match requirement with
    | .fresh => source = .base
    | .followUp => source = .publishedBranch
    | .checkpoint => source = .checkpoint ∧ checkpointMatches = true
    | .recovery => source = .durableProgress ∧ durableMatches = true
    | .integration => source = .requiredBranch ∨
        (source = .checkpoint ∧ checkpointMatches = true)

def coherent (requirement : Requirement) (workspacePresent workspaceMatches requiredDeclared
    checkpointPresent checkpointMatches publishedRequired priorMutation durableMatches : Bool) : Prop :=
  if workspacePresent then workspaceMatches = true
  else match requirement with
    | .fresh => requiredDeclared = false ∧ checkpointPresent = false ∧
        publishedRequired = false ∧ priorMutation = false
    | .followUp => requiredDeclared = false ∧ checkpointPresent = false ∧
        publishedRequired = true ∧ priorMutation = false
    | .checkpoint => requiredDeclared = false ∧ checkpointPresent = true ∧
        checkpointMatches = true
    | .recovery => requiredDeclared = false ∧ checkpointPresent = false ∧
        publishedRequired = false ∧ priorMutation = true ∧ durableMatches = true
    | .integration => requiredDeclared = true ∧
        (checkpointPresent = false ∨ checkpointMatches = true)

/-- Every successful coherent selection uses the source its step requires. -/
theorem successful_selection_is_required (requirement : Requirement)
    (workspacePresent workspaceMatches requiredDeclared requiredAvailable checkpointPresent
      checkpointMatches publishedRequired publishedAvailable priorMutation durableAvailable
      durableMatches : Bool)
    (h : coherent requirement workspacePresent workspaceMatches requiredDeclared checkpointPresent
      checkpointMatches publishedRequired priorMutation durableMatches)
    (ok : select workspacePresent requiredDeclared requiredAvailable checkpointPresent
      publishedRequired publishedAvailable priorMutation durableAvailable ≠ .unavailable) :
    satisfies requirement (select workspacePresent requiredDeclared requiredAvailable checkpointPresent
      publishedRequired publishedAvailable priorMutation durableAvailable)
      workspaceMatches checkpointMatches durableMatches := by
  cases requirement <;> cases workspacePresent <;> cases requiredDeclared <;>
    cases requiredAvailable <;> cases checkpointPresent <;> cases publishedRequired <;>
    cases publishedAvailable <;> cases priorMutation <;> cases durableAvailable <;>
    simp_all [coherent, select, satisfies]

/-- The unfixed merge-train path silently selected a member Job branch. -/
theorem before_merge_train_worker_hop_selected_wrong_tree :
    ¬ satisfies .integration .publishedBranch true true true := by simp [satisfies]

/-- A source retry quarantines even an existing checkout. The fetched HEAD,
not the earlier remote probe, determines whether the Step may start. -/
def retryCheckout (required : Nat) (fetched : Option Nat) : Source :=
  if fetched = some required then .checkpoint else .unavailable

theorem retry_selection_is_required (required : Nat) (fetched : Option Nat)
    (ok : retryCheckout required fetched ≠ .unavailable) :
    fetched = some required ∧
    satisfies .checkpoint (retryCheckout required fetched) false true false := by
  simp [retryCheckout] at ok
  refine ⟨ok, ?_⟩
  rw [retryCheckout, ite_eq_left ok]
  exact successful_selection_is_required .checkpoint false false false false true
    true false false false false false (by simp [coherent]) (by simp [select])

/-- Quarantine is only safe when no surviving process holds the checkout. -/
def mayPrepareRetry (present exclusive : Bool) : Bool := !present || exclusive

theorem held_checkout_is_never_replaced : mayPrepareRetry true false = false := rfl

end WorkspaceCheckoutSource
end SyrusModel
