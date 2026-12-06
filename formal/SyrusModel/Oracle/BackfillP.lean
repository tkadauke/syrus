import SyrusModel.RuntimeJobCleanup
import SyrusModel.Oracle.Protocol

/-!
# Runtime Job cleanup as an oracle model (formal/ORACLE.md)

`RuntimeJobCleanup` is a property of interleavings: one startup racing the
owning Job turning terminal and its cleanup (mark stopping, provider stop,
finalize). The input's `path` names the startup:

- `runtime_start`: the tool (Operation begin, terminal-Job check, provider
  start, recheck, finish), every one of the model's `schedules 5 4` with the
  default `Guards`;
- `visual_review`: `VisualReviewRuntimeSession#start!` (create the session
  `starting`, provider start, `mark_running!`), every `schedules 3 4` with
  `visualReview` and `vrGuarded` (the model's further startup steps are no-ops
  on this path, `visual_review_cases_are_the_model`).

Both are the code today; the counterexamples (`before_no_recheck_leaks`,
`before_no_current_check_reports_running`,
`before_visual_review_overwrites_cleanup`) have no Ruby to compare.

The answer is the final state once both actors are done: whether anything is
left running (a provider resource, or the session reading `running`), whether
a provider resource remains, the session's state, how the startup ended
(`refused` at Operation begin, `failed` at a terminal-Job check, `finished`
through `Operation#finish`; on the visual-review path `failed` when
`mark_running!` finds the Job terminal, `finished` when it marks the session
running) and how the cleanup ended (`completed`).

`fixture_answers_are_the_proofs` and `visual_review_answers_are_the_proofs`
tie the answers to the theorems: no fixture case leaves anything running, and
every case ends `stopped` or `failed`.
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

/-- The visual-review startup's events, in order: `sStep` with `visualReview`
from `sPc` 0, 2 and 3. -/
def visualReviewEvents : List String := ["v_create", "v_start", "v_mark"]

/-- The visual-review guards: the shipped `mark_running!`. -/
def vrGuards : Guards := { visualReview := true, vrGuarded := true }

/-- The two startup paths: their guards and the startup's events. -/
def pathGuards : String → Option (Guards × List String)
  | "runtime_start" => some ({}, startupEvents)
  | "visual_review" => some (vrGuards, visualReviewEvents)
  | _ => none

def rowName : Row → String
  | .starting => "starting"
  | .running => "running"
  | .stopping => "stopping"
  | .stopped => "stopped"
  | .failed => "failed"

structure Input where
  /-- The startup: `runtime_start` or `visual_review`. -/
  path : String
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
  /-- `refused` (Operation begin), `failed` (a terminal-Job check), `finished` (Operation#finish
  or `mark_running!`). -/
  startup : String
  /-- `completed`: the cleanup always finalizes. -/
  cleanup : String
  deriving ToJson, FromJson, BEq

/-- How the tool startup ended: the step at which it reached its final `sPc`. -/
def startupOutcome (pc : Nat) : String :=
  match pc with
  | 0 => "refused"
  | 4 => "finished"
  | _ => "failed"

