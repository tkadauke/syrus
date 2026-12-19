/-!
# Job execution ownership

This models `JobExecutionOwnership`, launch/retry/resume through
`WorkUnits::Launcher#instantiate`, and `RunJob#execution_owner_consistent?`.
It proves by induction over every finite interleaving of the modelled actions
that an active attempt has one permitted execution user, every Run has that
same user, a mid-attempt claim cannot move it, and an idle pending claim owns
the next attempt. Consequently RunJob's owner-mismatch refusal is unreachable.

Whether an attempt can move depends on execution, not Workflow state. Applying
a pending claim rebinds a queued, running, or blocked attempt when no Run has
started, while an attempt with a started Run remains pinned.
-/

namespace SyrusModel.ExecutionOwnership

inductive User where | creator | firstOwner | claimant deriving DecidableEq, Repr, Inhabited
inductive WorkflowState where | queued | running | blocked | terminal deriving DecidableEq, Repr, Inhabited

structure Attempt where
  user : User
  state : WorkflowState
  queuedRuns : List User
  startedRuns : List User
  deriving DecidableEq, Repr, Inhabited

/-- Terminal Workflows remain in `history`; `current` is the sole active one. -/
structure S where
  owner : User
  pendingClaim : Option User
  history : List Attempt
  current : Option Attempt
  deriving DecidableEq, Repr

def ownerConsistent (creator owner run workflow : User) : Bool :=
  run == workflow && (workflow == creator || workflow == owner)

def ownerConsistentFacts (runMatches workflowCreator ownerPresent workflowOwner : Bool) : Bool :=
  runMatches && (workflowCreator || (ownerPresent && workflowOwner))

def rebindAttempt (u : User) (a : Attempt) : Attempt :=
  { a with user := u, queuedRuns := a.queuedRuns.map (fun _ => u) }

/-- A Run with `started_at` pins the attempt. Queued Runs are rebound with it. -/
def changeOwnership (creator : User) (claim : Bool) (u : User) (s : S) : S :=
  let pending := if claim then some u else s.pendingClaim
  if u == s.owner then { s with pendingClaim := pending } else
    match s.current with
    | some a =>
        if a.startedRuns.isEmpty then
          { s with owner := u, pendingClaim := pending, current := some (rebindAttempt u a) }
        else if claim || a.user != creator then { s with pendingClaim := some u }
        else { s with owner := u }
    | none => { s with owner := u, pendingClaim := pending }

def claim (creator u : User) (s : S) : S := changeOwnership creator true u s
def reassign (creator u : User) (s : S) : S := changeOwnership creator false u s
def release (s : S) : S := { s with pendingClaim := none }

def applyPending (creator : User) (s : S) : S :=
  match s.pendingClaim with
  | none => s
  | some claimant => claim creator claimant s

/-- An active attempt is returned rather than duplicated, as in the launcher. -/
def launch (creator : User) (s : S) : S :=
  if s.current.isSome then applyPending creator s else
    let s' := applyPending creator s
    { s' with current := some ⟨s'.owner, .queued, [], []⟩ }

/-- Run creation takes its user from its Workflow but does not pin ownership. -/
def createRun (s : S) : S :=
  match s.current with
  | none => s
  | some a =>
      { s with current := some { a with queuedRuns := a.queuedRuns ++ [a.user] } }

/-- Starting a Run records `started_at` and pins the whole attempt. -/
def startRun (s : S) : S :=
  match s.current with
  | none => s
  | some a =>
      let withRun : Attempt := { a with state := .running, startedRuns := a.startedRuns ++ [a.user] }
      { s with current := some withRun }

def finish (s : S) : S :=
  match s.current with
  | none => s
  | some a => { s with history := s.history ++ [{ a with state := .terminal }], current := none }

def retry := launch
def resume := launch

inductive Action where
  | claim (u : User) | reassign (u : User) | release | launch | createRun | startRun | finish | retry | resume
  deriving DecidableEq, Repr

def step (creator : User) (s : S) : Action → S
  | .claim u => claim creator u s
  | .reassign u => reassign creator u s
  | .release => release s
  | .launch => launch creator s
  | .createRun => createRun s
  | .startRun => startRun s
  | .finish => finish s
  | .retry => retry creator s
  | .resume => resume creator s

def initial (creator : User) : S := ⟨creator, none, [], none⟩
def run (creator : User) (actions : List Action) : S :=
  actions.foldl (step creator) (initial creator)

def Attempt.runsMatch (a : Attempt) : Prop :=
  (∀ u ∈ a.queuedRuns, u = a.user) ∧ (∀ u ∈ a.startedRuns, u = a.user)

/-- History is internally consistent; the active Workflow additionally belongs
to the creator or current Job owner. -/
def Safe (creator : User) (s : S) : Prop :=
  (∀ a ∈ s.history, a.runsMatch) ∧
  match s.current with
  | none => True
  | some a => a.runsMatch ∧ (a.user = creator ∨ a.user = s.owner)

