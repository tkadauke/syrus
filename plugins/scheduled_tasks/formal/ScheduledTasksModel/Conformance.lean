import ScheduledTasksModel.FireOccurrence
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

/-- The scheduled_tasks models, in fixture order. -/
def models : List Model := [fireOccurrence]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard fireOccurrence.fixtureInputs.length == 170
-- The model's own theorems, read back through the answer.
#guard (fireOccurrenceAnswer ⟨false, [⟨false, false⟩, ⟨true, false⟩]⟩).jobs == 1
#guard (fireOccurrenceAnswer ⟨true, [⟨false, false⟩, ⟨true, false⟩]⟩).jobs == 0
#guard (fireOccurrenceAnswer ⟨true, [⟨false, false⟩, ⟨true, true⟩]⟩).jobs == 1
-- `at_most_one_job` over every committed case.
#guard ([false, true].flatMap fun system => (List.range 4).flatMap fun n => (sequences n).map fun a =>
  fireOccurrenceAnswer ⟨system, a⟩).all fun o => o.jobs ≤ 1 && (o.completed == (o.jobs == 1))

end Conformance
end ScheduledTasksModel
