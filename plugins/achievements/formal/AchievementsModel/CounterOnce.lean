/-!
# A counter counts each logical event once across live and historical paths

`Progress.observe!` and `Progress.seed!` both store canonical event identities.
The counter is therefore the distinct observation count capped at its threshold,
regardless of call order (`counter_value`). `seed!` may contain duplicates and
live delivery may replay an event; neither changes the result.

`before_mixed_keys_double_count` preserves the pre-fix Res Magnae behavior as a
named counterexample: live delivery stored `(live, 7)` while reconstruction
stored `(historical, 7)`, so one logical Epic produced two database identities.
-/

namespace AchievementsModel
namespace CounterOnce

inductive Action where
  | observe (event : Nat)
  | seed (events : List Nat)
  deriving DecidableEq, Repr

structure State where
  /-- Ghost state: every logical event delivered by either path. -/
  seen : List Nat
  /-- Canonical identities persisted while the counter is below threshold. -/
  observations : List Nat
  value : Nat
  deriving DecidableEq, Repr

def distinct (events : List Nat) : List Nat := events.eraseDups
def count (threshold : Nat) (events : List Nat) : Nat := min (distinct events).length threshold

def add (observations : List Nat) (event : Nat) : List Nat :=
  if observations.contains event then observations else event :: observations

def addAll (observations : List Nat) (events : List Nat) : List Nat := events.foldl add observations

def step (threshold : Nat) (state : State) : Action → State
  | .observe event =>
      let seen := add state.seen event
      let observations := if state.value ≥ threshold then state.observations else add state.observations event
      ⟨seen, observations, count threshold seen⟩
  | .seed events =>
      let seen := addAll state.seen events
      ⟨seen, addAll state.observations ((distinct events).take threshold), count threshold seen⟩

def run (threshold : Nat) : State → List Action → State
  | state, [] => state
  | state, action :: actions => run threshold (step threshold state action) actions

def init : State := ⟨[], [], 0⟩

theorem step_value (threshold : Nat) (state : State) (action : Action) :
    (step threshold state action).value = count threshold (step threshold state action).seen := by
  cases action <;> rfl

theorem run_value (threshold : Nat) (state : State) (actions : List Action)
    (h : state.value = count threshold state.seen) :
    let result := run threshold state actions
    result.value = count threshold result.seen := by
  induction actions generalizing state with
  | nil => simpa [run] using h
  | cons action actions ih =>
      exact ih (step threshold state action) (step_value threshold state action)

/-- The executable property over arbitrary live/historical action lists. -/
theorem counter_value (threshold : Nat) (actions : List Action) :
    let result := run threshold init actions
    result.value = min (distinct result.seen).length threshold := by
  exact run_value threshold init actions (by simp [init, count, distinct])

inductive Source where | live | historical deriving DecidableEq, Repr

/-- The old mixed key forms count one logical Epic twice. -/
theorem before_mixed_keys_double_count :
    ([ (Source.live, 7), (Source.historical, 7) ].eraseDups.length = 2) ∧
    ([ 7, 7 ].eraseDups.length = 1) := by native_decide

end CounterOnce
end AchievementsModel
