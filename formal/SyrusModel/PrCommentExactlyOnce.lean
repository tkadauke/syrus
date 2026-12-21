/-!
# Exactly-once qualifying pull-request comment feedback

This model splits each poller into interleavable observation and commit steps.
The Job row lock is represented by lockOwner; a poller that observes an
unowned comment retains it until workflow creation and comment ownership
commit together. Actions attempted out of phase or while another poller owns
the lock are no-ops and may be retried.

Ruby takes the Job row lock even when its locked re-read finds that another
poller already consumed the comment. The model collapses that acquire,
read-owned, release sequence into the acquire action's direct transition to
done: it creates no workflow and changes no shared lock/workflow state, so the
omitted transient lock cannot affect the exactly-once result.

The safety theorem covers every finite schedule. Liveness explicitly assumes
GitHub reports the durable comment id and one poller eventually acquires and
commits. Equal/decreasing timestamps are absent because the mirrored intake
admits every unrecorded id. Permanent omission/conflict, classification,
workflow completion, and a crash after commit are outside that domain.
-/

namespace SyrusModel
namespace PrCommentExactlyOnce

inductive Phase where
  | idle | ready | done
  deriving DecidableEq, Repr

structure State where
  reported : Bool := false
  recorded : Bool := false
  phases : Nat → Phase
  lockOwner : Option Nat := none
  workflows : Nat := 0

inductive Action where
  | report
  | persistenceConflict
  | acquire (poller : Nat)
  | commit (poller : Nat)
  deriving DecidableEq, Repr

def phase (s : State) (poller : Nat) : Phase := s.phases poller

def setPhase (s : State) (poller : Nat) (p : Phase) : State :=
  { s with phases := fun i => if i = poller then p else s.phases i }

/-- A qualifying comment before its first ownership attempt. It may already
be persisted after an earlier ingestion/conflict, but no poller is mid-claim,
the Job lock is free, and no feedback workflow owns it. -/
def initial (recorded : Bool) : State :=
  { reported := true, recorded := recorded, phases := fun _ => .idle }

/-- The locked Ruby protocol. A successful observation retains the Job lock
through workflow creation and handling_workflow_id assignment. -/
def lockedStep (s : State) : Action → State
  | .report => { s with reported := true }
  | .persistenceConflict =>
      if s.reported then { s with recorded := true } else s
  | .acquire i =>
      if s.reported ∧ s.lockOwner = none ∧ phase s i = .idle then
        if s.workflows = 0 then
          { (setPhase s i .ready) with recorded := true, lockOwner := some i }
        else setPhase s i .done
      else s
  | .commit i =>
      if s.lockOwner = some i ∧ phase s i = .ready then
        { (setPhase s i .done) with lockOwner := none, workflows := s.workflows + 1 }
      else s

/-- The pre-lock protocol: two pollers may both observe zero before either
creates, and each commit increments the workflow count. -/
def unlockedStep (s : State) : Action → State
  | .report => { s with reported := true }
  | .persistenceConflict =>
      if s.reported then { s with recorded := true } else s
  | .acquire i =>
      if s.reported ∧ phase s i = .idle then
        if s.workflows = 0 then { (setPhase s i .ready) with recorded := true }
        else setPhase s i .done
      else s
  | .commit i =>
      if phase s i = .ready then
        { (setPhase s i .done) with workflows := s.workflows + 1 }
      else s

def run (step : State → Action → State) : State → List Action → State
  | state, [] => state
  | state, action :: rest => run step (step state action) rest

/-- Every poller poised to create owns the lock and observed zero workflows. -/
def Safe (s : State) : Prop :=
  s.workflows ≤ 1 ∧
    ∀ i, phase s i = .ready → s.lockOwner = some i ∧ s.workflows = 0

theorem initial_safe (recorded : Bool) : Safe (initial recorded) := by
  constructor
  · simp [initial]
  · intro i hi
    simp [initial, phase] at hi

