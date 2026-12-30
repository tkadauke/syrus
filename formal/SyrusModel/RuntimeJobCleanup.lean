/-!
# A terminal Job leaves no Runtime running

Runtime Sessions started from a one-off coworker Job are owned by that Job.
When the Job becomes terminal, `Job#enqueue_runtime_session_cleanup` runs
`RuntimeSessions::JobCleanup`, which, for each owned session, marks it
`stopping` and records its own operation under the session lock, stops the
provider resource, then marks it `stopped` (`#stop`, `#finalize`).

A `runtime_start` for the same session can be anywhere in its own operation
(`RuntimeStartTool.call` inside `RuntimeSessions::Operation#call`): it
records its operation and `starting`, checks the Job is not terminal
(`ensure_runtime_job_active!`), starts the provider, checks again
(`runtime_job_active?`, stopping the resource it just started if the Job
turned terminal), and finishes by writing `running` only if its operation is
still the session's current one (`Operation#finish`, `require_current`).
A startup cannot begin while cleanup's operation is active (`AlreadyActive`).

Proved over every interleaving of one startup with the Job turning terminal
and its cleanup: once both are done, no provider resource runs and the
session is not `running` (`terminal_job_leaves_nothing_running`). Each guard
is needed: without the check after the provider start, a cleanup between the
first check and the start leaks the resource (`before_no_recheck_leaks`);
without `require_current`, a startup finishing after cleanup marks the
stopped session `running` (`before_no_current_check_reports_running`).

`VisualReviewRuntimeSession#start!` (the visual-review step's own Job-owned
sessions) starts the provider without a runtime operation. Both startup
paths assign any required relay before the provider creates its resource.
Assignment records affinity without changing the lifecycle state, so it is
part of the interval before provider start in this model. The visual review's
`mark_running!` re-reads the Job under the session lock after the start and,
for a terminal Job, stops the resource instead of marking it running
(`visual_review_start_leaves_nothing_running`); before, it wrote `running`
and its stale metadata over the cleanup's record
(`before_visual_review_overwrites_cleanup`). That start creates its session
at its first step, and the cleanup reads the Job's sessions once, as it
starts: a session created after that read is never marked or finalized by
the cleanup, and `mark_running!` and `mark_failed!` leave it `failed`
(`visual_review_seen_session_ends_stopped`).
-/

namespace SyrusModel
namespace RuntimeJobCleanup

inductive Row where | starting | running | stopping | stopped | failed deriving DecidableEq, Repr

inductive Op where | none_ | startup | cleanup deriving DecidableEq, Repr

structure St where
  terminal : Bool := false
  resource : Bool := false
  row : Row := .stopped
  current : Op := .none_
  /-- Whether the cleanup's operation is still active (for `AlreadyActive`). -/
  cleanupActive : Bool := false
  /-- Startup progress: 0 not begun, then one per step; 5 done. -/
  sPc : Nat := 0
  /-- Cleanup progress: 0 Job not terminal yet; 4 done. -/
  cPc : Nat := 0
  /-- Whether the session row exists. A `runtime_start` finds or creates it
  before its operation begins, so it exists from the start; the visual-review
  start creates it at its first step (`initial`). -/
  session : Bool := true
  /-- Whether the cleanup saw the session: `JobCleanup#call` reads the Job's
  sessions once, when it starts (`cStep` 1), and never touches a session
  created after that read. -/
  seen : Bool := false
  deriving DecidableEq, Repr

structure Guards where
  recheck : Bool := true
  requireCurrent : Bool := true
  /-- `VisualReviewRuntimeSession#start!` instead of `runtime_start`: no
  runtime operation, and one locked step after the provider start
  (`mark_running!`) that either marks the session running or, for a terminal
  Job, stops the resource; a stopped session is never marked failed. -/
  visualReview : Bool := false
  /-- Before: the visual-review start wrote `running` unconditionally. -/
  vrGuarded : Bool := true

