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
executor trying to return the current step. Once a request is durable,
`stepCompletes` cannot record completion: cancellation wins that race at the
supervision boundary. `run` accepts an arbitrary list, so the safety result is
over every finite schedule rather than one enumerated trace.

The liveness theorem states its fairness premise as the final `poll`: after
any finite interleaving following the request, `ProcessRunner` eventually
polls again. That poll interrupts the run, and the schedule invariant proves
the in-flight step was not completed first. The old channel predicate looked
only at its local interruption reason; the named counterexample retains that
pre-fix behavior.
-/

namespace MonitorsModel
namespace CancellationLiveness

inductive Source where
  | cancelRequest | monitorDisabled | newVersionCurrent
  deriving DecidableEq, Repr

inductive State where
  | running | interrupted
  deriving DecidableEq, Repr

structure Progress where
  state : State
  cancelRequested : Bool
  stepCompleted : Bool
  deriving DecidableEq, Repr

inductive Action where
  | request (source : Source)
  | poll
  | stepCompletes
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
  | .interrupted => p
  | .running => if p.cancelRequested then { p with state := .interrupted } else p

/-- One independently schedulable actor transition. A step may complete only
while no durable cancellation request exists. -/
def step (p : Progress) : Action → Progress
  | .request source => requestStop source p
  | .poll => poll p
  | .stepCompletes =>
      if p.state == .running && !p.cancelRequested then
        { p with stepCompleted := true }
      else p
  | .executorWaits => p

def run (p : Progress) (schedule : List Action) : Progress :=
  schedule.foldl step p

def blocked : Progress := ⟨.running, false, false⟩

/-- After cancellation is durable, no interleaving can record the in-flight
step as complete. -/
def Safe (p : Progress) : Prop :=
  p.cancelRequested = true ∧ p.stepCompleted = false

theorem step_preserves_safe (p : Progress) (action : Action) (h : Safe p) :
    Safe (step p action) := by
  rcases p with ⟨state, requested, completed⟩
  cases action <;> cases state <;>
    simp_all [Safe, step, requestStop, poll]

theorem run_preserves_safe (p : Progress) (schedule : List Action) (h : Safe p) :
    Safe (run p schedule) := by
  induction schedule generalizing p with
  | nil => simpa [run] using h
  | cons action rest ih =>
      simp only [run, List.foldl_cons]
      exact ih (step p action) (step_preserves_safe p action h)

/-- Every finite interleaving after any cancellation source preserves the
fact that the in-flight step has not completed. -/
theorem every_schedule_before_poll_is_safe (source : Source) (schedule : List Action) :
    Safe (run (requestStop source blocked) schedule) := by
  apply run_preserves_safe
  simp [Safe, requestStop, blocked]

/-- The liveness result under the explicit fairness premise that the
supervisor takes another poll after any finite interleaving. -/
theorem fair_poll_after_every_schedule (source : Source) (schedule : List Action) :
    let beforePoll := run (requestStop source blocked) schedule
    (step beforePoll .poll).state = .interrupted ∧
      (step beforePoll .poll).stepCompleted = false := by
  have hs := every_schedule_before_poll_is_safe source schedule
  cases hp : run (requestStop source blocked) schedule with
  | mk state requested completed =>
      cases state <;> simp_all [Safe, step, poll]

/-- This concrete `decide` counterexample checks only the old predicate after
one direct request; it is not the arbitrary-schedule liveness proof. -/
theorem before_old_poll_can_leave_cancelled_run_running :
    (oldPoll (requestStop .cancelRequest blocked)).state = .running := by decide

end CancellationLiveness
end MonitorsModel
