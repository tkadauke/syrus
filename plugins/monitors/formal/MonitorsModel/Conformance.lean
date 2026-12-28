import MonitorsModel.Incidents
import MonitorsModel.InvestigationEscalation
import MonitorsModel.CapabilityPlacement
import MonitorsModel.ComparisonSafety
import MonitorsModel.DryRunProof
import MonitorsModel.LooseningApproval
import MonitorsModel.MonitorRuns
import MonitorsModel.MonitorLaunch
import MonitorsModel.MonitorScheduler
import MonitorsModel.Retention
import MonitorsModel.ScriptOutcome
import MonitorsModel.StallSafety
import MonitorsModel.Teardown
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

/-! ## `capability_placement`: queue-time versus execution-time step state -/

structure CapabilityPlacementInput where
  disable : String
  worker_offers : Bool
  deriving ToJson, FromJson, BEq

structure CapabilityPlacementOutput where
  queue_snapshot_accepts : Bool
  claim_time_accepts : Bool
  fixed_claim_accepts : Bool
  execution_enabled : Bool
  execution_safe : Bool
  deriving ToJson, FromJson

def disableTable : List (CapabilityPlacement.DisableSchedule × String) :=
  [(.permanent, "permanent"), (.enabledAtQueue, "enabled_at_queue"),
   (.expiresBeforeClaim, "expires_before_claim"),
   (.expiresAfterClaim, "expires_after_claim")]

def capabilityPlacementAnswer (i : CapabilityPlacementInput) : Except String CapabilityPlacementOutput := do
  let states ← enumFromJson "disable" disableTable (toJson i.disable)
  let s : CapabilityPlacement.Situation := ⟨states, i.worker_offers⟩
  pure {
    queue_snapshot_accepts := CapabilityPlacement.queueSnapshotAccepts s
    claim_time_accepts := CapabilityPlacement.claimTimeAccepts s
    fixed_claim_accepts := CapabilityPlacement.fixedClaimAccepts s
    execution_enabled := CapabilityPlacement.enabledAtExecution states
    execution_safe := !CapabilityPlacement.enabledAtExecution states || i.worker_offers
  }

def capabilityPlacementCases : List CapabilityPlacementInput :=
  disableTable.flatMap fun state => [false, true].map fun offered => ⟨state.2, offered⟩

def capabilityPlacement : Model :=
  Model.ofPartial "capability_placement" .fixture capabilityPlacementAnswer capabilityPlacementCases

/-! ## `stall_safety`: real step fields and run-stall constants -/

structure StallSafetyInput where
  step_type : String
  budget_fields : List String
  deriving ToJson, FromJson, BEq

structure StallSafetyOutput where
  field_budget_ms : Nat
  script_assertion_budget_ms : Nat
  stall_ms : Nat
  heartbeat_interval_ms : Nat
  sweep_threshold_ms : Nat
  safe : Bool
  deriving ToJson, FromJson

def stallSafetyCases : List StallSafetyInput :=
  [ ⟨"http", ["timeout_ms"]⟩, ⟨"browser", ["timeout_ms"]⟩,
    ⟨"poll", ["deadline_ms"]⟩, ⟨"email", ["timeout_ms"]⟩,
    ⟨"tcp", ["timeout_ms"]⟩, ⟨"tls", ["timeout_ms"]⟩,
    ⟨"wait", ["duration_ms"]⟩, ⟨"script", ["timeout_ms"]⟩ ]

def stallSafetyAnswer (_i : StallSafetyInput) : StallSafetyOutput :=
  { field_budget_ms := StallSafety.fieldBudgetMs
    script_assertion_budget_ms := StallSafety.scriptAssertionBudgetMs
    stall_ms := StallSafety.stallMs
    heartbeat_interval_ms := StallSafety.heartbeatIntervalMs
    sweep_threshold_ms := StallSafety.sweepThresholdMs
    safe := StallSafety.heartbeatIntervalMs < StallSafety.stallMs &&
      StallSafety.heartbeatIntervalMs < StallSafety.sweepThresholdMs }

def stallSafety : Model :=
  Model.ofFn "stall_safety" .fixture stallSafetyAnswer stallSafetyCases

/-! ## `retention_safety`: settings validation and the three retention cutoffs -/

