import MonitorsModel.MonitorRuns

/-!
# One monitor, at most one run in flight

`RunLauncher#call` queues a run only when the monitor has none in flight. A
scheduled or deploy run that is due meanwhile is skipped and counted on the
monitor (`RunLauncher#collision`). `Run#track_in_flight` keeps
`in_flight_monitor_id` set while a run is not terminal and a unique index on
that column lets the database refuse a second in-flight run.

Proved: launching preserves at most one run in flight, and so does any event on
any of the monitor's runs (`inFlight_le_one_after_launch`,
`inFlight_le_one_after_advance`); a launch that collides with a run in flight
changes no run and adds one to the skip count (`collision_skips`).
-/

namespace MonitorsModel
namespace MonitorLaunch

open MonitorRuns

/-- How many of a monitor's runs are in flight. -/
def inFlight (w : List RunState) : Nat := w.countP isInFlight

/-- `RunLauncher#call` for a run that is due on its own: queue it when the
monitor has no run in flight, otherwise skip it and count the skip. -/
def launchDue (w : List RunState) (skipped : Nat) : List RunState × Nat :=
  if inFlight w = 0 then (.queued :: w, skipped) else (w, skipped + 1)

/-- Launching keeps at most one run in flight. -/
theorem inFlight_le_one_after_launch (w : List RunState) (n : Nat) (h : inFlight w ≤ 1) :
    inFlight (launchDue w n).1 ≤ 1 := by
  unfold launchDue
  split
  · next h0 => simp [inFlight, isInFlight, isTerminal] at *; omega
  · exact h

/-- A launch that collides with a run in flight changes no run and counts a skip. -/
theorem collision_skips (w : List RunState) (n : Nat) (h : inFlight w ≠ 0) :
    launchDue w n = (w, n + 1) := by
  simp [launchDue, h]

/-- A launch with nothing in flight queues a run and counts no skip. -/
theorem free_launch_queues (w : List RunState) (n : Nat) (h : inFlight w = 0) :
    launchDue w n = (.queued :: w, n) := by
  simp [launchDue, h]

/-- An event on one of a monitor's runs, at position `pre.length`. -/
def advanceAt (pre post : List RunState) (s : RunState) (e : Event) (f : Bool) : Option (List RunState) :=
  (step s e f).map fun s' => pre ++ s' :: post

/-- An event on any run keeps at most one in flight. -/
theorem inFlight_le_one_after_advance (pre post : List RunState) (s s' : RunState) (e : Event) (f : Bool)
    (h : inFlight (pre ++ s :: post) ≤ 1) (hs : step s e f = some s') :
    inFlight (pre ++ s' :: post) ≤ 1 := by
  have hflight := step_never_gains_flight s s' e f hs
  simp only [inFlight, List.countP_append, List.countP_cons] at h ⊢
  by_cases h1 : isInFlight s' = true
  · simp [h1, hflight h1] at h ⊢; omega
  · simp [h1] at h ⊢; split at h <;> omega

end MonitorLaunch
end MonitorsModel
