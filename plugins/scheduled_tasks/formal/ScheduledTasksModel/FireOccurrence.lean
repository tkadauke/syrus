/-!
# One scheduled-task occurrence fires at most one Job, and a failed fire is retried

`ScheduledTasks::Fire#call` claims the occurrence row for the fire window
(`create_or_find_by!` on the unique task/due-at pair), then, under the task's
row lock, `fire_claimed_occurrence`:

- returns `already_fired_window` if the occurrence is completed;
- unless this is a retry of the same delivery (`failed_attempt?`, matching the
  exact failed timestamp), returns `not_due` when the task is not due, and
  `already_fired_window` when `last_fired_at` falls in the window;
- otherwise fires the handler's Job (whose `scheduled_task_occurrence_id` is
  unique), stamps `last_fired_at` and completes the occurrence.

The lock's transaction covers the check, the Job and the completion, so the
model runs attempts one after another. A failure raises out of the lock
(nothing of the attempt is kept) and `FireDueTaskJob#record_failure` then
marks the occurrence failed; `Task#record_fire_failure!` stamps
`last_fired_at` only for a system schedule, whose catch-up policy owns its
retries. A `RecordNotUnique` raised past the lock converges on the Job that
already owns the occurrence (`converge_after_uniqueness_conflict`).

Proved:
- at most one Job per occurrence, for every sequence of attempts
  (`at_most_one_job`);
- an ordinary task's failed fire is fired again by the next poll in its
  window (`ordinary_failure_retried`); a system schedule's is not, by design
  (`system_failure_left_to_catch_up`);
- a uniqueness conflict completes the occurrence with the existing Job and
  creates none (`conflict_converges`).
-/

namespace ScheduledTasksModel
namespace FireOccurrence

structure S where
  /-- `occurrence.completed_at` is set. -/
  completed : Bool
  /-- `occurrence.failed_at` is set (to the last failed attempt's time). -/
  failed : Bool
  /-- `last_fired_at` falls in this occurrence's window. -/
  firedInWindow : Bool
  /-- Jobs whose `scheduled_task_occurrence_id` is this occurrence. -/
  jobs : Nat
  deriving DecidableEq, Repr

def init : S := ⟨false, false, false, 0⟩

inductive Op where
  /-- A poll's `FireDueTaskJob`; `ok` is whether the handler's Job is created
  without raising. `retry` is a re-run of a failed delivery with the same
  `now` (`failed_attempt?`). -/
  | attempt (ok retry : Bool)
  /-- A `RecordNotUnique` raised past the lock after another process's Job
  for this occurrence committed. -/
  | conflict
  deriving DecidableEq, Repr

/-- One attempt, for an ordinary (`system = false`) or system schedule. -/
def step (system : Bool) (s : S) : Op → S
  | .attempt ok retry =>
    if s.completed then s
    else if !(retry && s.failed) && s.firedInWindow then s
    else if ok then { s with jobs := s.jobs + 1, completed := true, failed := false, firedInWindow := true }
    else { s with failed := true, firedInWindow := s.firedInWindow || system }
  | .conflict =>
    -- The canonical Job exists (it raised the conflict); complete with it.
    if s.jobs ≥ 1 then { s with completed := true, firedInWindow := true } else s

def run (system : Bool) (s : S) : List Op → S
  | [] => s
  | o :: os => run system (step system s o) os

/-- Invariant: a Job exists exactly when the occurrence is completed, and
there is at most one. -/
def Inv (s : S) : Prop := s.jobs ≤ 1 ∧ (s.completed = true ↔ s.jobs = 1)

theorem step_inv (system : Bool) (s : S) (o : Op) (h : Inv s) : Inv (step system s o) := by
  obtain ⟨h1, h2⟩ := h
  rcases s with ⟨c, f, w, j⟩
  cases o with
  | attempt ok retry =>
    cases c <;> cases f <;> cases w <;> cases ok <;> cases retry <;> cases system <;>
      simp_all [step, Inv] <;> omega
  | conflict =>
    by_cases hj : j ≥ 1 <;> simp_all [step, Inv] <;> omega

theorem run_inv (system : Bool) (s : S) (ops : List Op) (h : Inv s) : Inv (run system s ops) := by
  induction ops generalizing s with
  | nil => exact h
  | cons o os ih => exact ih _ (step_inv system s o h)

theorem init_inv : Inv init := by simp [Inv, init]

/-- At most one Job per occurrence, whatever runs in whatever order. -/
theorem at_most_one_job (system : Bool) (ops : List Op) : (run system init ops).jobs ≤ 1 :=
  (run_inv system init ops init_inv).1

/-- An ordinary task's failed fire leaves the window due, so the next poll
fires it. -/
theorem ordinary_failure_retried :
    (run false init [.attempt false false, .attempt true false]).jobs = 1 := by decide

/-- A system schedule stamps the failed attempt; the minute poller leaves the
window alone, and its catch-up policy decides (Coworkers'
`SystemSchedules.target_dates` re-runs failed dates). -/
theorem system_failure_left_to_catch_up :
    (run true init [.attempt false false, .attempt true false]).jobs = 0 := by decide

/-- A retry of the same failed delivery fires even after a system schedule
stamped the window. -/
theorem same_delivery_retry_fires :
    (run true init [.attempt false false, .attempt true true]).jobs = 1 := by decide

/-- A uniqueness conflict completes the occurrence with the Job that raised
it and creates none. -/
theorem conflict_converges (s : S) (h : s.jobs = 1) :
    (step false s .conflict).completed = true ∧ (step false s .conflict).jobs = 1 := by
  simp [step, h]

end FireOccurrence
end ScheduledTasksModel
