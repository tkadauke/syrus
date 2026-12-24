import MonitorsModel.LooseningApproval
import MonitorsModel.MonitorRuns
import MonitorsModel.MonitorLaunch
import MonitorsModel.MonitorScheduler
import SyrusModel.Oracle.Protocol

/-!
# The monitors decisions as oracle models (formal/ORACLE.md)

Served by `monitors_oracle` (`MonitorsModel.Oracle`). Each model's answer is the
model's own definition; `formal/regenerate-fixtures` writes
`plugins/monitors/formal/fixtures/<name>.json`, which the specs under
`plugins/monitors/spec/formal/` compare with the Ruby.
-/

namespace MonitorsModel
namespace Conformance

open Lean SyrusModel.Oracle

/-! ## `loosening_approval`: `Diff`, `RuleService#update_monitor` and `#decide` -/

/-- The six loosening kinds a change carries, `LooseningApproval.Change`. -/
structure ChangeJ where
  assertion_removed : Bool
  step_removed : Bool
  deadline_widened : Bool
  latency_widened : Bool
  assertion_relaxed : Bool
  step_disabled_without_expiry : Bool
  deriving ToJson, FromJson, BEq

def ChangeJ.change (c : ChangeJ) : LooseningApproval.Change :=
  ⟨c.assertion_removed, c.step_removed, c.deadline_widened, c.latency_widened,
   c.assertion_relaxed, c.step_disabled_without_expiry⟩

/-- A change, then decisions in order: `approve` or `reject`. -/
structure LooseningApprovalInput where
  change : ChangeJ
  decisions : List String
  deriving ToJson, FromJson, BEq

structure LooseningApprovalOutput where
  /-- Whether the change loosens a check (`Diff::Result#loosening?`). -/
  loosening : Bool
  /-- The saved version's approval state before any decision. -/
  initial : String
  /-- Whether the version is the monitor's current one after the decisions. -/
  current : Bool
  deriving ToJson, FromJson

def approvalName : LooseningApproval.Approval → String
  | .notRequired => "not_required"
  | .pending => "pending"
  | .approved => "approved"
  | .rejected => "rejected"

def decisionTable : List (Bool × String) := [(true, "approve"), (false, "reject")]

def looseningApprovalAnswer (i : LooseningApprovalInput) : Except String LooseningApprovalOutput := do
  let ds ← i.decisions.mapM fun name => enumFromJson "decision" decisionTable (toJson name)
  let c := i.change.change
  pure {
    loosening := LooseningApproval.loosening c
    initial := approvalName (LooseningApproval.initialState (LooseningApproval.loosening c))
    current := LooseningApproval.isCurrent c ds
  }

/-- Every combination of the six kinds. -/
def allChanges : List ChangeJ :=
  let bs := [false, true]
  bs.flatMap fun a => bs.flatMap fun b => bs.flatMap fun c => bs.flatMap fun d =>
    bs.flatMap fun e => bs.map fun f => ⟨a, b, c, d, e, f⟩

/-- No decision, each decision alone and every ordered pair. -/
def decisionSequences : List (List String) :=
  [[], ["approve"], ["reject"], ["approve", "approve"], ["approve", "reject"],
   ["reject", "approve"], ["reject", "reject"]]

def looseningApprovalCases : List LooseningApprovalInput :=
  allChanges.flatMap fun c => decisionSequences.map fun ds => ⟨c, ds⟩

def looseningApproval : Model :=
  Model.ofPartial "loosening_approval" .fixture looseningApprovalAnswer looseningApprovalCases

/-! ## `monitor_run_transitions`: the AASM events of `Monitors::Run` -/

def runStateTable : List (MonitorRuns.RunState × String) :=
  [(.queued, "queued"), (.running, "running"), (.passed, "passed"), (.failed, "failed"),
   (.cancelled, "cancelled"), (.interrupted, "interrupted")]

def runEventTable : List (MonitorRuns.Event × String) :=
  [(.beginExecution, "begin_execution"), (.recordPass, "record_pass"),
   (.recordFailure, "record_failure"), (.recordCancellation, "record_cancellation"),
   (.recordInterruption, "record_interruption")]

def runStateName (s : MonitorRuns.RunState) : String :=
  (runStateTable.find? (·.1 == s)).map (·.2) |>.getD ""

/-- A run in `state`, with or without a failing step result, and one event. -/
structure RunTransitionInput where
  state : String
  event : String
  has_failing : Bool
  deriving ToJson, FromJson, BEq

