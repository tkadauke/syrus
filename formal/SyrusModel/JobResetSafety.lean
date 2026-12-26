/-!
# Job reset safety across landing and merge

`ResetJobs::Operation#call` first performs an unlocked preflight, then takes the
Job row lock and repeats that check before it closes the PR or removes refs.
`LandingQueueProcessor#land` takes the same lock before changing an approved Job
to landing. A merge is reachable only after that landing transition. The reset
keeps the lock through remote cleanup and `restart!`.

The finite model covers every one of the 12 order-preserving schedules of a
two-step reset (preflight, locked commit), landing start, and merge. Calls whose
guards reject are terminal no-ops. Its domain is one approved, non-merge-train,
unstacked Job with a PR, branch, and checkpoint ref; one reset, one landing
start, and one merge; serializable Job-row locking; and merge only after landing.
Failures during remote cleanup, external/manual merges that do not pass through
landing, multiple resets or landing attempts, and shared/stack refs are outside
the model.
-/

namespace SyrusModel
namespace JobResetSafety

inductive JobState where
  | approved | landing | merged | queued
  deriving DecidableEq, Repr

structure State where
  job : JobState
  resetPc : Nat
  preflightPassed : Bool
  landingDone : Bool
  mergeDone : Bool
  everProtected : Bool
  pullRequestClosed : Bool
  branchDeleted : Bool
  checkpointDeleted : Bool
  deriving DecidableEq, Repr

def protectedJob (job : JobState) : Bool := job == .landing || job == .merged

/-- Restart is available only for a terminal/retry-exhausted Job, represented
    by `queued` in this finite model. Its locked commit closes the source and
    creates a replacement, but cannot touch a landing or merged Job. -/
def restartEligible (job : JobState) : Bool := job == .queued

structure RestartResult where
  source : JobState
  sourceClosed : Bool
  replacementCreated : Bool
  deriving DecidableEq, Repr

def restartCommit (job : JobState) : RestartResult :=
  if restartEligible job then
    { source := .queued, sourceClosed := true, replacementCreated := true }
  else
    { source := job, sourceClosed := false, replacementCreated := false }

theorem restart_never_closes_landing_or_merged (job : JobState)
    (hProtected : protectedJob job = true) :
    (restartCommit job).sourceClosed = false := by
  cases job <;> simp [protectedJob, restartCommit, restartEligible] at hProtected ⊢

def resetStep (s : State) : State :=
  match s.resetPc with
  | 0 => { s with resetPc := 1, preflightPassed := s.job == .approved }
  | 1 =>
      if s.preflightPassed && s.job == .approved then
        let s := { s with resetPc := 2 }
        let s := { s with job := JobState.queued }
        let s := { s with pullRequestClosed := true }
        let s := { s with branchDeleted := true }
        { s with checkpointDeleted := true }
      else { s with resetPc := 2 }
  | _ => s

def landingStep (s : State) : State :=
  if !s.landingDone && s.job == .approved then
    let s := { s with job := .landing }
    let s := { s with landingDone := true }
    { s with everProtected := true }
  else { s with landingDone := true }

def mergeStep (s : State) : State :=
  if !s.mergeDone && s.job == .landing then
    let s := { s with job := .merged }
    let s := { s with mergeDone := true }
    { s with everProtected := true }
  else { s with mergeDone := true }

inductive Actor where | reset | landing | merge
  deriving DecidableEq, Repr

def step (s : State) : Actor → State
  | .reset => resetStep s
  | .landing => landingStep s
  | .merge => mergeStep s

def initial : State := {
  job := .approved, resetPc := 0, preflightPassed := false,
  landingDone := false, mergeDone := false, everProtected := false,
  pullRequestClosed := false,
  branchDeleted := false, checkpointDeleted := false
}

def schedules : Nat → Nat → Nat → List (List Actor)
  | 0, 0, 0 => [[]]
  | r + 1, 0, 0 => (schedules r 0 0).map (.reset :: ·)
  | 0, l + 1, 0 => (schedules 0 l 0).map (.landing :: ·)
  | 0, 0, m + 1 => (schedules 0 0 m).map (.merge :: ·)
  | r + 1, l + 1, 0 =>
      (schedules r (l + 1) 0).map (.reset :: ·) ++
      (schedules (r + 1) l 0).map (.landing :: ·)
  | r + 1, 0, m + 1 =>
      (schedules r 0 (m + 1)).map (.reset :: ·) ++
      (schedules (r + 1) 0 m).map (.merge :: ·)
  | 0, l + 1, m + 1 =>
      (schedules 0 l (m + 1)).map (.landing :: ·) ++
      (schedules 0 (l + 1) m).map (.merge :: ·)
  | r + 1, l + 1, m + 1 =>
      (schedules r (l + 1) (m + 1)).map (.reset :: ·) ++
      (schedules (r + 1) l (m + 1)).map (.landing :: ·) ++
      (schedules (r + 1) (l + 1) m).map (.merge :: ·)

def trace (schedule : List Actor) : List State := schedule.scanl step initial

def safeState (s : State) : Bool :=
  !s.everProtected || (!s.pullRequestClosed && !s.branchDeleted && !s.checkpointDeleted)

def safeSchedule (schedule : List Actor) : Bool := (trace schedule).all safeState

theorem twelve_schedules : (schedules 2 1 1).length = 12 := by native_decide

/-- Every state in every schedule preserves all remote state once the Job is
landing or merged. -/
theorem reset_never_destroys_landing_or_merged :
    (schedules 2 1 1).all safeSchedule = true := by native_decide

/-- Without the locked recheck, landing can start after preflight and the reset
then destroys its remote state. This is the counterexample for the unfixed
implementation. -/
def unfixedResetCommit (s : State) : State :=
  if s.preflightPassed then
    let s := { s with job := JobState.queued }
    let s := { s with pullRequestClosed := true }
    let s := { s with branchDeleted := true }
    { s with checkpointDeleted := true }
  else s

theorem before_locked_recheck_destroys_landing :
    let checked := resetStep initial
    let landing := landingStep checked
    protectedJob landing.job = true ∧ (unfixedResetCommit landing).everProtected = true ∧
      (unfixedResetCommit landing).branchDeleted = true := by
  decide

end JobResetSafety
end SyrusModel
