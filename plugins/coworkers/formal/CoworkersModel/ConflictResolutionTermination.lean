/-!
# Pending coworker workspace conflicts terminate

This models `ChatWorkspaceLifecycle#record_conflict!`,
`ChatWorkspaceLifecycle#resolve_pending_conflict!`,
`ChatWorkspaceLifecycle#expire_conflict!`, and the timeout job which invokes
expiration.  A state records the conflict status, its absolute deadline, the
current time, and whether at least one timeout job is scheduled.  Re-recording
a pending conflict preserves its original deadline and ensures another job is
scheduled.  An early job execution also schedules another job for that same
deadline.  `loseJob` models loss of every currently scheduled copy; fairness
therefore means that a job which remains scheduled eventually runs.

Proved here, over every natural-number time and every finite interleaving:
- before the fix, an early timeout consumed the only job and stranded a
  pending conflict (`before_early_timeout_strands_pending`);
- after the fix, early timeout execution and re-recording both leave a timeout
  scheduled (`early_timeout_reschedules`, `rerecord_replaces_lost_job`);
- whenever a scheduled timeout eventually runs at or after the preserved
  deadline, a pending conflict becomes failed (`pending_terminates_when_job_runs`);
- resolved and failed states are terminal under timeout execution
  (`timeout_preserves_terminal`).

No system can prove progress after all timeout jobs are permanently lost and
no later action occurs.  The liveness theorem explicitly assumes the queue's
usual fairness condition: a scheduled job eventually runs.
-/

namespace CoworkersModel
namespace ConflictResolutionTermination

inductive Status where
  | pending | resolved | failed
  deriving DecidableEq, Repr

structure S where
  status : Status
  now : Nat
  deadline : Nat
  scheduled : Bool
  deriving DecidableEq, Repr

/-- Recording a fresh conflict. -/
def recordFresh (now timeout : Nat) : S :=
  ⟨.pending, now, now + timeout, true⟩

/-- Recording the same conflict again while it is pending.  Ruby preserves
`expires_at`; the fix ensures a replacement timeout job exists. -/
def recordAgain (s : S) : S :=
  if s.status = .pending then { s with scheduled := true } else s

/-- A successful manual/agent resolution. -/
def resolve (s : S) : S :=
  if s.status = .pending then { s with status := .resolved, scheduled := false } else s

/-- `expire_conflict!` after the fix.  Running consumes one job; an early run
replaces it, while an on-time run fails the conflict. -/
def timeout (s : S) : S :=
  if s.status != .pending then s
  else if s.now < s.deadline then { s with scheduled := true }
  else { s with status := .failed, scheduled := false }

/-- The old early-return path consumed the job without replacing it. -/
def timeoutBefore (s : S) : S :=
  if s.status != .pending then s
  else if s.now < s.deadline then { s with scheduled := false }
  else { s with status := .failed, scheduled := false }

/-- The queue loses every scheduled copy. -/
def loseJob (s : S) : S := { s with scheduled := false }

/-- Move time, then execute a job which the fairness assumption says runs. -/
def runScheduledAt (s : S) (runTime : Nat) : S := timeout { s with now := runTime }

theorem before_early_timeout_strands_pending :
    let s := recordFresh 0 10
    (timeoutBefore s).status = .pending ∧ (timeoutBefore s).scheduled = false := by
  decide

theorem early_timeout_reschedules (s : S)
    (hp : s.status = .pending) (hearly : s.now < s.deadline) :
    (timeout s).status = .pending ∧ (timeout s).scheduled = true := by
  simp [timeout, hp, hearly]

theorem rerecord_preserves_deadline (s : S) :
    (recordAgain s).deadline = s.deadline := by
  simp only [recordAgain]
  split <;> rfl

theorem rerecord_replaces_lost_job (s : S) (hp : s.status = .pending) :
    (recordAgain (loseJob s)).scheduled = true := by
  simp [recordAgain, loseJob, hp]

/-- The liveness result: from any pending state, if a scheduled timeout is
eventually run no earlier than its deadline, it reaches a terminal state. -/
theorem pending_terminates_when_job_runs (s : S) (runTime : Nat)
    (hp : s.status = .pending) (_hs : s.scheduled = true) (hdue : s.deadline ≤ runTime) :
    (runScheduledAt s runTime).status = .failed := by
  simp [runScheduledAt, timeout, hp, Nat.not_lt.mpr hdue]

theorem timeout_preserves_terminal (s : S)
    (h : s.status = .resolved ∨ s.status = .failed) : timeout s = s := by
  rcases h with h | h <;> simp [timeout, h]

/-- Every action on a conflict, including a hypothetical deadline extension.
If an old job then runs early, `timeout` schedules a job for the new deadline. -/
inductive Op where
  | recordAgain | resolve | timeout | loseJob | extend (deadline : Nat) | advance (now : Nat)

def step (s : S) : Op → S
  | .recordAgain => recordAgain s
  | .resolve => resolve s
  | .timeout => timeout s
  | .loseJob => loseJob s
  | .extend deadline => { s with deadline }
  | .advance now => { s with now }

def run (s : S) : List Op → S
  | [] => s
  | op :: rest => run (step s op) rest

/-- After any finite interleaving of re-recording, resolution attempts, early
timeouts, job loss, deadline changes, and time advances, the liveness result
applies to every state which is still pending and has a scheduled job. -/
theorem pending_terminates_after_interleaving (s : S) (ops : List Op) (runTime : Nat)
    (hp : (run s ops).status = .pending) (_hs : (run s ops).scheduled = true)
    (hdue : (run s ops).deadline ≤ runTime) :
    (runScheduledAt (run s ops) runTime).status = .failed :=
  pending_terminates_when_job_runs (run s ops) runTime hp _hs hdue

end ConflictResolutionTermination
end CoworkersModel
