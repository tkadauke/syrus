/-!
# Autonomous approvals stay within budget and bind to the reviewed HEAD

This models the approval-only path through `JobAutonomy#authorize`, its
locked budget reservation, `ApproveJobTool.call`, and
`Jobs::ApprovalCommand#persist`. Two actors may authorize and execute in any
order while the implementation HEAD and Job revision advance arbitrarily.

`all_schedules_safe` proves for every finite schedule that approvals never
outnumber the configured budget and each approval records the same HEAD and
revision captured when its verdict passed review. The domain has two callers,
one repository, one coworker, a fixed budget, monotonically advancing
HEAD/revision identifiers, and atomic database row-lock sections. Releases
after refused commands can only reduce usage, so they are conservatively
omitted.

The two `before_...` theorems retain the reachable failures of the unfixed
shapes: two callers can both pass an unlocked budget check, and a command that
does not recheck the verdict snapshot can approve a newer implementation.
-/

namespace CoworkersModel
namespace AutonomousApproval

inductive Actor where | first | second
  deriving DecidableEq, Repr

inductive Phase where | idle | reserved | finished
  deriving DecidableEq, Repr

structure Snapshot where
  head : Nat
  revision : Nat
  deriving DecidableEq, Repr

structure Approval where
  verdict : Snapshot
  applied : Snapshot
  deriving DecidableEq, Repr

structure State where
  limit : Nat
  used : Nat := 0
  current : Snapshot := ⟨0, 0⟩
  firstPhase : Phase := .idle
  secondPhase : Phase := .idle
  firstSnapshot : Snapshot := ⟨0, 0⟩
  secondSnapshot : Snapshot := ⟨0, 0⟩
  approvals : List Approval := []
  deriving DecidableEq, Repr

def phase (actor : Actor) (s : State) : Phase :=
  match actor with | .first => s.firstPhase | .second => s.secondPhase

def snapshot (actor : Actor) (s : State) : Snapshot :=
  match actor with | .first => s.firstSnapshot | .second => s.secondSnapshot

def setReservation (actor : Actor) (s : State) : State :=
  match actor with
  | .first => { s with firstPhase := .reserved, firstSnapshot := s.current }
  | .second => { s with secondPhase := .reserved, secondSnapshot := s.current }

def setFinished (actor : Actor) (s : State) : State :=
  match actor with
  | .first => { s with firstPhase := .finished }
  | .second => { s with secondPhase := .finished }

/-- The coworker row lock makes the usage check and reservation one step. -/
def authorize (actor : Actor) (s : State) : State :=
  if phase actor s = .idle ∧ s.used < s.limit then
    { setReservation actor s with used := s.used + 1 }
  else s

/-- The tool checks the reviewed HEAD and ApprovalCommand checks the revision
under the Job row lock before producing the approval. -/
def execute (actor : Actor) (s : State) : State :=
  if phase actor s = .reserved then
    let judged := snapshot actor s
    if judged = s.current then
      { setFinished actor s with approvals := ⟨judged, s.current⟩ :: s.approvals }
    else setFinished actor s
  else s

def advance (s : State) : State :=
  { s with current := ⟨s.current.head + 1, s.current.revision + 1⟩ }

inductive Op where
  | authorize (actor : Actor)
  | execute (actor : Actor)
  | advance
  deriving DecidableEq, Repr

def step (s : State) : Op → State
  | .authorize actor => authorize actor s
  | .execute actor => execute actor s
  | .advance => advance s

def run (s : State) (schedule : List Op) : State := schedule.foldl step s

def liability (s : State) : Nat :=
  s.approvals.length + (if s.firstPhase = .reserved then 1 else 0) +
    (if s.secondPhase = .reserved then 1 else 0)

def Bound (s : State) : Prop :=
  s.used ≤ s.limit ∧ liability s ≤ s.used

def HeadBound (s : State) : Prop :=
  ∀ approval ∈ s.approvals, approval.verdict = approval.applied

def Safe (s : State) : Prop := Bound s ∧ HeadBound s

theorem step_safe (s : State) (op : Op) (h : Safe s) : Safe (step s op) := by
  rcases h with ⟨⟨hlimit, hcount⟩, hhead⟩
  cases op with
  | advance => exact ⟨⟨hlimit, hcount⟩, hhead⟩
  | authorize actor =>
      cases actor with
      | first =>
          simp only [step, authorize]
          by_cases hc : phase .first s = .idle ∧ s.used < s.limit
          · simp only [hc]
            rcases hc with ⟨hphase, hbudget⟩
            cases hs : s.secondPhase <;>
              simp_all [phase, setReservation, Safe, Bound, liability, HeadBound] <;> omega
          · simp only [hc, ite_false]
            exact ⟨⟨hlimit, hcount⟩, hhead⟩
      | second =>
          simp only [step, authorize]
          by_cases hc : phase .second s = .idle ∧ s.used < s.limit
          · simp only [hc]
            rcases hc with ⟨hphase, hbudget⟩
            cases hf : s.firstPhase <;>
              simp_all [phase, setReservation, Safe, Bound, liability, HeadBound] <;> omega
          · simp only [hc, ite_false]
            exact ⟨⟨hlimit, hcount⟩, hhead⟩
  | execute actor =>
      cases hf : s.firstPhase <;> cases hs : s.secondPhase <;> cases actor <;>
        simp_all [step, execute, phase, snapshot, setFinished, Safe, Bound, liability, HeadBound] <;>
        split <;> simp_all <;> omega

