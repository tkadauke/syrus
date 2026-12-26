/-!
# Cancellation promptly ends an in-flight monitor run

`RuleService#cancel_run` records a stop request for a running run. Disabling a
monitor and making a new version current call `cancel_runs_of`, so all three
sources reach that same durable request. `RunChannel#stop_requested?` is polled
by `ProcessRunner` while the child is executing, including while one step is
still in flight. It reloads the run and stops the child as soon as it observes
the request; `RunChannel#call` then records the run as interrupted.

The actors below interleave one transition at a time. `request` is the durable
database write, `poll` is the supervisor callback, and `stepCompletes` is the
executor returning and `RunnerApi#record_step_result` persisting its result.
That completion may race ahead of the supervisor poll even after cancellation
is durable: the Ruby API saves the result before its reply tells the runner
about cancellation. `runnerFinishes` is `executeRun` using that reply to finish
as cancelled. `run` accepts an arbitrary list, so the result is over every
finite schedule rather than one enumerated trace.

The liveness theorem states its fairness premise as the final `poll`: after
any finite interleaving following the request, either `executeRun` has already
finished as cancelled or `ProcessRunner` eventually polls again and interrupts
the run. The schedule invariant proves the durable request cannot be lost. The
blocked-step conformance spec covers the narrower no-completion execution: its
fake executor cannot return, so the only exit is this poll. The old channel
predicate looked only at its local interruption reason; the named
counterexample retains that pre-fix behavior.
-/

namespace MonitorsModel
namespace CancellationLiveness

inductive Source where
  | cancelRequest | monitorDisabled | newVersionCurrent
  deriving DecidableEq, Repr

inductive State where
  | running | interrupted | cancelled
  deriving DecidableEq, Repr

structure Progress where
  state : State
  cancelRequested : Bool
  stepCompleted : Bool
  runnerObservedCancel : Bool
  deriving DecidableEq, Repr

inductive Action where
  | request (source : Source)
  | poll
  | stepCompletes
  | runnerFinishes
  | executorWaits
  deriving DecidableEq, Repr

/-- `cancel_run`, directly or through `cancel_runs_of`. -/
def requestStop (_source : Source) (p : Progress) : Progress :=
  { p with cancelRequested := true }

/-- The pre-fix `RunChannel` poll ignored the durable request. -/
def oldPoll (p : Progress) : Progress := p

/-- The fixed channel poll interrupts without requiring step completion. -/
def poll (p : Progress) : Progress :=
  match p.state with
  | .interrupted | .cancelled => p
  | .running => if p.cancelRequested then { p with state := .interrupted } else p

/-- One independently schedulable actor transition. Matching
`record_step_result`, a running step may persist completion even after the
durable request; a later supervisor poll still interrupts the run. -/
def step (p : Progress) : Action → Progress
  | .request source => requestStop source p
  | .poll => poll p
  | .stepCompletes =>
      if p.state == .running then
        { p with
          stepCompleted := true
          runnerObservedCancel := p.cancelRequested }
      else p
  | .runnerFinishes =>
      if p.state == .running && p.runnerObservedCancel then
        { p with state := .cancelled }
      else p
  | .executorWaits => p

def run (p : Progress) (schedule : List Action) : Progress :=
  schedule.foldl step p

def blocked : Progress := ⟨.running, false, false, false⟩

/-- After cancellation is durable, no modeled actor can erase the request. -/
def Safe (p : Progress) : Prop :=
  p.cancelRequested = true

theorem step_preserves_safe (p : Progress) (action : Action) (h : Safe p) :
    Safe (step p action) := by
  rcases p with ⟨state, requested, completed, observed⟩
  cases action <;> cases state <;> cases observed <;>
    simp_all [Safe, step, requestStop, poll]

theorem run_preserves_safe (p : Progress) (schedule : List Action) (h : Safe p) :
    Safe (run p schedule) := by
  induction schedule generalizing p with
  | nil => simpa [run] using h
  | cons action rest ih =>
      simp only [run, List.foldl_cons]
      exact ih (step p action) (step_preserves_safe p action h)

/-- Every finite interleaving after any cancellation source preserves its
durable stop request, including an interleaving where the step result wins the
race with the supervisor poll. -/
theorem every_schedule_before_poll_is_safe (source : Source) (schedule : List Action) :
    Safe (run (requestStop source blocked) schedule) := by
  apply run_preserves_safe
  simp [Safe, requestStop, blocked]

/-- The liveness result under the explicit fairness premise that the
supervisor takes another poll after any finite interleaving. -/
theorem fair_poll_after_every_schedule (source : Source) (schedule : List Action) :
    let beforePoll := run (requestStop source blocked) schedule
    (step beforePoll .poll).state = .interrupted ∨
      (step beforePoll .poll).state = .cancelled := by
  have hs := every_schedule_before_poll_is_safe source schedule
  cases hp : run (requestStop source blocked) schedule with
  | mk state requested completed observed =>
      cases state <;> simp_all [Safe, step, poll]

/-- This concrete example records the real race: `record_step_result` may save
the current result after cancellation is durable but before the next poll.
The arbitrary-schedule theorem above includes this ordering. -/
theorem example_step_completion_can_precede_poll :
    (step (requestStop .cancelRequest blocked) .stepCompletes).stepCompleted = true := by
  decide

/-- This concrete example is the other real terminal path: the saved result's
reply reports cancellation and `executeRun` may finish as cancelled before a
supervisor poll wins the race. -/
theorem example_runner_can_finish_cancelled_before_poll :
    let completed := step (requestStop .cancelRequest blocked) .stepCompletes
    (step completed .runnerFinishes).state = .cancelled := by
  decide

/-- This concrete `decide` counterexample checks only the old predicate after
one direct request; it is not the arbitrary-schedule liveness proof. -/
theorem before_old_poll_can_leave_cancelled_run_running :
    (oldPoll (requestStop .cancelRequest blocked)).state = .running := by decide

end CancellationLiveness
end MonitorsModel