structure RunTransitionOutput where
  /-- Whether the run accepts the event (`may_<event>?`). -/
  allowed : Bool
  /-- The state after the event; the same state when it is refused. -/
  next : String
  /-- Whether that state counts as a failure (`Run#counts_as_failure?`). -/
  counts_as_failure : Bool
  deriving ToJson, FromJson

def runTransitionAnswer (i : RunTransitionInput) : Except String RunTransitionOutput := do
  let s ← enumFromJson "state" runStateTable (toJson i.state)
  let e ← enumFromJson "event" runEventTable (toJson i.event)
  let after := (MonitorRuns.step s e i.has_failing).getD s
  pure {
    allowed := (MonitorRuns.step s e i.has_failing).isSome
    next := runStateName after
    counts_as_failure := MonitorRuns.countsAsFailure after
  }

def runTransitionCases : List RunTransitionInput :=
  runStateTable.flatMap fun s => runEventTable.flatMap fun e =>
    [false, true].map fun f => ⟨s.2, e.2, f⟩

def monitorRunTransitions : Model :=
  Model.ofPartial "monitor_run_transitions" .fixture runTransitionAnswer runTransitionCases

/-! ## `monitor_run_launch`: `RunLauncher#call` for a run that is due -/

/-- What the monitor already has: nothing in flight, a run queued or a run
running, each with or without an earlier ended run. -/
structure RunLaunchInput where
  in_flight : String
  ended_run : Bool
  deriving ToJson, FromJson, BEq

structure RunLaunchOutput where
  /-- Whether a new run was queued. -/
  queued : Bool
  /-- How much the monitor's skipped count grew. -/
  skipped_added : Nat
  /-- How many of the monitor's runs are in flight afterwards. -/
  in_flight_after : Nat
  deriving ToJson, FromJson

def launchStateTable : List (Option MonitorRuns.RunState × String) :=
  [(none, "none"), (some .queued, "queued"), (some .running, "running")]

def runLaunchAnswer (i : RunLaunchInput) : Except String RunLaunchOutput := do
  let existing ← enumFromJson "in_flight" launchStateTable (toJson i.in_flight)
  let world : List MonitorRuns.RunState :=
    (existing.toList) ++ (if i.ended_run then [.passed] else [])
  let (after, skipped) := MonitorLaunch.launchDue world 0
  pure {
    queued := after.length > world.length
    skipped_added := skipped
    in_flight_after := MonitorLaunch.inFlight after
  }

def runLaunchCases : List RunLaunchInput :=
  launchStateTable.flatMap fun s => [false, true].map fun e => ⟨s.2, e⟩

def monitorRunLaunch : Model :=
  Model.ofPartial "monitor_run_launch" .fixture runLaunchAnswer runLaunchCases

/-! ## `monitor_scheduler_tick`: `Scheduler#start_if_due` for one monitor -/

/-- One monitor at a tick: enabled or not, due or not, and what it has in flight. -/
structure SchedulerTickInput where
  enabled : Bool
  due : Bool
  in_flight : String
  deriving ToJson, FromJson, BEq

structure SchedulerTickOutput where
  /-- How many runs the tick queued for the monitor. -/
  runs_started : Nat
  /-- How much the monitor's skipped count grew. -/
  skipped_added : Nat
  /-- How many of the monitor's runs are in flight afterwards. -/
  in_flight_after : Nat
  deriving ToJson, FromJson

def schedulerTickAnswer (i : SchedulerTickInput) : Except String SchedulerTickOutput := do
  let existing ← enumFromJson "in_flight" launchStateTable (toJson i.in_flight)
  let world : List MonitorRuns.RunState := existing.toList
  let (after, skipped) := MonitorScheduler.tickMonitor i.enabled i.due world 0
  pure {
    runs_started := after.length - world.length
    skipped_added := skipped
    in_flight_after := MonitorLaunch.inFlight after
  }

def schedulerTickCases : List SchedulerTickInput :=
  [false, true].flatMap fun e => [false, true].flatMap fun d =>
    launchStateTable.map fun s => ⟨e, d, s.2⟩

def monitorSchedulerTick : Model :=
  Model.ofPartial "monitor_scheduler_tick" .fixture schedulerTickAnswer schedulerTickCases

def models : List Model := [looseningApproval, monitorRunTransitions, monitorRunLaunch, monitorSchedulerTick]

end Conformance
end MonitorsModel
