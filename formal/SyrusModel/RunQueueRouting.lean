/-!
# Run queue routing excludes dead and draining consumers

This is the pure decision at the center of `RunQueueResolver`. A `Worker` is a
snapshot observation: heartbeat liveness, drain state, advertised queues and
capability satisfaction have already been read. `resolve` first tries a live
compatible affinity queue and otherwise tries the selected capability queue.
For a repair with only a recorded host, the host dispatch queue supplies
the affinity observation when no legacy resume queue is live.

The domain is capability-constrained work, for which Ruby performs a live
capability check. Default Linux work on the shared queue and environment-smoke
failures are outside the model. The database snapshot is treated atomically;
processes changing state while the separate queries run are not modeled.
The theorems quantify over lists of any length and therefore cover every input
and ordering of workers in that snapshot.
-/

namespace SyrusModel
namespace RunQueueRouting

inductive Queue | base | resume
  deriving DecidableEq, Repr

inductive Route | base | resume | blocked
  deriving DecidableEq, Repr

structure Worker where
  live : Bool
  draining : Bool
  baseQueue : Bool
  resumeQueue : Bool
  capable : Bool
  deriving DecidableEq, Repr

def serves (queue : Queue) (worker : Worker) : Bool :=
  match queue with
  | .base => worker.baseQueue
  | .resume => worker.resumeQueue

/-- `InstanceVersion.worker_queue_live?`: a fresh, non-draining process
advertises the queue. -/
def queueLive (queue : Queue) (worker : Worker) : Bool :=
  worker.live && !worker.draining && serves queue worker

/-- `RunQueueResolver#worker_eligible?`, after environment and version checks
that are outside this model. -/
def eligible (queue : Queue) (worker : Worker) : Bool :=
  queueLive queue worker && worker.capable

def anyQueueLive (workers : List Worker) (queue : Queue) : Bool :=
  workers.any (queueLive queue)

def anyEligible (workers : List Worker) (queue : Queue) : Bool :=
  workers.any (eligible queue)

/-- `Candidate#resume_worker_queue`: affinity is usable only while its queue
has a live non-draining consumer. -/
def resumeWorkerQueue (requested : Bool) (workers : List Worker) : Bool :=
  requested && anyQueueLive workers .resume

/-- `resolve`, `compatible_resume_queue` and `blocked_reason_for` for explicit
capability requirements. -/
def resolve (requested : Bool) (workers : List Worker) : Route :=
  -- `anyEligible` implies `resumeWorkerQueue`; spelling the combined branch
  -- this way removes that redundant observation from the pure decision.
  if requested && anyEligible workers .resume then .resume
  else if anyEligible workers .base then .base
  else .blocked

/-- Routing to either queue witnesses a live, capable, non-draining consumer. -/
theorem routed_only_to_eligible (requested : Bool) (workers : List Worker) :
    (resolve requested workers = .resume → anyEligible workers .resume = true) ∧
    (resolve requested workers = .base → anyEligible workers .base = true) := by
  simp [resolve]
  split <;> simp_all
  split <;> simp_all

/-- Blocking is exact: neither affinity nor the base queue has a live capable
consumer. An eligible affinity consumer matters only when affinity is requested. -/
theorem blocked_iff_no_live_capable (requested : Bool) (workers : List Worker) :
    resolve requested workers = .blocked ↔
      (!(requested && anyEligible workers .resume) && !anyEligible workers .base) = true := by
  cases requested <;>
    cases hr : anyEligible workers .resume <;>
    cases hb : anyEligible workers .base <;>
    simp [resolve, hr, hb]

/-- Grader rerun candidates use immutable checkouts without affinity.
    Each row projects the shared inventory to one target, with its own queue,
    capabilities and applicable prepare gaps. As for single routing, version
    skew and blocking drains (by host or storage) exclude a worker. The gap
    query observes unexpired, uncleared gaps for this repository, excluding
    restarts, later passing probes and unrelated targets. A read error supplies
    no gaps, as for a single candidate. These facts and missing process feeds
    are observation inputs because this decision only consumes eligibility.
    Diagnostics and caching do not feed the decision. The result concerns
    explicit requirements only, with no claim of capacity reservation. -/
def allPlaceable (targets : List (List Worker)) : Bool :=
  targets.all fun workers => resolve false workers != .blocked

theorem batch_requires_eligible_worker (targets : List (List Worker)) :
    allPlaceable targets = true ↔ ∀ workers ∈ targets, anyEligible workers .base = true := by
  simp only [allPlaceable, List.all_eq_true]
  apply forall_congr'
  intro workers
  cases h : anyEligible workers .base <;> simp [resolve, h]

/-- The pre-fix legacy payload admitted a draining heartbeat as eligible. -/
def legacyEligibleBefore (queue : Queue) (worker : Worker) : Bool :=
  worker.live && serves queue worker && worker.capable

theorem before_legacy_payload_routes_draining :
    legacyEligibleBefore .resume ⟨true, true, false, true, true⟩ = true := by decide

end RunQueueRouting
end SyrusModel
