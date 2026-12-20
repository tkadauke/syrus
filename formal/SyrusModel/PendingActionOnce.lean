/-!
# A pending action effect runs at most once and records a truthful outcome

This is the confirmation protocol after the row-lock and execution-claim fix.
`start` mirrors the locked pending-to-confirming transition; `claim` mirrors
the conditional `execution_started_at IS NULL` update; `finish` is the logical
completion of the command effect followed by `complete_confirmation!`;
`cancel` and `reap` mirror their locked, state-checked transitions.

The proof is over traces of any length and every ordering of those events.
It abstracts authorization, validation, progress and audit writes that happen
before or after the effect, and deferred confirmations. A `finish` event means
the effect returned and its outcome-recording call ran; process death between
those two Ruby statements is outside the domain (the reaper records that as an
unknown timeout, and a later return records `completed_after_timeout`).
-/

namespace SyrusModel
namespace PendingActionOnce

inductive Phase where
  | pending | confirming | confirmed | failed | cancelled
  deriving DecidableEq, Repr

structure State where
  phase : Phase
  claimed : Bool
  effects : Nat
  lateRecorded : Bool
  deriving DecidableEq, Repr

inductive Event where
  | start | claim | finish | cancel | reap
  deriving DecidableEq, Repr

def initial : State := ⟨.pending, false, 0, false⟩

def step (s : State) : Event → State
  | .start =>
    if s.phase = .pending then { s with phase := .confirming, claimed := false }
    else s
  | .claim =>
    if s.phase = .confirming && !s.claimed then { s with claimed := true }
    else s
  | .finish =>
    if !s.claimed || s.effects != 0 then s
    else if s.phase = .confirming then
      { s with phase := .confirmed, effects := 1 }
    else if s.phase = .failed then
      { s with effects := 1, lateRecorded := true }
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

/-- The safety invariant: no trace can run the effect twice, and a terminal
state after an effect has finished either says confirmed or retains the timeout
verdict with an explicit late-completion record. -/
def Safe (s : State) : Prop :=
  s.effects ≤ 1 ∧
    (s.effects = 1 → s.phase = .confirmed ∨ (s.phase = .failed ∧ s.lateRecorded = true))

theorem initial_safe : Safe initial := by simp [Safe, initial]

theorem step_safe (s : State) (e : Event) (h : Safe s) : Safe (step s e) := by
  rcases h with ⟨once, truthful⟩
  cases e <;> simp only [step]
  · split <;> simp_all [Safe]
  · split <;> simp_all [Safe]
  · split
    · simp_all [Safe]
    · split
      · simp_all [Safe]
      · split <;> simp_all [Safe]
  · split <;> simp_all [Safe]
  · split <;> simp_all [Safe]

/-- For every finite schedule, including arbitrary retries, cancellations and
reaper passes, the effect runs at most once and every finished effect has a
truthful terminal outcome. -/
theorem run_safe (s : State) (events : List Event) (h : Safe s) : Safe (run s events) := by
  induction events generalizing s with
  | nil => exact h
  | cons e es ih => exact ih (step s e) (step_safe s e h)

theorem every_schedule_safe (events : List Event) : Safe (run initial events) :=
  run_safe initial events initial_safe

/-- Before the locked state checks, a stale cancellation could overwrite
`confirming`; the already-claimed effect then completed while the card remained
cancelled with no late-completion record. -/
def beforeCancel (s : State) : State :=
  if s.phase = .pending || s.phase = .confirming then { s with phase := .cancelled } else s

def beforeFinish (s : State) : State :=
  if s.claimed then
    if s.phase = .confirming then { s with phase := .confirmed, effects := 1 }
    else { s with effects := 1 }
  else s

theorem before_stale_cancel_hides_completed_effect :
    let claimed := step (step initial .start) .claim
    let broken := beforeFinish (beforeCancel claimed)
    broken.effects = 1 ∧ broken.phase = .cancelled ∧ broken.lateRecorded = false := by
  decide

end PendingActionOnce
end SyrusModel