structure RetentionInput where
  step_result_setting : Int
  artifact_setting : Int
  deriving ToJson, FromJson, BEq

structure RetentionOutput where
  step_result_days : Nat
  artifact_days : Nat
  in_flight_result_kept : Bool
  in_flight_artifact_kept : Bool
  valid_proof_kept : Bool
  deriving ToJson, FromJson

def retentionAnswer (i : RetentionInput) : RetentionOutput :=
  let resultDays := Retention.positiveSetting i.step_result_setting Retention.defaultStepResultDays
  let artifactDays := Retention.positiveSetting i.artifact_setting Retention.defaultArtifactDays
  { step_result_days := resultDays
    artifact_days := artifactDays
    in_flight_result_kept := !(Retention.purged Retention.oldestInFlight resultDays)
    in_flight_artifact_kept := !(Retention.purged Retention.oldestInFlight artifactDays)
    valid_proof_kept := !(Retention.purged Retention.oldestValidProof resultDays) }

/-- Invalid values, the accepted minimum, and both production defaults. -/
def retentionCases : List RetentionInput :=
  let bounds : List Int := [-1, 0, 1, 14, 90]
  bounds.flatMap fun results => bounds.map fun artifacts => ⟨results, artifacts⟩

def retentionSafety : Model :=
  Model.ofFn "retention_safety" .fixture retentionAnswer retentionCases

/-! ## `loosening_approval`: `Diff`, `RuleService#update_monitor` and `#decide` -/

/-- The seven loosening classes a change carries, `LooseningApproval.Change`. -/
structure ChangeJ where
  assertion_removed : Bool
  step_removed : Bool
  deadline_widened : Bool
  latency_widened : Bool
  assertion_relaxed : Bool
  disabled : Bool
  disable_extended : Bool
  deriving ToJson, FromJson, BEq

def ChangeJ.change (c : ChangeJ) : LooseningApproval.Change :=
  ⟨c.assertion_removed, c.step_removed, c.deadline_widened, c.latency_widened,
   c.assertion_relaxed, c.disabled, c.disable_extended⟩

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
  /-- `StepState.enabled?` for every branch of its normalized state space. -/
  step_enabled : List Bool
  /-- `Monitor#enabled?` for the corresponding persisted states. -/
  monitor_enabled : List Bool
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
    step_enabled := [
      LooseningApproval.stepEnabled .enabled,
      LooseningApproval.stepEnabled .permanent,
      LooseningApproval.stepEnabled .beforeExpiry,
      LooseningApproval.stepEnabled .afterExpiry,
      LooseningApproval.stepEnabled .invalid]
    monitor_enabled := [
      LooseningApproval.monitorEnabled .enabled,
      LooseningApproval.monitorEnabled .permanent,
      LooseningApproval.monitorEnabled .beforeExpiry,
      LooseningApproval.monitorEnabled .afterExpiry]
  }

/-- Every combination of the seven classes. -/
def allChanges : List ChangeJ :=
  let bs := [false, true]
  bs.flatMap fun a => bs.flatMap fun b => bs.flatMap fun c => bs.flatMap fun d =>
    bs.flatMap fun e => bs.flatMap fun f => bs.map fun g => ⟨a, b, c, d, e, f, g⟩

/-- No decision, each decision alone and every ordered pair. -/
def decisionSequences : List (List String) :=
  [[], ["approve"], ["reject"], ["approve", "approve"], ["approve", "reject"],
   ["reject", "approve"], ["reject", "reject"]]

def looseningApprovalCases : List LooseningApprovalInput :=
  allChanges.flatMap fun c => decisionSequences.map fun ds => ⟨c, ds⟩

def looseningApproval : Model :=
  Model.ofPartial "loosening_approval" .fixture looseningApprovalAnswer looseningApprovalCases

/-! ## `dry_run_proof`: `DryRunProof.call` over a candidate run -/

structure DryRunProofInput where
  same_target : Bool
  same_definition : Bool
  passed : Bool
  recent : Bool
  enabled : List Bool
  executed : List Bool
  deriving ToJson, FromJson, BEq

structure DryRunProofOutput where
  proved : Bool
  deriving ToJson, FromJson

