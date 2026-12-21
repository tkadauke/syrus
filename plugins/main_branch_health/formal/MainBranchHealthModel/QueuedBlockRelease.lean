/-!
# Main-health blocks on queued work always clear

This models the placement and release protocol shared by
`MainHealthChangedService` and `StepDispatcher`. A state records the Ruby
guards which matter to that protocol: active/queued work, whether a Run
exists, the shared gate, the raw WorkUnit block, and an admission wake.

`Op` exposes each concurrent actor as one atomic Ruby operation. Thus an
arbitrary `List Op` is an arbitrary finite interleaving of health changes,
placement attempts, admission workers, Run creation, and abandonment.
`all_schedules_preserve_release` proves by induction, rather than enumeration,
that no schedule can leave an active main-health block once main is healthy.

Placement always schedules an admission wake. The liveness result
`fair_admission_releases` explicitly assumes the ordinary Solid Queue fairness
premise: a wake that remains scheduled is eventually delivered while the gate
remains open. Permanent queue/worker loss, a new breakage before delivery,
and database failure are outside the domain.

`before_policy_mismatch_stays_blocked` retains the production counterexample
where the old placement ignored the policy gate and scheduled no wake.
`before_stale_reason_filter_prevents_release` retains the counterexample where
healthy main hid the raw reason from the mutation path.
-/

namespace MainBranchHealthModel
namespace QueuedBlockRelease

inductive Trigger where
  | admission
  | recovery
  | abandonment
  deriving DecidableEq, Repr

structure In where
  queued : Bool
  hasRun : Bool
  gate : Bool
  trigger : Trigger
  deriving DecidableEq, Repr

structure State where
  active : Bool
  queued : Bool
  hasRun : Bool
  gate : Bool
  blocked : Bool
  wakeScheduled : Bool
  healthy : Bool
  deriving DecidableEq, Repr

def eligible (s : State) : Bool := s.active && s.queued && !s.hasRun && s.gate

def initial (i : In) : State :=
  { active := true, queued := i.queued, hasRun := i.hasRun, gate := i.gate,
    blocked := false, wakeScheduled := false, healthy := !i.gate }

/-- Both placement callers use the shared gate and enqueue a wake whenever
they place the block. -/
def placeState (s : State) : State :=
  if eligible s then
    { s with blocked := true, wakeScheduled := true, healthy := false }
  else s

def place (i : In) : State := placeState (initial i)

/-- A delivered admission either rechecks a closed gate and leaves its wake in
place, or raw-matches and clears the old block after the gate opens. -/
def admission (s : State) : State :=
  if !s.active then s
  else if s.gate then
    if eligible s then placeState { s with wakeScheduled := false }
    else { s with blocked := false, wakeScheduled := false }
  else { s with blocked := false, wakeScheduled := false, healthy := true }

/-- The healthy-transition callback opens the gate and synchronously sweeps
the raw main-health WorkUnit projection. -/
def recovery (s : State) : State :=
  if s.active then
    { s with gate := false, healthy := true, blocked := false, wakeScheduled := false }
  else s

def abandonment (s : State) : State :=
  { s with active := false, blocked := false, wakeScheduled := false }

/-- A newly observed breakage closes the gate and performs the per-workflow
placement attempt in the same health-change callback. -/
def breakage (s : State) : State :=
  placeState { s with gate := true, healthy := false }

def addRun (s : State) : State :=
  { s with hasRun := true, blocked := false, wakeScheduled := false }

def release (trigger : Trigger) (s : State) : State :=
  match trigger with
  | .admission => admission { s with gate := false, healthy := true }
  | .recovery => recovery s
  | .abandonment => abandonment s

def released (s : State) : Bool := !s.active || !s.blocked

inductive Op where
  | place | admission | recovery | breakage | addRun | abandonment

def step (s : State) : Op → State
  | .place => placeState s
  | .admission => admission s
  | .recovery => recovery s
  | .breakage => breakage s
  | .addRun => addRun s
  | .abandonment => abandonment s

def run (s : State) : List Op → State
  | [] => s
  | op :: rest => run (step s op) rest

