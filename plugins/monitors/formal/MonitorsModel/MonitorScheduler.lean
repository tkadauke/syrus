import MonitorsModel.MonitorLaunch

/-!
# The scheduler: a due, enabled monitor with no run in flight gets exactly one run

`Scheduler#start_if_due` decides for one monitor on each tick. A monitor that is
disabled, or not yet due, is left alone. A due, enabled monitor goes through
`RunLauncher#call` exactly as a scheduled run does (`MonitorLaunch.launchDue`):
queued when it has no run in flight, otherwise skipped and counted.

Proved: a due, enabled monitor with nothing in flight gets exactly one run, which
is then its one run in flight (`due_free_gets_exactly_one`); a due, enabled
monitor with a run in flight gets none and counts a skip (`due_busy_skips`); a
monitor that is not due, or not enabled, changes nothing (`not_due_untouched`,
`disabled_untouched`); and a tick never leaves more than one run in flight
(`tick_inFlight_le_one`).
-/

namespace MonitorsModel
namespace MonitorScheduler

open MonitorRuns MonitorLaunch

/-- `Scheduler#start_if_due` for one monitor's runs and skip count. -/
def tickMonitor (enabled due : Bool) (w : List RunState) (skipped : Nat) : List RunState × Nat :=
  if enabled && due then launchDue w skipped else (w, skipped)

/-- A due, enabled monitor with nothing in flight gets exactly one run. -/
theorem due_free_gets_exactly_one (w : List RunState) (n : Nat) (h : inFlight w = 0) :
    (tickMonitor true true w n).1.length = w.length + 1 ∧
      inFlight (tickMonitor true true w n).1 = 1 ∧ (tickMonitor true true w n).2 = n := by
  have hl : launchDue w n = (.queued :: w, n) := free_launch_queues w n h
  have h0 : w.countP isInFlight = 0 := h
  simp [tickMonitor, hl, inFlight, isInFlight, isTerminal, h0]

/-- A due, enabled monitor with a run in flight gets no run and counts a skip. -/
theorem due_busy_skips (w : List RunState) (n : Nat) (h : inFlight w ≠ 0) :
    tickMonitor true true w n = (w, n + 1) := by
  simp [tickMonitor, collision_skips w n h]

/-- A monitor that is not due is left alone. -/
theorem not_due_untouched (enabled : Bool) (w : List RunState) (n : Nat) :
    tickMonitor enabled false w n = (w, n) := by
  simp [tickMonitor]

/-- A disabled monitor is left alone. -/
theorem disabled_untouched (due : Bool) (w : List RunState) (n : Nat) :
    tickMonitor false due w n = (w, n) := by
  simp [tickMonitor]

/-- A tick keeps at most one run in flight. -/
theorem tick_inFlight_le_one (enabled due : Bool) (w : List RunState) (n : Nat) (h : inFlight w ≤ 1) :
    inFlight (tickMonitor enabled due w n).1 ≤ 1 := by
  unfold tickMonitor
  split
  · exact inFlight_le_one_after_launch w n h
  · exact h

end MonitorScheduler
end MonitorsModel