theorem locked_step_safe (s : State) (a : Action) (h : Safe s) :
    Safe (lockedStep s a) := by
  rcases h with ⟨hcount, hready⟩
  cases a with
  | report =>
      constructor
      · simpa [lockedStep] using hcount
      · intro i hi
        apply hready i
        exact hi
  | persistenceConflict =>
      cases hr : s.reported
      · exact ⟨by simpa [lockedStep, hr] using hcount, by
          intro i hi
          simpa [lockedStep, hr, phase] using
            hready i (by simpa [lockedStep, hr, phase] using hi)⟩
      · exact ⟨by simpa [lockedStep, hr] using hcount, by
          intro i hi
          simpa [lockedStep, hr, phase] using
            hready i (by simpa [lockedStep, hr, phase] using hi)⟩
  | acquire i =>
      by_cases hg : s.reported ∧ s.lockOwner = none ∧ phase s i = .idle
      · by_cases hw : s.workflows = 0
        · simp only [lockedStep, hg, ↓reduceIte, hw]
          constructor
          · simpa [setPhase] using hcount
          · intro j hj
            by_cases hji : j = i
            · subst j
              exact ⟨rfl, hw⟩
            · have old_ready : phase s j = .ready := by
                simpa [setPhase, phase, hji] using hj
              have owner := (hready j old_ready).1
              simp [hg.2.1] at owner
        · simp only [lockedStep, hg, ↓reduceIte, hw]
          constructor
          · exact hcount
          · intro j hj
            by_cases hji : j = i
            · subst j
              simp [setPhase, phase] at hj
            · exact hready j (by simpa [setPhase, phase, hji] using hj)
      · simpa [Safe, lockedStep, hg] using And.intro hcount hready
  | commit i =>
      by_cases hg : s.lockOwner = some i ∧ phase s i = .ready
      · obtain ⟨_, hempty⟩ := hready i hg.2
        simp only [lockedStep, hg]
        constructor
        · simp [hempty]
        · intro j hj
          by_cases hji : j = i
          · subst j
            simp [setPhase, phase] at hj
          · have old_ready : phase s j = .ready := by
              simpa [setPhase, phase, hji] using hj
            have owner := (hready j old_ready).1
            have same : i = j := Option.some.inj (hg.1.symm.trans owner)
            exact False.elim (hji same.symm)
      · simpa [Safe, lockedStep, hg] using And.intro hcount hready

/-- Every finite interleaving creates at most one feedback workflow. -/
theorem at_most_one_for_every_schedule (s : State) (schedule : List Action)
    (h : Safe s) : (run lockedStep s schedule).workflows ≤ 1 := by
  induction schedule generalizing s with
  | nil => exact h.1
  | cons action rest ih => exact ih _ (locked_step_safe s action h)

/-- The fairness boundary: one conflict-free poll assigns one workflow. -/
theorem successful_poll_claims (s : State) (i : Nat)
    (hr : s.reported = true) (hw : s.workflows = 0)
    (hl : s.lockOwner = none) (hp : phase s i = .idle) :
    (run lockedStep s [.acquire i, .commit i]).workflows = 1 := by
  change s.phases i = .idle at hp
  simp [run, lockedStep, hr, hw, hl, hp, setPhase, phase]

theorem locked_step_preserves_one (s : State) (a : Action)
    (safe : Safe s) (one : s.workflows = 1) :
    (lockedStep s a).workflows = 1 := by
  cases a with
  | report => simpa [lockedStep] using one
  | persistenceConflict =>
      cases hr : s.reported <;> simp [lockedStep, hr, one]
  | acquire i =>
      by_cases hg : s.reported ∧ s.lockOwner = none ∧ phase s i = .idle
      · simp [lockedStep, hg, one, setPhase]
      · simp [lockedStep, hg, one]
  | commit i =>
      by_cases hg : s.lockOwner = some i ∧ phase s i = .ready
      · have zero := (safe.2 i hg.2).2
        omega
      · simp [lockedStep, hg, one]

/-- Once claimed, every suffix schedule still has exactly one workflow. -/
theorem one_stays_one_for_every_schedule (s : State) (schedule : List Action)
    (safe : Safe s) (one : s.workflows = 1) :
    (run lockedStep s schedule).workflows = 1 := by
  induction schedule generalizing s with
  | nil => exact one
  | cons action rest ih =>
      exact ih _ (locked_step_safe s action safe)
        (locked_step_preserves_one s action safe one)

