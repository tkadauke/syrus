/-!
# Runtime session find-or-create admits at most one live session per key

`Mcp::Tools::RuntimeStartTool.find_or_create_runtime_session` performs its
lookup and create under the ownership row lock.  This model splits a starter
into the same interleavable lookup and create steps; `stop` represents the
selected session becoming non-live between any two steps.  A schedule is an
arbitrary list of actions over any number of starters.  Actions attempted out
of order, or while another starter owns the lock, are no-ops.

Proved here:
- from at most one live session, every finite interleaving with the row lock
  leaves at most one live session (`after_one_live`);
- without the lock, two starters can both look up an empty live set and then
  create (`before_two_starters_create`).

The model treats the repository/provider/workspace/ownership tuple as one
fixed key.  Applying the theorem independently to every key gives the Ruby
invariant.  The database's row-lock exclusion is assumed, as represented by
the single `lockOwner` field.
-/

namespace SyrusModel
namespace RuntimeSessionUniqueness

inductive Phase where
  | idle | ready | done
  deriving DecidableEq, Repr

structure State where
  phases : Nat → Phase
  lockOwner : Option Nat
  live : Nat

inductive Action where
  | lookup (starter : Nat)
  | create (starter : Nat)
  | stop
  deriving DecidableEq, Repr

def phase (s : State) (starter : Nat) : Phase := s.phases starter

def setPhase (s : State) (starter : Nat) (p : Phase) : State :=
  { s with phases := fun i => if i = starter then p else s.phases i }

/-- The locked Ruby protocol.  Lookup retains the lock only when creation is
needed; returning an existing live session releases it. -/
def lockedStep (s : State) : Action → State
  | .stop => { s with live := 0 }
  | .lookup i =>
      if s.lockOwner = none ∧ phase s i = .idle then
        if s.live = 0 then { (setPhase s i .ready) with lockOwner := some i }
        else setPhase s i .done
      else s
  | .create i =>
      if s.lockOwner = some i ∧ phase s i = .ready then
        { (setPhase s i .done) with lockOwner := none, live := s.live + 1 }
      else s

/-- The pre-lock protocol: lookup and create can be separated by another
starter, and create adds another live row. -/
def unlockedStep (s : State) : Action → State
  | .stop => { s with live := 0 }
  | .lookup i =>
      if phase s i = .idle then
        if s.live = 0 then setPhase s i .ready else setPhase s i .done
      else s
  | .create i =>
      if phase s i = .ready then
        { (setPhase s i .done) with live := s.live + 1 }
      else s

def run (step : State → Action → State) : State → List Action → State
  | s, [] => s
  | s, a :: rest => run step (step s a) rest

/-- In addition to at most one live row, every starter poised to create owns
the lock and observed the live set empty.  The latter is what makes creation's
ordinary `+ 1` safe; it is not built into `create`. -/
def Safe (s : State) : Prop :=
  s.live ≤ 1 ∧ ∀ i, phase s i = .ready → s.lockOwner = some i ∧ s.live = 0

theorem locked_step_safe (s : State) (a : Action) (h : Safe s) :
    Safe (lockedStep s a) := by
  rcases h with ⟨hlive, hready⟩
  cases a with
  | stop =>
      constructor
      · simp [lockedStep]
      · intro i hi
        exact ⟨(hready i hi).1, rfl⟩
  | lookup i =>
      by_cases hg : s.lockOwner = none ∧ phase s i = .idle
      · by_cases hl : s.live = 0
        · simp only [lockedStep, hg, ↓reduceIte, hl]
          constructor
          · simpa [setPhase] using hlive
          · intro j hj
            by_cases hji : j = i
            · subst j
              exact ⟨rfl, hl⟩
            · have hold_ready := hready j
              have old_ready : phase s j = .ready := by simpa [setPhase, phase, hji] using hj
              have := hold_ready old_ready
              exact False.elim (by simpa [hg.1] using this.1)
        · simp only [lockedStep, hg, ↓reduceIte, hl]
          constructor
          · exact hlive
          · intro j hj
            by_cases hji : j = i
            · subst j
              simp [setPhase, phase] at hj
            · have old_ready : phase s j = .ready := by simpa [setPhase, phase, hji] using hj
              have := hready j old_ready
              exact False.elim (hl this.2)
      · simpa [Safe, lockedStep, hg] using And.intro hlive hready
  | create i =>
      by_cases hg : s.lockOwner = some i ∧ phase s i = .ready
      · obtain ⟨_, hempty⟩ := hready i hg.2
        simp only [lockedStep, hg]
        constructor
        · simp [hempty]
        · intro j hj
          by_cases hji : j = i
          · subst j
            simp [setPhase, phase] at hj
          · have old_ready : phase s j = .ready := by simpa [setPhase, phase, hji] using hj
            have owner := (hready j old_ready).1
            have same : i = j := Option.some.inj (hg.1.symm.trans owner)
            exact False.elim (hji same.symm)
      · simp only [lockedStep, hg, ↓reduceIte]
        exact ⟨hlive, hready⟩

/-- Every finite interleaving, for any number of starters, preserves the
one-live-session invariant. -/
theorem safe_after (s : State) (schedule : List Action) (h : Safe s) :
    (run lockedStep s schedule).live ≤ 1 := by
  induction schedule generalizing s with
  | nil => exact h.1
  | cons a rest ih => exact ih (lockedStep s a) (locked_step_safe s a h)

def initial (existingLive : Nat) : State := ⟨fun _ => .idle, none, existingLive⟩

theorem initial_safe (existingLive : Nat) (h : existingLive ≤ 1) :
    Safe (initial existingLive) := by
  constructor
  · exact h
  · intro i hi
    simp [initial, phase] at hi

/-- Starting with zero or one existing live session, every finite interleaving
of any number of starters preserves the invariant. -/
theorem after_one_live (existingLive : Nat) (schedule : List Action)
    (h : existingLive ≤ 1) : (run lockedStep (initial existingLive) schedule).live ≤ 1 :=
  safe_after _ schedule (initial_safe existingLive h)

def twoStarters : State := initial 0

/-- Without the ownership row lock, both starters can observe no live session
before either creates. -/
example :
    (run unlockedStep twoStarters
      [.lookup 0, .lookup 1, .create 0, .create 1]).live = 2 := by decide

theorem before_two_starters_create :
    (run unlockedStep twoStarters
      [.lookup 0, .lookup 1, .create 0, .create 1]).live = 2 := by decide

end RuntimeSessionUniqueness
end SyrusModel