theorem run_safe (s : State) (schedule : List Op) (h : Safe s) : Safe (run s schedule) := by
  induction schedule generalizing s with
  | nil => simpa [run] using h
  | cons op rest ih =>
      simp only [run, List.foldl_cons]
      exact ih (step s op) (step_safe s op h)

def initial (limit : Nat) : State := { limit := limit }

theorem all_schedules_safe (limit : Nat) (schedule : List Op) :
    Safe (run (initial limit) schedule) := by
  apply run_safe
  simp [Safe, Bound, liability, HeadBound, initial]

theorem step_preserves_limit (s : State) (op : Op) : (step s op).limit = s.limit := by
  cases op with
  | advance => rfl
  | authorize actor =>
      cases actor with
      | first =>
          by_cases hc : s.firstPhase = .idle ∧ s.used < s.limit <;>
            simp [step, authorize, phase, setReservation, hc]
      | second =>
          by_cases hc : s.secondPhase = .idle ∧ s.used < s.limit <;>
            simp [step, authorize, phase, setReservation, hc]
  | execute actor =>
      cases actor with
      | first =>
          by_cases hp : s.firstPhase = .reserved
          · by_cases hs : s.firstSnapshot = s.current <;>
              simp [step, execute, phase, snapshot, setFinished, hp, hs]
          · simp [step, execute, phase, hp]
      | second =>
          by_cases hp : s.secondPhase = .reserved
          · by_cases hs : s.secondSnapshot = s.current <;>
              simp [step, execute, phase, snapshot, setFinished, hp, hs]
          · simp [step, execute, phase, hp]

theorem run_preserves_limit (s : State) (schedule : List Op) :
    (run s schedule).limit = s.limit := by
  induction schedule generalizing s with
  | nil => rfl
  | cons op rest ih =>
      simp only [run, List.foldl_cons]
      change (run (step s op) rest).limit = s.limit
      rw [ih, step_preserves_limit]

theorem approvals_never_exceed_budget (limit : Nat) (schedule : List Op) :
    (run (initial limit) schedule).approvals.length ≤ limit := by
  have h := (all_schedules_safe limit schedule).1
  have happrovals : (run (initial limit) schedule).approvals.length ≤
      liability (run (initial limit) schedule) := by
    simp only [liability]
    omega
  have hp := Nat.le_trans (Nat.le_trans happrovals h.2) h.1
  simpa [run_preserves_limit, initial] using hp

theorem every_approval_is_of_its_verdict_head (limit : Nat) (schedule : List Op) :
    HeadBound (run (initial limit) schedule) :=
  (all_schedules_safe limit schedule).2

structure BeforeBudget where
  limit : Nat := 1
  observedFirst : Bool := false
  observedSecond : Bool := false
  approvals : Nat := 0

def beforeCheck (actor : Actor) (s : BeforeBudget) : BeforeBudget :=
  match actor with
  | .first => { s with observedFirst := s.approvals < s.limit }
  | .second => { s with observedSecond := s.approvals < s.limit }

def beforeAct (actor : Actor) (s : BeforeBudget) : BeforeBudget :=
  let allowed := match actor with | .first => s.observedFirst | .second => s.observedSecond
  if allowed then { s with approvals := s.approvals + 1 } else s

theorem before_unlocked_budget_oversubscribes :
    let checked := beforeCheck .second (beforeCheck .first {})
    let acted := beforeAct .second (beforeAct .first checked)
    acted.approvals > acted.limit := by decide

def executeBefore (actor : Actor) (s : State) : State :=
  if phase actor s = .reserved then
    let judged := snapshot actor s
    { setFinished actor s with approvals := ⟨judged, s.current⟩ :: s.approvals }
  else s

theorem before_unfenced_command_approves_new_head :
    let reserved := authorize .first (initial 1)
    let changed := advance reserved
    let approved := executeBefore .first changed
    ¬ HeadBound approved := by
  simp [HeadBound, executeBefore, authorize, phase, setReservation, initial,
    advance, snapshot, setFinished]

end AutonomousApproval
end CoworkersModel