/-- From any safe pre-claim state, once a reported comment gets its fair
conflict-free poll, every suffix interleaving has exactly one workflow. -/
theorem exactly_once_after_fair_claim (s : State) (i : Nat)
    (schedule : List Action) (safe : Safe s)
    (hr : s.reported = true) (hw : s.workflows = 0)
    (hl : s.lockOwner = none) (hp : phase s i = .idle) :
    (run lockedStep (run lockedStep s [.acquire i, .commit i]) schedule).workflows = 1 := by
  apply one_stays_one_for_every_schedule
  · simpa [run] using
      locked_step_safe (lockedStep s (.acquire i)) (.commit i)
        (locked_step_safe s (.acquire i) safe)
  · exact successful_poll_claims s i hr hw hl hp

/-- A qualifying comment starts with zero workflows, a free lock and idle
pollers by construction. After the fair conflict-free poll required for
liveness, every possible suffix schedule has exactly one workflow. -/
theorem exactly_once_for_every_schedule (recorded : Bool) (i : Nat)
    (schedule : List Action) :
    (run lockedStep
      (run lockedStep (initial recorded) [.acquire i, .commit i])
      schedule).workflows = 1 := by
  apply exactly_once_after_fair_claim
  · exact initial_safe recorded
  · rfl
  · rfl
  · rfl
  · simp [initial, phase]

/-- A persistence conflict records without consuming; a later poll owns it. -/
theorem conflict_catches_up (s : State) (i : Nat)
    (hr : s.reported = true) (hw : s.workflows = 0)
    (hl : s.lockOwner = none) (hp : phase s i = .idle) :
    (run lockedStep s [.persistenceConflict, .acquire i, .commit i]).workflows = 1 := by
  change s.phases i = .idle at hp
  simp [run, lockedStep, hr, hw, hl, hp, setPhase, phase]

/-! ## Counterexamples for the unfixed designs -/

def twoPollers : State :=
  { reported := true, recorded := true, phases := fun _ => .idle }

/-- Without locking, two pollers observe unowned and both create. -/
theorem before_two_concurrent_pollers_create :
    (run unlockedStep twoPollers
      [.acquire 0, .acquire 1, .commit 0, .commit 1]).workflows = 2 := by decide

def strictWatermarkAdmits (watermark commentTimestamp : Nat) : Bool :=
  watermark < commentTimestamp

/-- A strict timestamp watermark loses a same-second comment. -/
theorem before_strict_timestamp_watermark_loses_comment :
    strictWatermarkAdmits 10 10 = false := by decide

def beforeReoffer (recorded owned : Bool) : Bool := !recorded && !owned

/-- Returning a row only when inserted loses catch-up after a conflict. -/
theorem before_lock_conflict_loses_catch_up :
    beforeReoffer true false = false := by decide

/-! ## External pull-request feedback arriving during active feedback

The external-PR poller has one additional gate: a feedback workflow already
active for the Job. Intake still persists the newly reported comment, but the
poller must neither assign it to that workflow nor advance the timestamp
watermark. Once the active workflow finishes, a later poll assigns exactly one
new workflow and may advance the watermark.

`duringActiveStep` deliberately has no finish action: it represents every
possible sequence of reports and polls while the earlier workflow remains
active. `externalStep` represents the later schedule after that workflow may
finish. The numeric ownership count makes "exactly once" explicit rather than
reducing it to a Boolean.
-/

structure ExternalState where
  reported : Bool := false
  recorded : Bool := false
  activeWorkflow : Bool := true
  watermarkAdvanced : Bool := false
  ownerWorkflows : Nat := 0
  deriving DecidableEq, Repr

inductive DuringActiveAction where
  | report | poll
  deriving DecidableEq, Repr

inductive ExternalAction where
  | report | poll | finishActive
  deriving DecidableEq, Repr

def externalInitial : ExternalState := {}

/-- Intake while the old workflow is active records a comment but leaves its
consumption and watermark pending. -/
def duringActiveStep (s : ExternalState) : DuringActiveAction → ExternalState
  | .report => { s with reported := true }
  | .poll => if s.reported then { s with recorded := true } else s

/-- A poll consumes a recorded comment only after the previous feedback
workflow is inactive. Repeated polls cannot create a second owner. -/
def externalStep (s : ExternalState) : ExternalAction → ExternalState
  | .report => { s with reported := true }
  | .finishActive => { s with activeWorkflow := false }
  | .poll =>
      if s.reported ∧ !s.activeWorkflow ∧ s.ownerWorkflows = 0 then
        { s with recorded := true, watermarkAdvanced := true, ownerWorkflows := 1 }
      else if s.reported then { s with recorded := true } else s