def dryRunProofAnswer (i : DryRunProofInput) : Except String DryRunProofOutput := do
  let candidate : DryRunProof.Candidate :=
    ⟨i.same_target, i.same_definition, i.passed, i.recent, i.enabled, i.executed⟩
  pure { proved := DryRunProof.proves candidate }

def dryRunProofCases : List DryRunProofInput :=
  let bs := [false, true]
  let stepStates := bs.flatMap fun a => bs.map fun b => [a, b]
  bs.flatMap fun t => bs.flatMap fun d => bs.flatMap fun p => bs.flatMap fun r =>
    stepStates.flatMap fun enabled => stepStates.map fun executed =>
      ⟨t, d, p, r, enabled, executed⟩

def dryRunProof : Model :=
  Model.ofPartial "dry_run_proof" .fixture dryRunProofAnswer dryRunProofCases

/-! ## `comparison_safety`: Ruby `Comparison.relaxed?` and runner JS `test` -/

structure ComparisonSafetyInput where
  old_operator : String
  old_expected : String
  new_operator : String
  new_expected : String
  deriving ToJson, FromJson, BEq

structure ComparisonSafetyOutput where
  relaxed : Bool
  old_accepts : List Bool
  new_accepts : List Bool
  deriving ToJson, FromJson

def comparisonValueTable : List (ComparisonSafety.Value × String) :=
  [(.null, "null"), (.zero, "zero"), (.one, "one"), (.x, "x"), (.xy, "xy"),
   (.emptyArray, "empty_array"), (.xArray, "x_array"),
   (.emptyObject, "empty_object"), (.xObject, "x_object")]

def comparisonValueName (value : ComparisonSafety.Value) : String :=
  (comparisonValueTable.find? (·.1 == value)).map (·.2) |>.getD ""

def comparisonFields : ComparisonSafety.Comparison → String × String
  | .equals value => ("equals", comparisonValueName value)
  | .notEquals value => ("not_equals", comparisonValueName value)
  | .contains value => ("contains", comparisonValueName value)
  | .exists => ("exists", "null")
  | .missing => ("missing", "null")
  | .interval .value 0 true 1 true => ("in_range", "zero_one")
  | .interval .value 0 true 0 true => ("number_equals", "zero")
  | .interval .value 1 true 1 true => ("number_equals", "one")
  | .interval .value 0 true 2 false => ("number_at_least", "zero")
  | .interval .value 0 false 2 false => ("number_greater_than", "zero")
  | .interval .value (-2) false 0 true => ("number_at_most", "zero")
  | .interval .value (-2) false 0 false => ("number_less_than", "zero")
  | .interval .length (-2) false 1 true => ("length_at_most", "one")
  | .interval .length 0 true 0 true => ("length_equals", "zero")
  | .interval .length 1 true 1 true => ("length_equals", "one")
  | .interval .length 0 true 3 false => ("length_at_least", "zero")
  | .interval .length 0 false 3 false => ("length_greater_than", "zero")
  | .interval .length (-2) false 0 true => ("length_at_most", "zero")
  | .interval .length (-2) false 0 false => ("length_less_than", "zero")
  | _ => ("invalid", "null")

def decodeComparison (operator expected : String) : Except String ComparisonSafety.Comparison := do
  match operator with
  | "equals" => pure (.equals (← enumFromJson "comparison value" comparisonValueTable (toJson expected)))
  | "not_equals" => pure (.notEquals (← enumFromJson "comparison value" comparisonValueTable (toJson expected)))
  | "contains" => pure (.contains (← enumFromJson "comparison value" comparisonValueTable (toJson expected)))
  | "exists" => pure .exists
  | "missing" => pure .missing
  | "in_range" => pure (.interval .value 0 true 1 true)
  | "number_equals" => pure (.interval .value (if expected == "zero" then 0 else 1) true (if expected == "zero" then 0 else 1) true)
  | "number_at_least" => pure (.interval .value 0 true 2 false)
  | "number_greater_than" => pure (.interval .value 0 false 2 false)
  | "number_at_most" => pure (.interval .value (-2) false 0 true)
  | "number_less_than" => pure (.interval .value (-2) false 0 false)
  | "length_equals" => pure (.interval .length (if expected == "zero" then 0 else 1) true (if expected == "zero" then 0 else 1) true)
  | "length_at_least" => pure (.interval .length 0 true 3 false)
  | "length_greater_than" => pure (.interval .length 0 false 3 false)
  | "length_at_most" => pure (.interval .length (-2) false (if expected == "zero" then 0 else 1) true)
  | "length_less_than" => pure (.interval .length (-2) false 0 false)
  | _ => throw s!"unknown comparison operator {operator}"

