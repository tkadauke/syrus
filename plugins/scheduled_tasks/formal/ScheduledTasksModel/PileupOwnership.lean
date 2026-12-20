/-!
# Scheduled-task pile-up policies act only on earlier PRs owned by the task

This models `Task#has_open_pr?`, `Task#open_pr_jobs`, the three
`PrPileupPolicies`, and `Fire#close_prior_open_prs` for an arbitrary Job.
A Job is owned by a fire only when both of its mutable task link and its
occurrence's task link name the firing task. Its occurrence must also precede
the occurrence now starting. Open-thread and PR predicates mirror the two Job
scopes used by Ruby.

`beforeCloses` is the former `task.jobs.open_threads.with_pr` selection. The
`before_adopted_job_closed` counterexample shows that changing only a Job's
task id could make replace close a PR whose occurrence belonged to another
task. `closes` adds the occurrence ownership and ordering checks now used by
Ruby.

Proved over every policy and every combination of Job/task/occurrence links:
- skip and pile close no PRs;
- replace closes a Job only when it is an open PR from an earlier occurrence
  of the same task (`closed_only_if_owned_prior_pr`);
- an unlinked, adopted, re-pointed, current, or future Job is never closed.
-/

namespace ScheduledTasksModel
namespace PileupOwnership

inductive Policy where
  | skip
  | pile
  | replace
  deriving DecidableEq, Repr

structure Job where
  taskMatches : Bool
  occurrenceTaskMatches : Bool
  occurrenceIsPrior : Bool
  openThread : Bool
  hasPr : Bool
  deriving DecidableEq, Repr

/-- Before: replace trusted only the Job's mutable task foreign key. -/
def beforeCloses (policy : Policy) (job : Job) : Bool :=
  policy == .replace && job.taskMatches && job.openThread && job.hasPr

/-- After: both ownership links must agree and the fire must be earlier. -/
def closes (policy : Policy) (job : Job) : Bool :=
  policy == .replace && job.taskMatches && job.occurrenceTaskMatches &&
    job.occurrenceIsPrior && job.openThread && job.hasPr

/-- Re-pointing another task's prior open-PR Job made the old selector close
it even though its occurrence still belonged to the other task. -/
theorem before_adopted_job_closed :
    beforeCloses .replace ⟨true, false, true, true, true⟩ = true := by decide

theorem closed_only_if_owned_prior_pr (policy : Policy) (job : Job)
    (h : closes policy job = true) :
    policy = .replace ∧ job.taskMatches = true ∧
      job.occurrenceTaskMatches = true ∧ job.occurrenceIsPrior = true ∧
      job.openThread = true ∧ job.hasPr = true := by
  cases policy <;> cases job <;> simp_all [closes]

theorem skip_closes_none (job : Job) : closes .skip job = false := by
  simp [closes]

theorem pile_closes_none (job : Job) : closes .pile job = false := by
  simp [closes]

theorem unowned_or_nonprior_never_closed (policy : Policy) (job : Job)
    (h : job.taskMatches = false ∨ job.occurrenceTaskMatches = false ∨
      job.occurrenceIsPrior = false) : closes policy job = false := by
  rcases h with h | h | h <;> simp [closes, h]

end PileupOwnership
end ScheduledTasksModel
