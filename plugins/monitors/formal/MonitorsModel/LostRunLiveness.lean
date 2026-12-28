import MonitorsModel.MonitorScheduler

/-!
# Lost monitor runs are eventually swept

This model follows the recovery path shared by `Interruption.sweep!`,
`Interruption.worker_restarted!`, `SchedulerTickJob#perform`,
`ExecuteRunJob#perform`, and `RunLauncher#collision`.

A SIGKILL has no Ruby rescue path, so the pre-fix scheduler only observed the
lost `running` run as a collision. `oldTickLeavesLostRun` is the named
counterexample: arbitrarily many ticks leave that run in flight and no later
manual launch can pass the collision check.

The fixed tick sweeps before scheduling. Under the scheduler's existing
fairness assumption (an enabled plugin eventually receives a tick), every lost
run is terminal at the next tick and the monitor has an in-flight replacement.
Worker boot applies the same interruption transition immediately. The model
does not impose a deadline on the control-plane queue; "eventually" here means
the first tick that actually executes.

`sweepLost` deliberately abstracts two other branches of `Interruption.sweep!`.
The runner-stalled branch is irrelevant to this SIGKILL trace because the
worker-lost branch interrupts the same running run first; a later stalled pass
cannot change that now-terminal run. The queue-deadline branch applies only to
queued runs, while the run in this property was already `running` when its
worker disappeared.

`ExecuteRunJob#perform` is mirrored because it was the only pre-fix caller of
`sweep!`, but it has no transition in this model: after the SIGKILL no new
`ExecuteRunJob` executes. That absence is precisely why the old scheduler can
collide forever and why moving the sweep into the independently recurring tick
restores liveness.
-/

namespace MonitorsModel
namespace LostRunLiveness

open MonitorRuns MonitorLaunch MonitorScheduler

/-- `Interruption.interrupt!` applied to a run known to have lost its owner. -/
def sweepLost : RunState → RunState
  | .running => .interrupted
  | state => state

/-- The old tick ordered scheduling without a sweep. -/
def oldTick (state : RunState) (skipped : Nat) : List RunState × Nat :=
  tickMonitor true true [state] skipped

/-- The fixed tick sweeps before asking the scheduler to launch. -/
def fixedTick (state : RunState) (skipped : Nat) : List RunState × Nat :=
  tickMonitor true true [sweepLost state] skipped

/-- Pre-fix counterexample: a tick collides with the lost run forever. -/
example : oldTick .running 0 = ([.running], 1) := by decide

theorem oldTickLeavesLostRun (n : Nat) : oldTick .running n = ([.running], n + 1) := by
  simp [oldTick, tickMonitor, launchDue, inFlight, isInFlight, isTerminal]

/-- The first fair fixed tick terminals the lost run and queues a replacement. -/
theorem nextTickSweepsAndRelaunches (n : Nat) :
    fixedTick .running n = ([.queued, .interrupted], n) := by
  simp [fixedTick, sweepLost, tickMonitor, launchDue, inFlight, isInFlight, isTerminal]

/-- Worker restart recovery terminals the run even before a scheduler tick. -/
theorem workerRestartSweeps : sweepLost .running = .interrupted := rfl

/-- Once swept, the old run can never become in flight again. -/
theorem sweptRunStaysTerminal (events : List Event) :
    advance (sweepLost .running) false events = .interrupted := by
  exact terminal_stays .interrupted false events rfl

end LostRunLiveness
end MonitorsModel