/-- How the visual-review startup ended: `mark_running!` either marked the
session running or found the Job terminal (`start!` raises). -/
def visualReviewOutcome (s' : St) : String :=
  if s'.row == .running then "finished" else "failed"

/-- Replays a schedule, remembering the startup step that ended it. -/
def replay (g : Guards) (sched : List Bool) : St × String :=
  sched.foldl (fun (s, out) pick =>
    if pick then
      let s' := sStep g s
      (s', if s.sPc < 5 && s'.sPc == 5 then
        (if g.visualReview then visualReviewOutcome s' else startupOutcome s.sPc) else out)
    else (cStep s, out)) (initial g, "pending")

def answerWith (g : Guards) (sched : List Bool) : Output :=
  let (s, startup) := replay g sched
  { left_running := !settled s
    resource := s.resource
    state := rowName s.row
    startup
    cleanup := if s.cPc == 4 then "completed" else "pending" }

def answerSched (sched : List Bool) : Output := answerWith {} sched

def schedEventsOf (startup : List String) (sched : List Bool) : List String :=
  (sched.foldl (fun (acc, ss, cs) pick =>
    if pick then (acc ++ ss.take 1, ss.drop 1, cs) else (acc ++ cs.take 1, ss, cs.drop 1))
    (([] : List String), startup, cleanupEvents)).1

def schedEvents (sched : List Bool) : List String := schedEventsOf startupEvents sched

/-- Reads an interleaving back: each actor's events, in order, exactly once. -/
def parse (startup : List String) (events : List String) : Except String (List Bool) := do
  let picks ← events.mapM fun e =>
    if startup.contains e then pure true
    else if cleanupEvents.contains e then pure false
    else throw s!"unknown event {e}"
  if schedEventsOf startup picks == events then pure picks
  else throw "events must list each actor's steps once, in order"

def answer (i : Input) : Except String Output := do
  let some (g, startup) := pathGuards i.path | throw s!"unknown path {i.path}"
  pure (answerWith g (← parse startup i.events))

def cases : List Input :=
  (schedules 5 4).map (fun sch => ⟨"runtime_start", schedEvents sch⟩) ++
  (schedules 3 4).map (fun sch => ⟨"visual_review", schedEventsOf visualReviewEvents sch⟩)

theorem fixture_answers_are_the_proofs :
    ((schedules 5 4).all fun sch =>
      let o := answerSched sch
      !o.left_running && o.cleanup == "completed" && o.startup != "pending" &&
        (o.state == "stopped" || o.state == "failed")) = true := by
  native_decide

/-- The visual-review cases are the model's `visual_review_start_leaves_nothing_running`
schedules with the two trailing no-op startup steps dropped, so they reach the same state. -/
theorem visual_review_cases_are_the_model :
    ((schedules 3 4).all fun sch =>
      runSched vrGuards sch == runSched { visualReview := true } (sch ++ [true, true])) = true := by
  native_decide

theorem visual_review_answers_are_the_proofs :
    ((schedules 3 4).all fun sch =>
      let o := answerWith vrGuards sch
      !o.left_running && o.cleanup == "completed" && o.startup != "pending" &&
        (o.state == "stopped" || o.state == "failed")) = true := by
  native_decide

#guard cases.length == 126 + 35
#guard cases.all fun c => (answer c).toOption.isSome
-- The startup finishes first; the cleanup then stops its resource.
#guard answerSched [true, true, true, true, true, false, false, false, false] ==
  { left_running := false, resource := false, state := "stopped", startup := "finished", cleanup := "completed" }
-- The Job turns terminal between the startup's checks: the recheck stops the resource.
#guard (answerSched [true, true, true, false, true, false, false, false, true]).startup == "failed"
-- The cleanup's operation is active when the startup begins: it is refused.
#guard (answerSched [false, false, true, true, true, true, true, false, false]).startup == "refused"
-- The cleanup runs between the visual-review provider start and mark_running!:
-- the startup stops its resource and fails; the session stays stopped.
#guard answerWith vrGuards [true, true, false, false, false, false, true] ==
  { left_running := false, resource := false, state := "stopped", startup := "failed", cleanup := "completed" }
-- The cleanup reads the Job's sessions before the visual-review start creates
-- one: it never touches it, and mark_running! leaves it failed.
#guard answerWith vrGuards [false, false, true, true, true, false, false] ==
  { left_running := false, resource := false, state := "failed", startup := "failed", cleanup := "completed" }
-- mark_running! before the Job turns terminal: the cleanup stops the resource.
#guard (answerWith vrGuards [true, true, true, false, false, false, false]).startup == "finished"

def model : Model := Model.ofPartial "runtime_job_cleanup" .fixture answer cases

end RuntimeJobCleanupOracle

/-- The models of this module. -/
def backfillPModels : List Model := [RuntimeJobCleanupOracle.model]

#guard backfillPModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome

end Oracle
end SyrusModel
