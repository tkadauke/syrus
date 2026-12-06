import SyrusModel.RuntimeJobCleanup
import SyrusModel.Oracle.Protocol

/-!
# Runtime Job cleanup as an oracle model (formal/ORACLE.md)

`RuntimeJobCleanup` is a property of interleavings: one `runtime_start`
(Operation begin, terminal-Job check, provider start, recheck, finish) racing
the owning Job turning terminal and its cleanup (mark stopping, provider stop,
finalize). An input is one of the model's `schedules 5 4` with both guards in
place (`Guards` default), which is the code today; the counterexamples
(`before_no_recheck_leaks`, `before_no_current_check_reports_running`) have no
Ruby to compare.

The answer is the final state once both actors are done: whether anything is
left running (a provider resource, or the session reading `running`), whether
a provider resource remains, the session's state, how the startup ended
(`refused` at Operation begin, `failed` at a terminal-Job check, `finished`
through `Operation#finish`) and how the cleanup ended (`completed`).

`fixture_answers_are_the_proofs` ties the answer to the theorems: no fixture
case leaves anything running, and every case ends `stopped` or `failed`.
-/

namespace SyrusModel
namespace Oracle
namespace RuntimeJobCleanupOracle

open Lean
open RuntimeJobCleanup

/-- The startup's events, in order: one per `sStep`. -/
def startupEvents : List String := ["s_begin", "s_check", "s_start", "s_recheck", "s_finish"]

/-- The Job's events, in order: one per `cStep`. -/
def cleanupEvents : List String := ["c_terminal", "c_mark", "c_stop", "c_finalize"]

def rowName : Row → String
  | .starting => "starting"
  | .running => "running"
  | .stopping => "stopping"
  | .stopped => "stopped"
  | .failed => "failed"

structure Input where
  /-- The interleaving: every startup and cleanup event once, each actor in order. -/
  events : List String
  deriving ToJson, FromJson

structure Output where
  /-- A provider resource still runs, or the session reads `running`. -/
  left_running : Bool
  /-- A provider resource still runs. -/
  resource : Bool
  /-- The session's final state. -/
  state : String
  /-- `refused` (Operation begin), `failed` (a terminal-Job check), `finished` (Operation#finish). -/
  startup : String
  /-- `completed`: the cleanup always finalizes. -/
  cleanup : String
  deriving ToJson, FromJson, BEq

/-- How the startup ended: the step at which it reached its final `sPc`. -/
def startupOutcome (pc : Nat) : String :=
  match pc with
  | 0 => "refused"
  | 4 => "finished"
  | _ => "failed"

/-- Replays a schedule, remembering the startup step that ended it. -/
def replay (sched : List Bool) : St × String :=
  sched.foldl (fun (s, out) pick =>
    if pick then
      let s' := sStep {} s
      (s', if s.sPc < 5 && s'.sPc == 5 then startupOutcome s.sPc else out)
    else (cStep s, out)) ({}, "pending")

def answerSched (sched : List Bool) : Output :=
  let (s, startup) := replay sched
  { left_running := !settled s
    resource := s.resource
    state := rowName s.row
    startup
    cleanup := if s.cPc == 4 then "completed" else "pending" }

def schedEvents (sched : List Bool) : List String :=
  (sched.foldl (fun (acc, ss, cs) pick =>
    if pick then (acc ++ ss.take 1, ss.drop 1, cs) else (acc ++ cs.take 1, ss, cs.drop 1))
    (([] : List String), startupEvents, cleanupEvents)).1

/-- Reads an interleaving back: each actor's events, in order, exactly once. -/
def parse (events : List String) : Except String (List Bool) := do
  let picks ← events.mapM fun e =>
    if startupEvents.contains e then pure true
    else if cleanupEvents.contains e then pure false
    else throw s!"unknown event {e}"
  if schedEvents picks == events then pure picks
  else throw "events must list each actor's steps once, in order"

def answer (i : Input) : Except String Output := do
  pure (answerSched (← parse i.events))

def cases : List Input := (schedules 5 4).map fun sch => ⟨schedEvents sch⟩

theorem fixture_answers_are_the_proofs :
    ((schedules 5 4).all fun sch =>
      let o := answerSched sch
      !o.left_running && o.cleanup == "completed" && o.startup != "pending" &&
        (o.state == "stopped" || o.state == "failed")) = true := by
  native_decide

#guard cases.length == 126
#guard cases.all fun c => (parse c.events).toOption.isSome
-- The startup finishes first; the cleanup then stops its resource.
#guard answerSched [true, true, true, true, true, false, false, false, false] ==
  { left_running := false, resource := false, state := "stopped", startup := "finished", cleanup := "completed" }
-- The Job turns terminal between the startup's checks: the recheck stops the resource.
#guard (answerSched [true, true, true, false, true, false, false, false, true]).startup == "failed"
-- The cleanup's operation is active when the startup begins: it is refused.
#guard (answerSched [false, false, true, true, true, true, true, false, false]).startup == "refused"

def model : Model := Model.ofPartial "runtime_job_cleanup" .fixture answer cases

end RuntimeJobCleanupOracle

/-- The models of this module. -/
def backfillPModels : List Model := [RuntimeJobCleanupOracle.model]

#guard backfillPModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome

end Oracle
end SyrusModel