/-! Counterexamples for the historical bugs. -/

def beforeStartRun (runUser : User) (a : Attempt) : Attempt :=
  { a with state := .running, startedRuns := a.startedRuns ++ [runUser] }

theorem before_independent_run_user_reaches_refusal :
    let a : Attempt := ⟨.firstOwner, .queued, [], []⟩
    let a' := beforeStartRun .claimant a
    ownerConsistent .creator .firstOwner a'.startedRuns.getLast! a'.user = false := by decide

theorem before_creator_only_refuses_owner :
    let creator := User.creator; let owner := User.claimant
    owner != creator ∧ ownerConsistent creator owner owner owner = true := by decide

def beforeLaunch (s : S) : S :=
  if s.current.isSome then s else { s with current := some ⟨s.owner, .queued, [], []⟩ }

theorem before_pending_claim_does_not_move_next_attempt :
    let s : S := ⟨.firstOwner, some .claimant, [], none⟩
    (beforeLaunch s).current.map (·.user) = some .firstOwner := by decide

/-- Before reassignment was deferred, it moved the Job owner but left a
started Workflow pinned, making its next Run fail RunJob's owner check. -/
def beforeReassign (u : User) (s : S) : S := { s with owner := u }

theorem before_started_reassignment_reaches_refusal :
    let a : Attempt := ⟨.firstOwner, .running, [], [.firstOwner]⟩
    let s : S := ⟨.firstOwner, none, [], some a⟩
    let s' := beforeReassign .claimant s
    ownerConsistent .creator s'.owner a.user a.user = false := by decide

/-! Repaired decisions and the sequence-wide safety proof. -/

theorem pending_claim_moves_idle_launch (old claimant : User) :
    let s : S := ⟨old, some claimant, [], none⟩
    (launch old s).owner = claimant ∧ (launch old s).current.map (·.user) = some claimant := by
  by_cases h : claimant = old <;> simp [launch, applyPending, claim, changeOwnership, h]

theorem pending_claim_rebinds_unstarted_attempt (old claimant : User)
    (state : WorkflowState) :
    let a : Attempt := ⟨old, state, [old], []⟩
    let s : S := ⟨old, some claimant, [], some a⟩
    (applyPending old s).current.map (·.user) = some claimant ∧
      (applyPending old s).current.map (·.queuedRuns) = some [claimant] := by
  by_cases h : claimant = old <;>
    simp [applyPending, claim, changeOwnership, rebindAttempt, h]

theorem claim_keeps_started_attempt (s : S) (a : Attempt)
    (h : s.current = some a) (hs : a.startedRuns.isEmpty = false) (creator u : User) :
    (claim creator u s).current = s.current := by
  simp [claim, changeOwnership, h, hs]

theorem noncreator_reassignment_keeps_started_owner_pending (s : S) (a : Attempt)
    (h : s.current = some a) (hs : a.startedRuns.isEmpty = false) (creator u : User)
    (hu : u ≠ s.owner) (ha : a.user ≠ creator) :
    (reassign creator u s).owner = s.owner ∧
      (reassign creator u s).pendingClaim = some u := by
  simp [reassign, changeOwnership, h, hs, hu, ha]

theorem creator_reassignment_changes_owner_but_keeps_attempt (s : S) (a : Attempt)
    (h : s.current = some a) (hs : a.startedRuns.isEmpty = false) (creator u : User)
    (hu : u ≠ s.owner) (ha : a.user = creator) :
    (reassign creator u s).owner = u ∧ (reassign creator u s).current = some a := by
  simp [reassign, changeOwnership, h, hs, hu, ha]

/-- Ruby skips active-Workflow lookup when the requested owner is already the
effective owner, so a same-owner assignment preserves an earlier pending claim. -/
theorem same_owner_reassignment_preserves_pending (s : S) :
    (reassign .creator s.owner s).pendingClaim = s.pendingClaim := by
  simp [reassign, changeOwnership]

theorem started_run_matches_workflow (s : S) (a : Attempt)
    (h : s.current = some a) :
    (startRun s).current.bind (·.startedRuns.getLast?) = some a.user := by
  simp [startRun, h, List.getLast?_append]

theorem initial_safe (creator : User) : Safe creator (initial creator) := by
  simp [Safe, initial]

theorem launch_preserves_safe (creator : User) (s : S) (hs : Safe creator s) :
    Safe creator (launch creator s) := by
  cases hc : s.current with
  | some a =>
    cases hp : s.pendingClaim with
    | none => simpa [Safe, launch, applyPending, hc, hp] using hs
    | some u =>
      by_cases hu : u = s.owner
      · simpa [Safe, launch, applyPending, claim, changeOwnership, hc, hp, hu] using hs
      · by_cases hempty : a.startedRuns.isEmpty
        · simp_all [Safe, launch, applyPending, claim, changeOwnership, rebindAttempt,
            Attempt.runsMatch]
          exact hs.1
        · simpa [Safe, launch, applyPending, claim, changeOwnership, hc, hp, hu, hempty] using hs
  | none =>
    cases hp : s.pendingClaim with
    | none =>
      simp [Safe, launch, applyPending, hc, hp] at hs ⊢
      exact ⟨hs, by simp [Attempt.runsMatch]⟩
    | some u =>
      by_cases hu : u = s.owner
      · simp [Safe, launch, applyPending, claim, changeOwnership, hc, hp, hu] at hs ⊢
        exact ⟨hs, by simp [Attempt.runsMatch]⟩
      · simp [Safe, launch, applyPending, claim, changeOwnership, hc, hp, hu] at hs ⊢
        exact ⟨hs, by simp [Attempt.runsMatch]⟩