/-- The protocol invariant: healthy or abandoned work never retains a raw
main-health block, and every remaining block owns an admission wake. -/
def Safe (s : State) : Prop :=
  (s.active = false → s.blocked = false) ∧
  (s.healthy = true → s.blocked = false) ∧
  (s.blocked = true → s.wakeScheduled = true)

theorem initial_safe (i : In) : Safe (place i) := by
  rcases i with ⟨queued, hasRun, gate, trigger⟩
  cases queued <;> cases hasRun <;> cases gate <;>
    simp [Safe, place, placeState, initial, eligible]

theorem step_safe (s : State) (op : Op) (h : Safe s) : Safe (step s op) := by
  cases op with
  | place =>
      simp only [step, placeState]
      split
      · simp [eligible] at *
        simp [Safe, *]
      · exact h
  | admission =>
      simp only [step, admission]
      split
      · exact h
      · split
        · split
          · simp [eligible] at *
            simp [placeState, eligible, Safe, *]
          · simp [Safe]
        · simp [Safe]
  | recovery =>
      simp only [step, recovery]
      split
      · simp [Safe]
      · exact h
  | breakage =>
      simp only [step, breakage, placeState]
      split
      · simp [eligible] at *
        simp [Safe, *]
      · simp_all [Safe]
  | addRun => simp [step, addRun, Safe]
  | abandonment => simp [step, abandonment, Safe]

theorem run_safe (s : State) (ops : List Op) (h : Safe s) : Safe (run s ops) := by
  induction ops generalizing s with
  | nil => simpa [run] using h
  | cons op rest ih =>
      simp only [run]
      exact ih (step s op) (step_safe s op h)

/-- For every initial input and every finite schedule of all modeled actors,
healthy or abandoned work has no main-health block. -/
theorem all_schedules_preserve_release (i : In) (ops : List Op) :
    let s := run (place i) ops
    s.active = false ∨ s.healthy = false ∨ s.blocked = false :=
  by
    have hs := run_safe (place i) ops (initial_safe i)
    cases hactive : (run (place i) ops).active <;>
      cases hhealthy : (run (place i) ops).healthy <;>
      simp_all [Safe]

/-- Queue fairness premise made explicit: after any finite interleaving which
leaves a block and wake in place, if main stays healthy/open until that wake is
delivered, the admission operation releases the block. -/
theorem fair_admission_releases (i : In) (ops : List Op)
    (_hscheduled : (run (place i) ops).wakeScheduled = true)
    (hopen : (run (place i) ops).gate = false) :
    (admission (run (place i) ops)).blocked = false := by
  have hs := run_safe (place i) ops (initial_safe i)
  cases hactive : (run (place i) ops).active <;>
    simp_all [Safe, admission]

def bools : List Bool := [true, false]
def triggers : List Trigger := [.admission, .recovery, .abandonment]
def inputs : List In :=
  bools.flatMap fun queued => bools.flatMap fun hasRun => bools.flatMap fun gate =>
    triggers.map fun trigger => ⟨queued, hasRun, gate, trigger⟩

/-- Fixture boundary only: the 24 cases (2³ booleans × 3 triggers) exhaust
the conformance domain and check exact placement plus one real release call.
The arbitrary-schedule proof above is not derived from this finite search. -/
theorem fixture_cases_are_exact : inputs.length = 24 := by native_decide

/-- The old health-change placement ignored the policy gate and enqueued no
admission. Under a non-blocking policy it could create a permanent block. This
`decide` checks exactly one concrete old state. -/
theorem before_policy_mismatch_stays_blocked :
    let old : State := ⟨true, true, false, false, true, false, false⟩
    old.blocked = true ∧ old.wakeScheduled = false := by decide

/-- The unfixed release checked the presentation-filtered reason. Healthy
main hid that reason, so the mutation was skipped and the block survived. This
`decide` checks exactly one concrete old state. -/
theorem before_stale_reason_filter_prevents_release :
    let placed : State := ⟨true, true, false, false, true, true, true⟩
    let presentationReportsReason := placed.blocked && !placed.healthy
    let after := if presentationReportsReason then admission placed else placed
    after.blocked = true := by decide

end QueuedBlockRelease
end MainBranchHealthModel