def comparisonSafetyAnswer (i : ComparisonSafetyInput) : Except String ComparisonSafetyOutput := do
  let old ← decodeComparison i.old_operator i.old_expected
  let new ← decodeComparison i.new_operator i.new_expected
  pure ⟨ComparisonSafety.relaxed old new,
    ComparisonSafety.observations.map (ComparisonSafety.test old),
    ComparisonSafety.observations.map (ComparisonSafety.test new)⟩

def comparisonSafetyCases : List ComparisonSafetyInput :=
  ComparisonSafety.comparisons.flatMap fun old =>
    ComparisonSafety.comparisons.map fun new =>
      let oldFields := comparisonFields old
      let newFields := comparisonFields new
      ⟨oldFields.1, oldFields.2, newFields.1, newFields.2⟩

def comparisonSafety : Model :=
  Model.ofPartial "comparison_safety" .fixture comparisonSafetyAnswer comparisonSafetyCases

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

/-! ## `script_outcome`: `scriptOutcome` over what the runner observed of a script -/

def stepOutcomeTable : List (ScriptOutcome.Outcome × String) :=
  [(.passed, "passed"), (.assertionFailed, "assertion_failed"), (.timeout, "timeout"),
   (.unreachable, "unreachable"), (.authFailed, "auth_failed"), (.scriptError, "script_error"),
   (.setupFailed, "setup_failed"), (.skipped, "skipped")]

def stepOutcomeName (o : ScriptOutcome.Outcome) : String :=
  (stepOutcomeTable.find? (·.1 == o)).map (·.2) |>.getD ""

/-- The typed failures `ctx.http` raises, or none. -/
def hostFailureTable : List (Option ScriptOutcome.Outcome × String) :=
  [(none, "none"), (some .unreachable, "unreachable"), (some .authFailed, "auth_failed"),
   (some .setupFailed, "setup_failed"), (some .timeout, "timeout")]

structure ScriptOutcomeInput where
  deadline_exceeded : Bool
  expectation_failed : Bool
  thrown : Bool
  host_failure : String
  exited : Bool
  deriving ToJson, FromJson, BEq

structure ScriptOutcomeOutput where
  /-- The typed outcome of the script step or assertion. -/
  outcome : String
  deriving ToJson, FromJson

def scriptOutcomeAnswer (i : ScriptOutcomeInput) : Except String ScriptOutcomeOutput := do
  let host ← enumFromJson "host_failure" hostFailureTable (toJson i.host_failure)
  pure { outcome := stepOutcomeName (ScriptOutcome.scriptOutcome
    ⟨i.deadline_exceeded, i.expectation_failed, i.thrown, host, i.exited⟩) }

def scriptOutcomeCases : List ScriptOutcomeInput :=
  let bs := [false, true]
  bs.flatMap fun d => bs.flatMap fun e => bs.flatMap fun t => bs.flatMap fun x =>
    hostFailureTable.map fun h => ⟨d, e, t, h.2, x⟩

def scriptOutcomeModel : Model :=
  Model.ofPartial "script_outcome" .fixture scriptOutcomeAnswer scriptOutcomeCases

/-! ## `teardown_guarantee`: `executeRun` and `RunnerApi#finish` -/

def decisionName : Teardown.Decision → String
  | .passed => "passed"
  | .failed => "failed"
  | .cancelled => "cancelled"

/-- The outcome each main step would produce, the outcome of each teardown step
and the step whose recording carries the request to stop, if any. -/
structure TeardownInput where
  main : List String
  teardown : List String
  cancel_at : Option Nat
  deriving ToJson, FromJson, BEq

structure TeardownOutput where
  main_recorded : List String
  teardown_recorded : List String
  /-- `completed`, or `cancelled` when the run was asked to stop. -/
  finish : String
  /-- What the run is decided as from its main results: passed, failed or cancelled. -/
  decided : String
  deriving ToJson, FromJson

