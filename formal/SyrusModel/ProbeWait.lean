/-!
# A WAIT on a typed probe is not an attempt

A rung of an escalation ladder may be a WAIT: the failure depends on something
outside the Job (the network, GitHub, the database, a rate-limit window, a
worker, the base branch), so the ladder holds until a typed probe
(`Probes::Result`) reports that dependency healthy. Ruby: `ProbeWait.decide`
(the decision) and `AutoRetryJob#reschedule_if_probe_failing` (the wait on the
attempt that is already charged).

A wait has three outcomes, decided only from the probe's status and how long
the wait has lasted:

- `release`: the probe passed; the wait ends.
- `hold`: the probe still fails and the wait is inside its cap.
- `expire`: the cap ran out; the wait ends anyway, so a probe that never clears
  cannot hold a Job forever.

Theorems:

- `wait_never_advances_ladder`: a step of a wait, whichever of the three
  outcomes it takes, leaves the ladder's rung cursor unchanged. The rung is
  spent once, by the attempt that waits; the wait neither charges another nor
  gives that one back.
- `wait_ends_on_probe_change`: a passing probe always ends the wait, and a wait
  only holds while its probe fails inside the cap.
- `wait_ends_within_cap`: against a probe that never passes, a wait that
  advances at least one second per look is over after `cap` looks.
-/

namespace SyrusModel
namespace ProbeWait

inductive Action where
  | hold | release | expire
  deriving DecidableEq, Repr

/-- The ladder's rung cursor and how long the current wait has lasted. -/
structure State where
  rung : Nat
  waited : Nat
  deriving DecidableEq, Repr

/-- `ProbeWait.decide`. -/
def decide (cap : Nat) (passed : Bool) (waited : Nat) : Action :=
  if passed then .release else if cap ≤ waited then .expire else .hold

/-- One look at the probe, `dt` seconds after the last. A hold lengthens the
    wait; a release or an expiry ends it. The rung is never touched. -/
def step (cap : Nat) (passed : Bool) (dt : Nat) (s : State) : State :=
  match decide cap passed s.waited with
  | .hold => { s with waited := s.waited + dt }
  | .release => s
  | .expire => s

theorem wait_never_advances_ladder (cap : Nat) (passed : Bool) (dt : Nat) (s : State) :
    (step cap passed dt s).rung = s.rung := by
  unfold step
  split <;> rfl

theorem wait_ends_on_probe_change (cap waited : Nat) :
    decide cap true waited = .release := by
  simp [decide]

theorem hold_only_while_failing_inside_cap {cap : Nat} {passed : Bool} {waited : Nat}
    (h : decide cap passed waited = .hold) : passed = false ∧ waited < cap := by
  unfold decide at h
  split at h
  · cases h
  · split at h
    · cases h
    · rename_i hp hc
      refine ⟨?_, by omega⟩
      simpa using hp

/-- The wait's length after `n` looks at a probe that keeps failing. -/
def waitedAfter (cap dt : Nat) : Nat → Nat → Nat
  | 0, w => w
  | n + 1, w => waitedAfter cap dt n (if cap ≤ w then w else w + dt)

theorem waitedAfter_ge (cap dt : Nat) (hdt : 1 ≤ dt) :
    ∀ (n w : Nat), min cap (w + n) ≤ waitedAfter cap dt n w := by
  intro n
  induction n with
  | zero => intro w; simp only [waitedAfter, Nat.add_zero]; omega
  | succ n ih =>
    intro w
    simp only [waitedAfter]
    have := ih (if cap ≤ w then w else w + dt)
    split at this <;> split <;> omega

theorem wait_ends_within_cap (cap dt : Nat) (hdt : 1 ≤ dt) :
    decide cap false (waitedAfter cap dt cap 0) = .expire := by
  have h := waitedAfter_ge cap dt hdt cap 0
  have h2 : cap ≤ waitedAfter cap dt cap 0 := by omega
  simp [decide, h2]

end ProbeWait
end SyrusModel
