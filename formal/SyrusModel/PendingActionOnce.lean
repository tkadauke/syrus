/-!
# A pending action effect runs at most once and records a truthful outcome

This is the confirmation protocol after the row-lock and execution-claim fix.
`start` mirrors the locked pending-to-confirming transition; `claim` mirrors
the conditional `execution_started_at IS NULL` update; `effectReturn` is the
return from `command.execute`; and `persistOutcome` mirrors the later
`complete_confirmation!` call. `cancel` and `reap` mirror their locked,
state-checked transitions.

The proof is over traces of any length and every ordering of those individual
events, including a reaper between effect return and outcome persistence. It
abstracts authorization, validation, progress and audit writes, deferred
confirmations, and process death. `execution = returned` represents the
worker-local fact that a completed effect still needs its durable outcome;
therefore a trace is settled only after `persistOutcome` records it.
-/

namespace SyrusModel
namespace PendingActionOnce

inductive Phase where
  | pending | confirming | confirmed | failed | cancelled
  deriving DecidableEq, Repr

inductive Execution where
  | unclaimed | running | returned | recorded
  deriving DecidableEq, Repr

structure State where
  phase : Phase
  execution : Execution
  effects : Nat
  lateRecorded : Bool
  deriving DecidableEq, Repr

inductive Event where
  | start | claim | effectReturn | persistOutcome | cancel | reap
  deriving DecidableEq, Repr

def initial : State := ⟨.pending, .unclaimed, 0, false⟩

def step (s : State) : Event → State
  | .start =>
    if s.phase = .pending then { s with phase := .confirming, execution := .unclaimed }
    else s
  | .claim =>
    if s.phase = .confirming && s.execution = .unclaimed then { s with execution := .running }
    else s
  | .effectReturn =>
    if s.execution = .running then { s with execution := .returned, effects := s.effects + 1 }
    else s
  | .persistOutcome =>
    if s.execution != .returned then s
    else if s.phase = .confirming then
      { s with phase := .confirmed, execution := .recorded }
    else if s.phase = .failed then
      { s with execution := .recorded, lateRecorded := true }
    else s
  | .cancel =>
    if s.phase = .pending then { s with phase := .cancelled }
    else s
  | .reap =>
    if s.phase = .confirming then { s with phase := .failed }
    else s

def run : State → List Event → State
  | s, [] => s
  | s, e :: es => run (step s e) es

/-- No schedule runs the effect twice. Once an effect returns, its durable
state is either truthful already or the one claimed worker still owes the
outcome write. A timeout may happen on either side of the effect return. -/
def Safe (s : State) : Prop :=
  s.effects ≤ 1 ∧
    match s.execution with
    | .unclaimed => s.effects = 0
    | .running => s.effects = 0 ∧ (s.phase = .confirming ∨ s.phase = .failed)
    | .returned => s.effects = 1 ∧ (s.phase = .confirming ∨ s.phase = .failed)
    | .recorded => s.effects = 1 ∧
      (s.phase = .confirmed ∨ (s.phase = .failed ∧ s.lateRecorded = true))

/-- A settled completed effect is never shown failed without the explicit
late-completion record. -/
def TruthfulWhenSettled (s : State) : Prop :=
  s.effects = 1 → ¬s.execution = .returned →
    s.phase = .confirmed ∨ (s.phase = .failed ∧ s.lateRecorded = true)

theorem initial_safe : Safe initial := by simp [Safe, initial]

theorem step_safe (s : State) (e : Event) (h : Safe s) : Safe (step s e) := by
  cases execution : s.execution <;> cases e <;> simp only [step]
  all_goals split <;> simp_all
  all_goals split <;> simp_all [Safe]
  all_goals split <;> simp_all [Safe]

theorem safe_implies_truthful_when_settled (s : State) (h : Safe s) : TruthfulWhenSettled s := by
  cases execution : s.execution <;> simp_all [Safe, TruthfulWhenSettled]

/-- For every finite schedule, including arbitrary retries, cancellations,
reaper passes, and reaping between effect return and persistence, the effect
runs at most once and any settled completed effect has a truthful outcome. -/
theorem run_safe (s : State) (events : List Event) (h : Safe s) : Safe (run s events) := by
  induction events generalizing s with
  | nil => exact h
  | cons e es ih => exact ih (step s e) (step_safe s e h)

theorem every_schedule_safe (events : List Event) : Safe (run initial events) :=
  run_safe initial events initial_safe

theorem every_settled_schedule_truthful (events : List Event) :
    TruthfulWhenSettled (run initial events) :=
  safe_implies_truthful_when_settled _ (every_schedule_safe events)

/- Before the locked state checks, a stale cancellation could overwrite
`confirming`; the already-claimed effect then completed while the card remained
cancelled with no late-completion record. This `decide` evaluates exactly the
four-event concrete trace below, not a bounded search. -/
def beforeCancel (s : State) : State :=
  if s.phase = .pending || s.phase = .confirming then { s with phase := .cancelled } else s

def beforePersistOutcome (s : State) : State :=
  if s.execution = .returned then { s with execution := .recorded } else s

theorem before_stale_cancel_hides_completed_effect :
    let claimed := step (step initial .start) .claim
    let returned := step claimed .effectReturn
    let broken := beforePersistOutcome (beforeCancel returned)
    broken.effects = 1 ∧ broken.phase = .cancelled ∧ broken.lateRecorded = false := by
  decide

end PendingActionOnce
end SyrusModel