def teardownAnswer (i : TeardownInput) : Except String TeardownOutput := do
  let mains ← i.main.mapM fun n => enumFromJson "outcome" stepOutcomeTable (toJson n)
  let tds ← i.teardown.mapM fun n => enumFromJson "outcome" stepOutcomeTable (toJson n)
  let r := Teardown.execute mains tds i.cancel_at
  pure {
    main_recorded := r.main.map stepOutcomeName
    teardown_recorded := r.teardown.map stepOutcomeName
    finish := if r.cancelled then "cancelled" else "completed"
    decided := decisionName (Teardown.decide r)
  }

def teardownCases : List TeardownInput :=
  let steps := ["passed", "assertion_failed", "timeout", "script_error"]
  let mains := steps.flatMap fun a => steps.map fun b => [a, b]
  let tds := [[], ["passed"], ["script_error"], ["passed", "script_error"]]
  mains.flatMap fun m => tds.flatMap fun t => [none, some 0, some 1].map fun c => ⟨m, t, c⟩

def teardownGuarantee : Model :=
  Model.ofPartial "teardown_guarantee" .fixture teardownAnswer teardownCases

/-! ## `monitor_incidents`: `Confirmation#call` over the runs of one monitor -/

/-- What happens to a monitor, in order: `pass` (a first run passes), `flake` (a
first run fails and its repeat passes), `confirm_a` and `confirm_b` (a first
run fails and both repeats fail, with fingerprint a or b) and `ignored` (an
interrupted run). -/
structure IncidentsInput where
  events : List String
  deriving ToJson, FromJson, BEq

structure IncidentOut where
  fingerprint : String
  state : String
  consecutive_passes : Nat
  failure_count : Nat
  deriving ToJson, FromJson

structure IncidentsOutput where
  /-- The monitor's incidents, oldest first. -/
  incidents : List IncidentOut
  /-- `Monitor#flake_count`. -/
  flake_count : Nat
  deriving ToJson, FromJson

/-- What each event the specs name does, as model events. A failed first run
breaks the streak of every open incident before its repeats decide it. -/
def incidentEventTable : List (List Incidents.Event × String) :=
  [([.passedRun], "pass"), ([.failedRun, .flake], "flake"),
   ([.failedRun, .confirmedFailure 0], "confirm_a"), ([.failedRun, .confirmedFailure 1], "confirm_b"),
   ([.ignored], "ignored")]

def fingerprintName (n : Nat) : String := if n == 0 then "a" else "b"

def incidentsAnswer (i : IncidentsInput) : Except String IncidentsOutput := do
  let groups ← i.events.mapM fun name => enumFromJson "event" incidentEventTable (toJson name)
  let es := groups.flatten
  let world := Incidents.run [] es
  pure {
    incidents := world.reverse.map fun inc => {
      fingerprint := fingerprintName inc.fingerprint
      state := if inc.isOpen then "open" else "closed"
      consecutive_passes := inc.passes
      failure_count := inc.failures }
    flake_count := Incidents.flakeCount es
  }

/-- Every sequence of up to three events, and longer ones that reopen, close
and interleave. -/
def incidentsCases : List IncidentsInput :=
  let names := incidentEventTable.map (·.2)
  let one := names.map fun a => [a]
  let two := names.flatMap fun a => names.map fun b => [a, b]
  let three := names.flatMap fun a => names.flatMap fun b => names.map fun c => [a, b, c]
  let longer : List (List String) :=
    [["confirm_a", "pass", "pass", "confirm_a"], ["confirm_a", "pass", "flake", "pass"],
     ["confirm_a", "confirm_b", "pass", "pass", "pass"], ["confirm_a", "pass", "ignored", "pass"],
     ["confirm_a", "confirm_a", "pass", "pass"], ["confirm_a", "pass", "confirm_a", "pass", "pass"],
     ["confirm_a", "pass", "pass", "confirm_a", "confirm_a", "pass", "pass"]]
  ([] :: one ++ two ++ three ++ longer).map fun es => ⟨es⟩

def monitorIncidents : Model :=
  Model.ofPartial "monitor_incidents" .fixture incidentsAnswer incidentsCases

/-! ## `investigation_escalation`: `Starter`, `Submission`, `Decision` and `Escalation` over one incident -/

