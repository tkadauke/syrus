/-!
# Every path that reopens a finished Step (F197)

Four column writes move a Step from `cancelled` back to `queued`, bypassing
AASM (spec/architecture/terminal_reopen_writes_spec.rb keeps the list closed):

* `RunCompletionReconciler#revive_terminal_cleanup_step!` (`cleanupRace`)
* `RepairExecutor::ReviveCleanupCancelledStep` (`cleanupRepair`)
* `RepairExecutor::ReopenCancelledRetryUntilBarrier` (`barrierRepair`)
* `WorkUnits::DeferredPhaseResume#revive_cancelled_tail_after!` (`tailWalk`)

Each must re-establish what an active Step needs: the Step was cancelled (never
succeeded, failed or skipped), it has no Run whose outcome still counts, its
Workflow is live, and its grade loop was not superseded by a manual restart.
That last condition is F197: a restart supersedes the whole old loop but
leaves its cleanup-cancelled Steps cancelled, and every path but the barrier
repair's classifier ignored the supersession.

The barrier repair samples its Step after locking its lineage and checks
for Runs with a locking read. The dispatcher reuses that lineage through
the end of the fenced transaction. The guards below use those locked facts.

This file proves, over every combination of the inputs the four guards read:

1. `before_superseded_reopens`: before F197, three paths reopened a Step of a
   superseded loop, and the barrier repair did too when a restart committed
   after the classifier's read.
2. `after_safe`: after F197, every path reopens only a Step that satisfies
   `restores`, for every candidate whose Run facts are coherent.
3. `after_live`: the fix removes nothing else; each path still reopens the
   unsuperseded Step it was written for.
-/

namespace SyrusModel
namespace StepReopen

inductive StepState | queued | running | succeeded | failed | cancelled | skipped
  deriving DecidableEq, Repr

inductive WorkflowState | queued | running | succeeded | failed | cancelled | blocked
  deriving DecidableEq, Repr

/-- Why a cancelled Step was cancelled, as far as the guards can tell. -/
inductive Cause | cleanupThisWorkflow | cleanupOtherWorkflow | loopRestart | other
  deriving DecidableEq, Repr

/-- What the reopen guards read about a Step. -/
structure Candidate where
  state : StepState
  cause : Cause
  anyRun : Bool          -- `runs.exists?`
  liveOrSucceeded : Bool -- a queued, running or succeeded Run
  barrier : Bool         -- a retry-until barrier (loop_iteration fail policy)
  superseded : Bool      -- `superseded_retry_until_failure?`
  workflow : WorkflowState
  deriving DecidableEq, Repr


def live : WorkflowState → Bool
  | .queued | .running => true
  | _ => false

/-- What a reopened Step needs to be a valid active Step. -/
def restores (c : Candidate) : Bool :=
  c.state == .cancelled && !c.liveOrSucceeded && live c.workflow && !c.superseded

/-- The paths before F197. `cleanupRace` runs after the Workflow is reopened
through AASM, so it sees a running Workflow; its guard reads the cleanup
marker all four paths share (`Step#terminal_workflow_cleanup_cancelled?`) and
the absence of Runs. It used to read one cleanup reason instead, the
reconciler repair's, and so missed a Step another cleanup (workspace recovery's)
had cancelled; `cause` here is the marker. -/
def cleanupRaceBefore (c : Candidate) : Bool :=
  c.state == .cancelled && c.cause == .cleanupThisWorkflow && !c.anyRun && c.workflow == .running

def cleanupRepairBefore (c : Candidate) : Bool :=
  c.state == .cancelled && c.cause == .cleanupThisWorkflow && !c.liveOrSucceeded && c.workflow == .running

def barrierRepairBefore (c : Candidate) : Bool :=
  c.state == .cancelled && c.barrier && !c.anyRun && c.workflow == .running

def tailWalkBefore (c : Candidate) : Bool :=
  c.state == .cancelled && c.cause == .cleanupThisWorkflow && !c.anyRun && live c.workflow

def cleanupRaceAfter (c : Candidate) : Bool := cleanupRaceBefore c && !c.superseded
def cleanupRepairAfter (c : Candidate) : Bool := cleanupRepairBefore c && !c.superseded
def barrierRepairAfter (c : Candidate) : Bool := barrierRepairBefore c && !c.superseded
def tailWalkAfter (c : Candidate) : Bool := tailWalkBefore c && !c.superseded

def before : List (Candidate → Bool) := [cleanupRaceBefore, cleanupRepairBefore, barrierRepairBefore, tailWalkBefore]
def after : List (Candidate → Bool) := [cleanupRaceAfter, cleanupRepairAfter, barrierRepairAfter, tailWalkAfter]

/-- The production shape: the old loop's collector, cancelled by the failure's
cleanup with no Run, then superseded by the restart, under the reopened
Workflow. -/
def oldCollector : Candidate :=
  ⟨.cancelled, .cleanupThisWorkflow, false, false, true, true, .running⟩

theorem before_superseded_reopens : before.all (fun path => path oldCollector) = true := by decide

/-- A queued, running or succeeded Run is a Run: the guards that test
`anyRun` rely on it. -/
def coherent (c : Candidate) : Bool := !c.liveOrSucceeded || c.anyRun

/-- Every path after F197 reopens only a Step a valid active Step can come
from. The cleanup repair tolerates a failed or cancelled Run; `restores` asks
only about Runs whose outcome still counts. -/
theorem after_safe (c : Candidate) (hc : coherent c = true) :
    after.all (fun path => !path c || restores c) = true := by
  cases c with
  | mk s ca r l b sup w =>
    cases s <;> cases w <;> cases ca <;> cases r <;> cases l <;> cases b <;> cases sup <;>
      simp_all [coherent, after, restores, live, cleanupRaceAfter, cleanupRaceBefore, cleanupRepairAfter,
        cleanupRepairBefore, barrierRepairAfter, barrierRepairBefore, tailWalkAfter, tailWalkBefore]

def unsupersededCollector : Candidate := { oldCollector with superseded := false }

theorem after_live : after.all (fun path => path unsupersededCollector) = true := by decide

end StepReopen
end SyrusModel