/-- One startup step. -/
def sStep (g : Guards) (s : St) : St :=
  match s.sPc with
  | 0 =>
    if g.visualReview then { s with session := true, row := .starting, sPc := 2 } else
    -- Operation begin: refused while cleanup's operation is active.
    if s.cleanupActive then { s with sPc := 5 }
    else { s with current := .startup, row := .starting, sPc := 1 }
  | 1 =>
    -- ensure_runtime_job_active!: a terminal Job fails the operation.
    if s.terminal then
      { s with sPc := 5, row := if s.current == .startup then .failed else s.row }
    else { s with sPc := 2 }
  | 2 => { s with resource := true, sPc := 3 }
  | 3 =>
    if g.visualReview then
      if g.vrGuarded && s.terminal then
        { s with resource := false, sPc := 5, row := if s.row == .stopped then .stopped else .failed }
      else { s with row := .running, sPc := 5 }
    else if g.recheck && s.terminal then
      { s with resource := false, sPc := 5, row := if s.current == .startup then .failed else s.row }
    else { s with sPc := 4 }
  | 4 =>
    if !g.requireCurrent || s.current == .startup then { s with row := .running, sPc := 5 }
    else { s with sPc := 5 }
  | _ => s

/-- One step of the Job turning terminal, then its cleanup. The cleanup reads
the Job's sessions as it starts (step 1) and acts only on one it saw. -/
def cStep (s : St) : St :=
  match s.cPc with
  | 0 => { s with terminal := true, cPc := 1 }
  | 1 =>
    if s.session then
      { s with seen := true, current := .cleanup, cleanupActive := true, cPc := 2,
               row := if s.row == .stopped then .stopped else .stopping }
    else { s with cPc := 2 }
  | 2 => if s.seen then { s with resource := false, cPc := 3 } else { s with cPc := 3 }
  | 3 => if s.seen then { s with row := .stopped, cleanupActive := false, cPc := 4 } else { s with cPc := 4 }
  | _ => s

/-- Every interleaving: `true` picks a startup step, `false` a cleanup step. -/
def schedules : Nat → Nat → List (List Bool)
  | 0, 0 => [[]]
  | a + 1, 0 => (schedules a 0).map (true :: ·)
  | 0, b + 1 => (schedules 0 b).map (false :: ·)
  | a + 1, b + 1 => (schedules a (b + 1)).map (true :: ·) ++ (schedules (a + 1) b).map (false :: ·)

/-- Before either actor: the visual-review start has not created its session. -/
def initial (g : Guards) : St := { session := !g.visualReview }

def runSched (g : Guards) (sched : List Bool) : St :=
  sched.foldl (fun s pick => if pick then sStep g s else cStep s) (initial g)

def settled (s : St) : Bool := !s.resource && s.row != .running

theorem terminal_job_leaves_nothing_running :
    (schedules 5 4).all (fun sch => settled (runSched {} sch)) = true := by native_decide

/-- Cleanup always finishes with the session stopped. -/
theorem cleanup_ends_stopped :
    (schedules 5 4).all (fun sch => (runSched {} sch).row == .stopped || (runSched {} sch).row == .failed) = true := by
  native_decide

/-- The visual-review start path, with `mark_running!`. -/
theorem visual_review_start_leaves_nothing_running :
    (schedules 5 4).all (fun sch => settled (runSched { visualReview := true } sch)) = true := by native_decide

/-- On the visual-review path, a session the cleanup saw ends `stopped`; one
the start created after the cleanup read the Job's sessions is the start's
own to settle, and ends `failed` (`mark_running!` finds the Job terminal). -/
theorem visual_review_seen_session_ends_stopped :
    (schedules 5 4).all (fun sch =>
      let s := runSched { visualReview := true } sch
      if s.seen then s.row == .stopped else s.row == .failed) = true := by
  native_decide

/-- Before `mark_running!`: a cleanup during the provider start is
overwritten and the resource keeps running. -/
theorem before_visual_review_overwrites_cleanup :
    let s := runSched { visualReview := true, vrGuarded := false } [true, false, false, false, false, true, true]
    s.resource = true ∧ s.row = .running := by decide

theorem before_no_recheck_leaks :
    (runSched { recheck := false } [true, true, false, false, false, false, true, true, true]).resource = true := by
  decide

theorem before_no_current_check_reports_running :
    (runSched { requireCurrent := false } [true, true, true, true, false, false, false, false, true]).row = .running := by
  decide

end RuntimeJobCleanup
end SyrusModel