theorem step_preserves_safe (creator : User) (s : S) (action : Action)
    (hs : Safe creator s) : Safe creator (step creator s action) := by
  cases action with
  | claim u =>
    by_cases hu : u = s.owner
    · simpa [step, Safe, claim, changeOwnership, hu] using hs
    · cases hc : s.current with
      | none => simpa [step, Safe, claim, changeOwnership, hc, hu] using hs
      | some a =>
        by_cases hempty : a.startedRuns.isEmpty
        · simp_all [step, Safe, claim, changeOwnership, rebindAttempt, Attempt.runsMatch]
          exact hs.1
        · simpa [step, Safe, claim, changeOwnership, hc, hu, hempty] using hs
  | reassign u =>
    by_cases hu : u = s.owner
    · simpa [step, Safe, reassign, changeOwnership, hu] using hs
    · cases hc : s.current with
      | none => simpa [step, Safe, reassign, changeOwnership, hc, hu] using hs
      | some a =>
        by_cases hempty : a.startedRuns.isEmpty
        · simp_all [step, Safe, reassign, changeOwnership, rebindAttempt, Attempt.runsMatch]
          exact hs.1
        · by_cases ha : a.user = creator
          · simp [step, Safe, reassign, changeOwnership, hc, hu, hempty, ha] at hs ⊢
            exact hs
          · simpa [step, Safe, reassign, changeOwnership, hc, hu, hempty, ha] using hs
  | release => simpa [step, release, Safe] using hs
  | launch => exact launch_preserves_safe creator s hs
  | createRun =>
    cases hc : s.current with
    | none => simpa [step, Safe, createRun, hc] using hs
    | some a =>
      simp [step, Safe, createRun, hc, Attempt.runsMatch] at hs ⊢
      refine ⟨hs.1, ⟨?_, hs.2.1.2⟩, hs.2.2⟩
      intro u hu
      rcases hu with hu | hu
      · exact hs.2.1.1 u hu
      · exact hu
  | startRun =>
    cases hc : s.current with
    | none => simpa [step, Safe, startRun, hc] using hs
    | some a =>
      simp [step, Safe, startRun, hc, Attempt.runsMatch] at hs ⊢
      refine ⟨hs.1, ⟨hs.2.1.1, ?_⟩, hs.2.2⟩
      intro u hu
      rcases hu with hu | hu
      · exact hs.2.1.2 u hu
      · exact hu
  | finish =>
    cases hc : s.current with
    | none => simpa [step, Safe, finish, hc] using hs
    | some a =>
      simp [step, Safe, finish, hc] at hs ⊢
      intro a' ha'
      rcases ha' with ha' | rfl
      · exact hs.1 a' ha'
      · exact hs.2.1
  | retry => simpa [step, retry] using launch_preserves_safe creator s hs
  | resume => simpa [step, resume] using launch_preserves_safe creator s hs

theorem foldl_preserves_safe (creator : User) (s : S) (actions : List Action)
    (hs : Safe creator s) : Safe creator (actions.foldl (step creator) s) := by
  induction actions generalizing s with
  | nil => exact hs
  | cons action actions ih =>
    exact ih (step creator s action) (step_preserves_safe creator s action hs)

theorem every_action_sequence_safe (creator : User) (actions : List Action) :
    Safe creator (run creator actions) := by
  exact foldl_preserves_safe creator (initial creator) actions (initial_safe creator)

/-- Any Run that can start after an arbitrary action sequence uses its
Workflow's user and passes RunJob's owner check. -/
theorem runjob_refusal_unreachable (creator : User) (actions : List Action) (a : Attempt)
    (h : (run creator actions).current = some a) :
    ownerConsistent creator (run creator actions).owner a.user a.user = true := by
  have hs := every_action_sequence_safe creator actions
  rw [Safe, h] at hs
  rcases hs.2.2 with hu | hu <;> simp [ownerConsistent, hu]

theorem pending_claim_keeps_started_attempt :
    let a : Attempt := ⟨.firstOwner, .blocked, [], [.firstOwner]⟩
    let s : S := ⟨.firstOwner, some .claimant, [], some a⟩
    (applyPending .creator s).current = some a ∧
      (applyPending .creator s).owner = .firstOwner := by decide

end SyrusModel.ExecutionOwnership