def runDuringActive : ExternalState → List DuringActiveAction → ExternalState
  | state, [] => state
  | state, action :: rest => runDuringActive (duringActiveStep state action) rest

def runExternal : ExternalState → List ExternalAction → ExternalState
  | state, [] => state
  | state, action :: rest => runExternal (externalStep state action) rest

theorem run_during_active_retains (s : ExternalState)
    (schedule : List DuringActiveAction)
    (pending : s.reported = true ∧ s.activeWorkflow = true ∧
      s.ownerWorkflows = 0 ∧ s.watermarkAdvanced = false) :
    let result := runDuringActive s schedule
    result.reported = true ∧ result.activeWorkflow = true ∧
      result.ownerWorkflows = 0 ∧ result.watermarkAdvanced = false := by
  induction schedule generalizing s with
  | nil => exact pending
  | cons action rest ih =>
      apply ih
      cases action <;> simp [duringActiveStep, pending]

theorem during_active_retains (schedule : List DuringActiveAction) :
    let result := runDuringActive
      (duringActiveStep externalInitial .report) schedule
    result.reported = true ∧ result.activeWorkflow = true ∧
      result.ownerWorkflows = 0 ∧ result.watermarkAdvanced = false := by
  apply run_during_active_retains
  simp [duringActiveStep, externalInitial]

theorem external_step_preserves_one (s : ExternalState) (action : ExternalAction)
    (one : s.ownerWorkflows = 1) :
    (externalStep s action).ownerWorkflows = 1 := by
  cases action with
  | report => simpa [externalStep] using one
  | finishActive => simpa [externalStep] using one
  | poll =>
      by_cases ready : s.reported ∧ !s.activeWorkflow ∧ s.ownerWorkflows = 0
      · omega
      · by_cases reported : s.reported <;> simp [externalStep, reported, one]

theorem external_one_stays_one (s : ExternalState) (schedule : List ExternalAction)
    (one : s.ownerWorkflows = 1) :
    (runExternal s schedule).ownerWorkflows = 1 := by
  induction schedule generalizing s with
  | nil => exact one
  | cons action rest ih =>
      exact ih _ (external_step_preserves_one s action one)

/-- A comment reported at any point while feedback is active survives every
such poll schedule. After the old workflow finishes, the next poll consumes it
once, and every possible later schedule preserves that single owner. -/
theorem external_comment_arriving_while_active_consumed_exactly_once
    (duringSchedule : List DuringActiveAction)
    (laterSchedule : List ExternalAction) :
    let pending := runDuringActive
      (duringActiveStep externalInitial .report) duringSchedule
    (runExternal
      (runExternal pending [.finishActive, .poll])
      laterSchedule).ownerWorkflows = 1 := by
  dsimp only
  have retained := during_active_retains duringSchedule
  apply external_one_stays_one
  simp [runExternal, externalStep, retained.1,
    retained.2.2.1, retained.2.2.2]

/-- The fixed protocol does not advance the watermark while the preceding
feedback workflow still blocks ownership. -/
theorem external_active_poll_keeps_watermark (schedule : List DuringActiveAction) :
    let pending := runDuringActive
      (duringActiveStep externalInitial .report) schedule
    pending.watermarkAdvanced = false := by
  exact (during_active_retains schedule).2.2.2

def beforeExternalPoll (s : ExternalState) : ExternalState :=
  if s.reported then { s with recorded := true, watermarkAdvanced := true } else s

/-- Before retention was fixed, intake advanced the watermark even though the
active workflow prevented ownership; the later poll then had nothing to see. -/
theorem before_external_active_workflow_loses_comment :
    let arrived := duringActiveStep externalInitial .report
    let prematurelyWatermarked := beforeExternalPoll arrived
    let finished := externalStep prematurelyWatermarked .finishActive
    prematurelyWatermarked.watermarkAdvanced = true ∧
      prematurelyWatermarked.ownerWorkflows = 0 ∧
      finished.ownerWorkflows = 0 := by decide

end PrCommentExactlyOnce
end SyrusModel
