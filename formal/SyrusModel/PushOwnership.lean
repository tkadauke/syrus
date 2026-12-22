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

/-!
The Ruby first holds the Repository row, then the chat-session row and, for a
Job branch, the owning Job row from the final ownership check through `git
push`. The protocol below models that non-atomic interval explicitly.
`ownershipValid` combines non-default classification, recorded-branch equality
and, for a claimed chat branch, the Coding Mode claim. `loseOwnership`
represents a default-branch change, branch reassignment, or claim release.
Database writers may take that step before or after publication, but a writer
cannot change an ownership row while the publisher holds its lock.
-/

structure ProtocolState where
  ownershipValid : Bool
  lockHeld : Bool
  unsafePush : Bool
  deriving DecidableEq, Repr

inductive ProtocolAction where
  | checkAndLock
  | loseOwnership
  | push
  | release
  deriving DecidableEq, Repr

def protocolStep (s : ProtocolState) : ProtocolAction → ProtocolState
  | .checkAndLock => if s.ownershipValid then { s with lockHeld := true } else s
  | .loseOwnership => if s.lockHeld then s else { s with ownershipValid := false }
  | .push =>
    if s.lockHeld && !s.ownershipValid
    then { s with unsafePush := true }
    else s
  | .release => { s with lockHeld := false }

def protocolSafe (s : ProtocolState) : Prop :=
  s.unsafePush = false ∧ (s.lockHeld = true → s.ownershipValid = true)

theorem protocol_step_preserves_safe (s : ProtocolState) (a : ProtocolAction)
    (h : protocolSafe s) : protocolSafe (protocolStep s a) := by
  rcases s with ⟨ownershipValid, lockHeld, unsafePush⟩
  cases ownershipValid <;> cases lockHeld <;> cases unsafePush <;>
    cases a <;> simp [protocolSafe, protocolStep] at h ⊢

/-- Every finite step-by-step interleaving of ownership loss and publication is
safe. The schedule is unbounded; row-lock acquisition and release delimit the
critical section rather than treating a whole attempt as atomic. -/
theorem every_protocol_interleaving_is_safe
    (initial : ProtocolState) (actions : List ProtocolAction)
    (h : protocolSafe initial) :
    protocolSafe (actions.foldl protocolStep initial) := by
  induction actions generalizing initial with
  | nil => exact h
  | cons action rest ih =>
    exact ih (protocolStep initial action) (protocol_step_preserves_safe initial action h)

/-- Without the row-lock exclusion, ownership can be lost between the check
and push. This is the interleaving the fixed protocol excludes. -/
theorem before_claim_loss_between_check_and_push_was_unsafe :
    let checked : ProtocolState := ⟨true, true, false⟩
    let claimLost := { checked with ownershipValid := false }
    (protocolStep claimLost .push).unsafePush = true := by decide

/-- Counterexample retained for the unfixed helper. -/
theorem before_default_branch_was_pushed :
    beforeDecide ⟨.workflow, .defaultBranch, true, false, false⟩ = .branch := by decide

end PushOwnership
end SyrusModel
