/-!
# Cancellation promptly ends an in-flight monitor run

`RuleService#cancel_run` records a stop request for a running run. Disabling a
monitor and making a new version current call `cancel_runs_of`, so all three
sources reach that same durable request. `RunChannel#stop_requested?` is polled
by `ProcessRunner` while the child is executing, including while one step is
still in flight. It reloads the run and stops the child as soon as it observes
the request; `RunChannel#call` then records the run as interrupted.

The old channel predicate looked only at its local interruption reason. The
named `old_poll_can_leave_cancelled_run_running` counterexample retains that
pre-fix behavior: a cancellation request while a step never returns leaves the
run running. The runner also learns of cancellation from
`RunnerApi#record_step_result`, but that message occurs only after the current
step and therefore cannot establish this liveness property.

Under the operational fairness assumption that `ProcessRunner` takes another
poll, proved here:

* every cancellation source records the same stop request;
* the next corrected poll ends an in-flight run as interrupted, without a step
  completion (`cancel_ends_on_next_poll`);
* once terminal, subsequent polls leave the run terminal.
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

def blocked : Progress := ⟨.running, false, false⟩

/-- Named counterexample for the behavior before this fix. -/
theorem old_poll_can_leave_cancelled_run_running :
    (oldPoll (requestStop .cancelRequest blocked)).state = .running := by decide

theorem every_source_requests_stop (source : Source) (p : Progress) :
    (requestStop source p).cancelRequested = true := by
  cases source <;> rfl

theorem cancel_ends_on_next_poll (source : Source) :
    poll (requestStop source blocked) = ⟨.interrupted, true, false⟩ := by
  cases source <;> rfl

theorem terminal_stays_terminal (p : Progress) (h : p.state = .interrupted) :
    (poll p).state = .interrupted := by
  cases p
  simp_all [poll]

end CancellationLiveness
end MonitorsModel
