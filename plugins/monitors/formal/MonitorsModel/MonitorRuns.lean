/-!
# The monitor run state machine

A monitor run (`Monitors::Run`) is `queued`, then `running`, then in exactly
one terminal state: `passed`, `failed`, `cancelled` or `interrupted`. The
AASM events are `begin_execution`, `record_pass`, `record_failure`,
`record_cancellation` and `record_interruption`; `record_pass` and
`record_failure` are guarded by the run's recorded step results
(`no_failing_results?` and `any_failing_result?`). `Run#track_in_flight` keeps
`in_flight_monitor_id` set while a run is not terminal, and a unique index on
that column lets the database refuse a second in-flight run of one monitor.

Proved here:

* a terminal run takes no event and so keeps its terminal state for good
  (`terminal_absorbing`, `terminal_stays`): every run ends in exactly one
  terminal state;
* only `failed` counts as a failure (`counts_as_failure_iff_failed`), so an
  interrupted or cancelled run is never counted (`interrupted_never_counts`),
  and no sequence of events that contains no `fail` event ever reaches
  `failed` (`no_failure_without_failing_event`);
* a run never leaves the terminal states and never re-enters in flight: no event
  moves a state to a more in-flight one (`step_never_gains_flight`);

The runs of one monitor and the launcher are in `MonitorLaunch`.
-/

namespace MonitorsModel
namespace MonitorRuns

/-- `Monitors::Run#state`. -/
inductive RunState where
  | queued | running | passed | failed | cancelled | interrupted
  deriving DecidableEq, Repr

/-- The AASM events of `Monitors::Run`. -/
inductive Event where
  | beginExecution | recordPass | recordFailure | recordCancellation | recordInterruption
  deriving DecidableEq, Repr

/-- `Run::TERMINAL_STATES`. -/
def isTerminal : RunState → Bool
  | .passed => true
  | .failed => true
  | .cancelled => true
  | .interrupted => true
  | .queued => false
  | .running => false

/-- `Run#in_flight?`: the state is not terminal. -/
def isInFlight (s : RunState) : Bool := !isTerminal s

/-- `Run#counts_as_failure?`: only `failed`. -/
def countsAsFailure : RunState → Bool
  | .failed => true
  | _ => false

/-- The AASM transition table. `hasFailing` is whether a step result of the run
is failing (`any_failing_result?`); `none` is an event the run refuses. -/
def step (s : RunState) (e : Event) (hasFailing : Bool) : Option RunState :=
  match s, e with
  | .queued, .beginExecution => some .running
  | .running, .recordPass => if hasFailing then none else some .passed
  | .running, .recordFailure => if hasFailing then some .failed else none
  | .queued, .recordCancellation => some .cancelled
  | .running, .recordCancellation => some .cancelled
  | .queued, .recordInterruption => some .interrupted
  | .running, .recordInterruption => some .interrupted
  | _, _ => none

/-- A terminal run takes no event. -/
theorem terminal_absorbing (s : RunState) (e : Event) (f : Bool) (h : isTerminal s = true) :
    step s e f = none := by
  cases s <;> cases e <;> simp [isTerminal, step] at h ⊢

/-- The state after a list of events, each applied only if the run accepts it.
A refused event leaves the run as it is. -/
def advance (s : RunState) (f : Bool) (es : List Event) : RunState :=
  es.foldl (fun cur e => (step cur e f).getD cur) s

/-- A terminal run keeps its state through any further events. -/
theorem terminal_stays (s : RunState) (f : Bool) (es : List Event) (h : isTerminal s = true) :
    advance s f es = s := by
  induction es with
  | nil => rfl
  | cons e rest ih =>
    have hnone := terminal_absorbing s e f h
    simpa [advance, List.foldl, hnone] using ih

/-- Only `failed` counts as a failure. -/
theorem counts_as_failure_iff_failed (s : RunState) : countsAsFailure s = true ↔ s = .failed := by
  cases s <;> simp [countsAsFailure]

theorem interrupted_never_counts : countsAsFailure .interrupted = false := rfl
theorem cancelled_never_counts : countsAsFailure .cancelled = false := rfl

/-- Reaching `failed` takes the `recordFailure` event. -/
theorem step_to_failed (s : RunState) (e : Event) (f : Bool) (h : step s e f = some .failed) :
    e = .recordFailure := by
  cases s <;> cases e <;> simp [step] at h ⊢ <;> split at h <;> simp_all

/-- Without a `recordFailure` event a run never ends `failed`, whatever its
results and however the worker is lost or the run cancelled. -/
theorem no_failure_without_failing_event (f : Bool) (es : List Event)
    (hno : Event.recordFailure ∉ es) :
    ∀ s, s ≠ .failed → advance s f es ≠ .failed := by
  induction es with
  | nil => intro s hs; simpa [advance] using hs
  | cons e rest ih =>
    intro s hs
    have hrest : Event.recordFailure ∉ rest := fun h => hno (List.mem_cons_of_mem _ h)
    have hne : e ≠ Event.recordFailure := fun h => hno (by simp [h])
    simp only [advance, List.foldl]
    cases hstep : step s e f with
    | none => simpa [advance] using ih hrest s hs
    | some s' =>
      have hs' : s' ≠ .failed := fun h => hne (step_to_failed s e f (by rw [hstep, h]))
      simpa [advance] using ih hrest s' hs'

/-- An event never moves a state to a more in-flight one: a state that results
is in flight only if the one it came from was. -/
theorem step_never_gains_flight (s s' : RunState) (e : Event) (f : Bool) (h : step s e f = some s') :
    isInFlight s' = true → isInFlight s = true := by
  intro hf
  cases s <;> cases e <;> simp [step] at h <;> (try split at h) <;> simp_all [isInFlight, isTerminal]

end MonitorRuns
end MonitorsModel