/-- What happens to one incident's investigation, in order. -/
structure EscalationInput where
  events : List String
  deriving ToJson, FromJson, BEq

structure EscalationOutput where
  /-- How many `Monitors::Investigation` rows the incident has. -/
  investigations : Nat
  /-- `Investigation#state`, or `none` before one exists. -/
  phase : String
  /-- `Investigation#decision`, or `none`. -/
  decision : String
  /-- Whether `escalated_at` is set. -/
  escalated : Bool
  /-- Operator notifications of kind `monitor_investigation_escalated`. -/
  notices : Nat
  /-- Fixes applied: a filed fix Job or a saved monitor change. -/
  applied : Nat
  deriving ToJson, FromJson

def escalationEventTable : List (List InvestigationEscalation.Event × String) :=
  [([.policyStart true], "policy_start"), ([.policyStart false], "policy_start_unlinked"),
   ([.operatorStart], "operator_start"),
   ([.report .productRegression (some .fixJob) false], "report_regression_fix"),
   ([.report .productRegression (some .fixJob) true], "report_regression_fix_auto"),
   ([.report .monitorDefect (some .monitorChange) false], "report_monitor_change"),
   ([.report .environment (some .rollback) false], "report_rollback"),
   ([.report .inconclusive Option.none false], "report_inconclusive"),
   ([.jobFailed], "job_failed"), ([.accept], "accept"), ([.reject], "reject")]

def invPhaseName : InvestigationEscalation.Phase → String
  | .none => "none" | .started => "started" | .reported => "reported" | .failed => "failed"

def invDecisionName : InvestigationEscalation.Decision → String
  | .none => "none" | .pending => "pending" | .accepted => "accepted" | .rejected => "rejected"
  | .filedAutomatically => "filed_automatically"

def escalationAnswer (i : EscalationInput) : Except String EscalationOutput := do
  let groups ← i.events.mapM fun name => enumFromJson "event" escalationEventTable (toJson name)
  let w := InvestigationEscalation.run InvestigationEscalation.initial groups.flatten
  pure {
    investigations := w.investigations
    phase := invPhaseName w.phase
    decision := invDecisionName w.decision
    escalated := w.escalated
    notices := w.notices
    applied := w.applied }

/-- Every sequence of up to two events, and longer ones that start, report,
decide and fail in every order that matters. -/
def escalationCases : List EscalationInput :=
  let names := escalationEventTable.map (·.2)
  let one := names.map fun a => [a]
  let two := names.flatMap fun a => names.map fun b => [a, b]
  let longer : List (List String) :=
    [["policy_start", "report_regression_fix", "accept"], ["policy_start", "report_regression_fix", "reject", "accept"],
     ["policy_start", "report_regression_fix_auto", "accept"], ["operator_start", "report_regression_fix_auto", "reject"],
     ["policy_start", "report_monitor_change", "accept", "accept"], ["policy_start", "report_rollback", "accept"],
     ["policy_start", "report_rollback", "accept", "accept"], ["policy_start", "report_rollback", "reject"],
     ["policy_start", "report_inconclusive", "accept"], ["policy_start", "report_inconclusive", "operator_start"],
     ["policy_start", "job_failed", "report_regression_fix"], ["policy_start", "job_failed", "policy_start", "operator_start"],
     ["policy_start_unlinked", "operator_start", "report_regression_fix"], ["policy_start_unlinked", "job_failed", "policy_start"],
     ["policy_start", "report_inconclusive", "report_regression_fix", "accept"],
     ["policy_start", "report_regression_fix", "report_inconclusive", "job_failed"],
     ["operator_start", "policy_start", "policy_start_unlinked", "job_failed", "job_failed"],
     ["policy_start", "report_rollback", "report_regression_fix", "reject"]]
  ([] :: one ++ two ++ longer).map fun es => ⟨es⟩

def investigationEscalation : Model :=
  Model.ofPartial "investigation_escalation" .fixture escalationAnswer escalationCases

def models : List Model := [capabilityPlacement, stallSafety, looseningApproval, dryRunProof,
  comparisonSafety, monitorRunTransitions, monitorRunLaunch, monitorSchedulerTick,
  scriptOutcomeModel, teardownGuarantee, monitorIncidents, investigationEscalation,
  retentionSafety]

end Conformance
end MonitorsModel
