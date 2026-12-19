import ScheduledTasksModel.FireOccurrence
import ScheduledTasksModel.CatchUpWindow
import SyrusModel.Oracle.Protocol

/-!
# The scheduled_tasks decisions as oracle models (formal/ORACLE.md)

Served by `scheduled_tasks_oracle` (`ScheduledTasksModel.Oracle`). Each
model's answer is the model's own definition; `formal/regenerate-fixtures`
writes `plugins/scheduled_tasks/formal/fixtures/<name>.json`, which the specs
under `plugins/scheduled_tasks/spec/formal/` compare with the Ruby.
-/

namespace ScheduledTasksModel
namespace Conformance

open Lean SyrusModel.Oracle
open FireOccurrence
open CatchUpWindow

/-! ## `scheduled_task_fire_occurrence`: `ScheduledTasks::FireDueTaskJob#perform` -/

structure AttemptInput where
  /-- The handler creates its Job without raising. -/
  ok : Bool
  /-- A re-run of the last failed delivery, with its exact `now`. -/
  «retry» : Bool
  deriving ToJson, FromJson

structure FireOccurrenceInput where
  /-- A system schedule (`system_key` set). -/
  system : Bool
  /-- The polls' deliveries for one occurrence, in order. -/
  attempts : List AttemptInput
  deriving ToJson, FromJson

structure FireOccurrenceOutput where
  completed : Bool
  failed : Bool
  fired_in_window : Bool
  jobs : Nat
  deriving ToJson, FromJson

def fireOccurrenceAnswer (i : FireOccurrenceInput) : FireOccurrenceOutput :=
  let s := run i.system init (i.attempts.map fun a => .attempt a.ok a.retry)
  { completed := s.completed, failed := s.failed, fired_in_window := s.firedInWindow, jobs := s.jobs }

def attemptChoices : List AttemptInput :=
  [⟨true, false⟩, ⟨false, false⟩, ⟨true, true⟩, ⟨false, true⟩]

/-- Every sequence of `n` attempts. -/
def sequences : Nat → List (List AttemptInput)
  | 0 => [[]]
  | n + 1 => (sequences n).flatMap fun rest => attemptChoices.map (· :: rest)

/-- Every sequence of up to three attempts, for an ordinary and a system
schedule: 2 × (1 + 4 + 16 + 64) = 170 cases. -/
def fireOccurrence : Model :=
  Model.ofFn "scheduled_task_fire_occurrence" .fixture fireOccurrenceAnswer
    ([false, true].flatMap fun system =>
      (List.range 4).flatMap fun n => (sequences n).map fun attempts => ⟨system, attempts⟩)

/-! ## `scheduled_task_catch_up_window`: pure local-date partition -/

structure CatchUpInput where
  first : Nat
  yesterday : Nat
  limit : Nat
  deriving ToJson, FromJson

structure CatchUpOutput where
  targets : List Nat
  skipped : List Nat
  deriving ToJson, FromJson

def catchUpAnswer (i : CatchUpInput) : CatchUpOutput :=
  let answer := partition i.first i.yesterday i.limit
  { targets := answer.targets, skipped := answer.skipped }

/-- Exhaustive over first and yesterday in 0...9 and positive limits 1...4:
400 cases, including empty, partial, exact and overflowing windows. -/
def catchUpWindow : Model :=
  Model.ofFn "scheduled_task_catch_up_window" .fixture catchUpAnswer
    ((List.range 10).flatMap fun first =>
      (List.range 10).flatMap fun yesterday =>
        (List.range 4).map fun offset => ⟨first, yesterday, offset + 1⟩)

/-- The scheduled_tasks models, in fixture order. -/
def models : List Model := [fireOccurrence, catchUpWindow]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard fireOccurrence.fixtureInputs.length == 170
#guard catchUpWindow.fixtureInputs.length == 400
-- The model's own theorems, read back through the answer.
#guard (fireOccurrenceAnswer ⟨false, [⟨false, false⟩, ⟨true, false⟩]⟩).jobs == 1
#guard (fireOccurrenceAnswer ⟨true, [⟨false, false⟩, ⟨true, false⟩]⟩).jobs == 0
#guard (fireOccurrenceAnswer ⟨true, [⟨false, false⟩, ⟨true, true⟩]⟩).jobs == 1
-- `at_most_one_job` over every committed case.
#guard ([false, true].flatMap fun system => (List.range 4).flatMap fun n => (sequences n).map fun a =>
  fireOccurrenceAnswer ⟨system, a⟩).all fun o => o.jobs ≤ 1 && (o.completed == (o.jobs == 1))

end Conformance
end ScheduledTasksModel
