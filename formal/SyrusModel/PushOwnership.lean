/-!
# Pushes stay on refs owned by their workspace

This models the branch-publication decisions in `PushPendingCommitsJob#perform`,
`ChatWorkspace#backup_coding_checkout!`, and `GitRunner#push_owned_branch`.
Git authentication, commit creation, tag contents, and transport success are
outside the domain: they do not choose the destination ref. A chat's default-
branch backup is represented as `tag`; its per-chat tag is not a branch ref.

Each `Attempt` is one observation at the instant a push is checked. Thus an
arbitrary list represents every finite schedule of workspace pushes and Coding
Mode claim changes; claim changes between attempts simply produce different
`holdsJobClaim` values. Branch names are abstracted to their ownership class.
-/

namespace SyrusModel
namespace PushOwnership

inductive Context where
  | workflow
  | chat
  deriving DecidableEq, Repr

inductive Target where
  | defaultBranch
  | nondefaultBranch
  deriving DecidableEq, Repr

inductive Decision where
  | branch
  | tag
  | refuse
  deriving DecidableEq, Repr

structure Attempt where
  context : Context
  target : Target
  currentMatchesRecorded : Bool
  branchHasJob : Bool
  holdsJobClaim : Bool
  deriving DecidableEq, Repr

/-- The old shared helper checked equality with the recorded owner but did not
exclude the default branch. A corrupt Job whose recorded branch was the default
therefore reached `git push`. -/
def beforeDecide (a : Attempt) : Decision :=
  match a.context with
  | .workflow => if a.currentMatchesRecorded then .branch else .refuse
  | .chat =>
    if a.target == .defaultBranch then .tag
    else if !a.currentMatchesRecorded then .refuse
    else if a.branchHasJob && !a.holdsJobClaim then .refuse
    else .branch

/-- Current Ruby decision: the shared helper rejects the default branch, a
workflow publishes only its recorded Job branch, and a chat publishes either
its recorded standalone branch or a claimed Job branch. -/
def decide (a : Attempt) : Decision :=
  match a.context with
  | .workflow =>
    if a.target == .defaultBranch then .refuse
    else if a.currentMatchesRecorded then .branch
    else .refuse
  | .chat =>
    if a.target == .defaultBranch then .tag
    else if !a.currentMatchesRecorded then .refuse
    else if a.branchHasJob then
      if a.holdsJobClaim then .branch else .refuse
    else .branch

def safe (a : Attempt) : Prop :=
  decide a = .branch →
    a.target ≠ .defaultBranch ∧
      (a.context = .workflow → a.currentMatchesRecorded = true) ∧
      (a.context = .chat →
        a.currentMatchesRecorded = true ∧
          (a.branchHasJob = false ∨ a.holdsJobClaim = true))

theorem push_is_owned (a : Attempt) : safe a := by
  rcases a with ⟨context, target, currentMatchesRecorded, branchHasJob, holdsJobClaim⟩
  cases context <;> cases target <;> cases currentMatchesRecorded <;>
    cases branchHasJob <;> cases holdsJobClaim <;> simp [safe, decide]

/-- Every finite ordering of attempts is safe; the list is unbounded. -/
theorem every_schedule_is_safe (schedule : List Attempt) :
    ∀ a ∈ schedule, safe a := by
  intro a _
  exact push_is_owned a

/-- Counterexample retained for the unfixed helper. -/
theorem before_default_branch_was_pushed :
    beforeDecide ⟨.workflow, .defaultBranch, true, false, false⟩ = .branch := by decide

end PushOwnership
end SyrusModel
