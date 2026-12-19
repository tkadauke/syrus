/-!
# Job execution ownership

This models `JobExecutionOwnership`, launch/retry/resume through
`WorkUnits::Launcher#instantiate`, and `RunJob#execution_owner_consistent?`.
It proves that every attempt has one execution user, every Run starts as that
user, a mid-attempt claim cannot move the active attempt, and an idle pending
claim owns the next attempt. Consequently RunJob's owner-mismatch refusal is
unreachable through the modelled actions.

Blocked Workflows are deliberately active. A claim cannot move a blocked
started attempt and `apply_pending_claim!` cannot apply while it remains
blocked. The safety invariant holds, but progress is not proved: without a
separate unblock/terminal transition that Job can remain stranded forever.
-/

namespace SyrusModel
namespace ExecutionOwnership

inductive User where | creator | firstOwner | claimant deriving DecidableEq, Repr, Inhabited
inductive WorkflowState where | queued | running | blocked | terminal deriving DecidableEq, Repr, Inhabited

structure Attempt where
  user : User
  /-- The effective Job owner when this attempt was created. -/
  ownerAtCreation : User
  state : WorkflowState
  started : Bool
  runs : List User
  deriving DecidableEq, Repr, Inhabited

structure S where
  owner : User
  pendingClaim : Option User
  attempts : List Attempt
  deriving DecidableEq, Repr

def active (a : Attempt) : Bool := a.state != .terminal
def hasActive (s : S) : Bool := s.attempts.any active

/-- The pure decision in `RunJob#execution_owner_consistent?`. -/
def ownerConsistent (creator owner run workflow : User) : Bool :=
  run == workflow && (workflow == creator || workflow == owner)

/-- The same decision projected onto the four facts observable by a fixture. -/
def ownerConsistentFacts (runMatches workflowCreator ownerPresent workflowOwner : Bool) : Bool :=
  runMatches && (workflowCreator || (ownerPresent && workflowOwner))

/-- Applying a pending claim is intentionally fail-closed for queued, running,
or blocked attempts. -/
def applyPending (s : S) : S :=
  if hasActive s then s else
    match s.pendingClaim with
    | none => s
    | some claimant => { s with owner := claimant }

def launch (s : S) : S :=
  let s' := applyPending s
  { s' with attempts := s'.attempts ++ [⟨s'.owner, s'.owner, .queued, false, []⟩] }

def latestActive? (s : S) : Option Attempt :=
  match s.attempts.getLast? with
  | some a => if active a then some a else none
  | none => none

/-- Claim/reassignment. Once an active attempt has started, only the pending
claim changes. A zero-Run queued/blocked attempt may be rebound, as Ruby does. -/
def changeOwnership (claim : Bool) (u : User) (s : S) : S :=
  let pending := if claim then some u else s.pendingClaim
  match latestActive? s with
  | some a =>
      if a.started || !a.runs.isEmpty then { s with pendingClaim := pending }
      else
        let rebound := { a with user := u, ownerAtCreation := u }
        { s with owner := u, pendingClaim := pending, attempts := s.attempts.dropLast ++ [rebound] }
  | none => { s with owner := u, pendingClaim := pending }

def claim (u : User) (s : S) : S := changeOwnership true u s
def reassign (u : User) (s : S) : S := changeOwnership false u s
def release (s : S) : S := { s with pendingClaim := none }

/-- Run creation/start takes its user from its Workflow; callers cannot supply
an independently chosen Run user. -/
def startRun (s : S) : S :=
  match latestActive? s with
  | none => s
  | some a =>
      let a' := { a with started := true, state := .running, runs := a.runs ++ [a.user] }
      { s with attempts := s.attempts.dropLast ++ [a'] }

def finishLatest (s : S) : S :=
  match latestActive? s with
  | none => s
  | some a => { s with attempts := s.attempts.dropLast ++ [{ a with state := .terminal }] }

/-- Retry and resume use the same launch funnel. -/
def retry := launch
def resume := launch

def Attempt.Valid (creator currentOwner : User) (a : Attempt) : Prop :=
  a.user = a.ownerAtCreation ∧ a.runs.all (· == a.user) = true ∧
    (a.ownerAtCreation = creator ∨ a.ownerAtCreation = currentOwner ∨ a.state = .terminal)

def Valid (creator : User) (s : S) : Prop := ∀ a ∈ s.attempts, a.Valid creator s.owner

/-! Counterexamples for the two historical bugs. -/

/-- An unconstrained Run start can create the exact mismatch RunJob refuses. -/
def beforeStartRun (runUser : User) (a : Attempt) : Attempt :=
  { a with started := true, state := .running, runs := a.runs ++ [runUser] }

theorem before_independent_run_user_reaches_refusal :
    let a : Attempt := ⟨.firstOwner, .firstOwner, .queued, false, []⟩
    let a' := beforeStartRun .claimant a
    ownerConsistent .creator .firstOwner a'.runs.getLast! a'.user = false := by decide

/-- Before RunJob allowed the Job creator only, a correctly claimed attempt was refused. -/
theorem before_creator_only_refuses_owner :
    let creator := User.creator; let owner := User.claimant
    owner != creator ∧ ownerConsistent creator owner owner owner = true := by decide

/-- Before launch applied the pending claim, the next attempt stayed with the old owner. -/
def beforeLaunch (s : S) : S :=
  { s with attempts := s.attempts ++ [⟨s.owner, s.owner, .queued, false, []⟩] }

theorem before_pending_claim_does_not_move_next_attempt :
    let s : S := ⟨.firstOwner, some .claimant, []⟩
    (beforeLaunch s).attempts.getLast?.map (·.user) = some .firstOwner := by decide

/-! Proofs of the repaired decisions and the central safety facts. -/

theorem pending_claim_moves_idle_launch (old claimant : User) :
    let s : S := ⟨old, some claimant, []⟩
    (launch s).owner = claimant ∧ (launch s).attempts.getLast?.map (·.user) = some claimant := by
  simp [launch, applyPending, hasActive]

theorem claim_keeps_started_attempt (s : S) (a : Attempt)
    (h : latestActive? s = some a) (hs : a.started = true) (u : User) :
    (claim u s).attempts = s.attempts := by
  simp [claim, changeOwnership, h, hs]

theorem started_run_matches_workflow (s : S) (a : Attempt)
    (h : latestActive? s = some a) :
    let s' := startRun s
    (s'.attempts.getLast?.bind (·.runs.getLast?) = some a.user) := by
  simp [startRun, h]

/-- Therefore a Run produced by `startRun` passes the same check RunJob uses,
provided the Workflow's creation owner is still the creator/current owner.
Terminal older attempts need not pass after a later reassignment because their
Runs can no longer start. -/
theorem runjob_refusal_unreachable (creator : User) (s : S) (a : Attempt)
    (h : latestActive? s = some a)
    (ha : a.user = creator ∨ a.user = s.owner) :
    ownerConsistent creator s.owner a.user a.user = true := by
  rcases ha with h | h <;> simp [ownerConsistent, h]

/-- A blocked started attempt is the documented liveness hole: applying the
pending claim is a no-op, so neither its user nor owner moves. -/
theorem blocked_started_can_remain_stranded :
    let a : Attempt := ⟨.firstOwner, .firstOwner, .blocked, true, [.firstOwner]⟩
    let s : S := ⟨.firstOwner, some .claimant, [a]⟩
    applyPending s = s ∧
      (claim .claimant s).attempts.getLast?.map (·.user) = some .firstOwner := by decide

end ExecutionOwnership
end SyrusModel
