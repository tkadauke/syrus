# Work-Engine Reconciler

`WorkEngine::Reconciler` is the unified work-state consistency classifier and
repair planner. Diagnostic calls are read-only by default: they snapshot evidence
and return structured issue records plus repair plans. The recurring repair path
invokes the same reconciler with repair execution enabled, and it executes only
plans marked `auto_executable`.

Recurring/global reconcile jobs are concurrency-limited by scope. Only one
global reconcile runs at a time, and duplicate global requests are discarded
while one is already pending or executing. Scoped reconciles for a specific Job,
Workflow, or Run use a separate key for that record scope.

`WorkEngine::Reconciler.request(...)` enqueues `WorkEngine::ReconcileJob`,
which is the only place that normally acquires that SolidQueue concurrency
guard. Admin/operator call sites that need an inline `Result` to report back
immediately (e.g. the "reap stale runs now" admin action, `JobStateRepair::Auto`,
and the `cancel_stale_work` pending action's post-cancellation reconcile) must
call `WorkEngine::Reconciler.call_locked!(...)` instead of `.call(...)` directly
— it acquires the exact same SolidQueue semaphore key as `ReconcileJob` for the
given scope before running inline, and returns `nil` without evaluating
anything if a concurrent reconcile already holds that lock. A bare `.call(...)`
skips this guard entirely and should only be used by code that is already
running inside `ReconcileJob` or a test that doesn't need the concurrency
guarantee.

## Result shape

`WorkEngine::Reconciler.call(source:, job_id: nil, workflow_id: nil, run_id: nil,
execute_repairs: false)` returns a `WorkEngine::Reconciler::Result` with:

- `source` and `captured_at`
- `snapshot` containing scoped Job, Workflow, Step, Run, SolidQueue,
  SpawnedProcess, worker heartbeat, workspace, main-health, and rate-limit
  evidence
- `issues`, an array of structured issue records
- `repair_plans`, an array of side-effect-free plans
- `repair_executions`, an array of applied/skipped/failed executor results when
  `execute_repairs: true`

Each issue record includes:

- `kind`
- `severity` (`info`, `warning`, `error`, or `critical`)
- `evidence`
- `affected_ids` (`job_ids`, `workflow_ids`, `step_ids`, `run_ids`,
  `solid_queue_job_ids`, `spawned_process_ids`)
- `safe_to_auto_repair`
- `recommended_repair_action`
- `retry_after`
- `check_after`
- `explanation`

Each repair plan includes:

- `issue_kind`
- `action`
- `auto_executable`
- `target_type` and `target_id`
- `affected_ids`
- `execution_steps`, naming the service/model calls a later executor may make
- `preconditions`
- `retry_after`
- `check_after`
- `reason`

Each repair execution includes:

- `action`
- `target_type` and `target_id`
- `status` (`applied`, `skipped`, or `failed`)
- `message`

Operator repair tools run the same read-only eligibility check before a
confirmation card is created and again while confirming it. Eligibility names
the operation, target state, blockers, affected record IDs, and expected
mutation counts. A request with no applicable mutations is a visible no-op or
is rejected; it is never reported as an applied repair.

`cancel_stale_work` is only for queued/running Runs and Workflows that can
transition to cancelled. `reconcile_job_state` is only for diagnosed
Job/Workflow state drift. If a terminal Workflow is instead held by an active
lock-owning WorkUnit, `retire_terminal_work_unit` is the narrow repair: it
requires no queued/running Runs, retires the WorkUnit, releases its locks, and
preserves the Job, PR, terminal Workflow, and audit history. Its dry-run mode
returns the same eligibility facts without creating a confirmation.

CI repair reruns also preflight their requested Job lock. When another WorkUnit
owns it, the response identifies that WorkUnit and the guarded cleanup action.

## Classified issue families

The classifier currently emits these families:

- `queued_run_without_queue_claim`
- `queued_run_solid_queue_failed_execution`
- `queued_run_stale_queue_claim`
- `queued_run_host_admission_deferral_budget_exhausted` — detects a queued Run
  pinned to workflow storage after repeated host-admission deferrals for
  critical local worker pressure; the automatic repair deletes the stale
  queue rows, clears workflow worker affinity, and re-enqueues the Run through
  the general queue so another worker can re-prepare the workspace
- `queued_run_in_healthy_reenqueue_loop` — detects a queued Run whose own
  timestamp is old and unchanged while its Workflow keeps being restamped and
  a fresh, otherwise-healthy RunJob is present; the automatic repair deletes
  the current queue row, clears workflow worker affinity, and re-enqueues the
  Run through the general queue rather than repeating the same pinned placement
- `queued_grader_collect_cached_failure`
- `runs_paused`
- `running_run_without_live_worker_evidence`
- `queued_workflow_without_first_run`
- `running_workflow_without_active_descendants`
- `queued_job_after_cancelled_start_block`
- `job_workflow_state_drift`
- `job_without_active_workflow`
- `unambiguous_job_state_drift`
- `completed_infrastructure_job` — closes a completed `main_grader`,
  `agent_insight`, or preflight-passed `main_branch_repair` Job left open
  (e.g. stuck at `implemented`) despite its anchor Workflow having already
  finished; these paths never open a PR or need operator review
- `dependency_stack_start_block`
- `stale_dependency_start_block`
- `main_health_start_block`
- `resource_admission_start_block` — waits for future resource/admission
  rechecks and automatically resumes a running Workflow when an already-paused
  phase has passed its recorded recheck time
- `main_branch_broken`
- `resource_congestion`
- `rate_limit`
- `workspace_missing`
- `resumable_agent_session_present`
- `resumable_agent_session_missing`
- `retryable_run_failure`
- `repeated_failure_circuit_open` — pauses automatic retry/rebuild when the
  same failed-Run exception fingerprint recurs on the same app revision for
  the configured streak threshold; logs the open circuit and leaves the
  fingerprint details in reconciler evidence for operator review.
  `WorkEngine::RepeatedFailureCircuit::THRESHOLD` must stay **above**
  `AutoRetryAttempt::MAX_ATTEMPTS`, because the circuit is for failures that
  survive retrying. When the two were equal, the circuit opened on the very
  failure that would have scheduled the final retry: the last attempt became
  unreachable, the budget never recorded exhaustion, and the reconciler
  re-detected the same failure every tick while re-skipping a repair that
  could never apply. The threshold is now derived from the budget so the two
  cannot collide again.
- `nonretryable_semantic_git_failure` — not reported for a failed check in
  a retry_until loop while the running Workflow still has a later,
  unfinished iteration (or an expanded loop failure branch) that consumes
  the failure; the loop, not an operator, owns it
- `cleanup_blocked_by_active_descendants`
- `active_work_unit_terminal_workflow_locks` — reports active lock ownership
  left behind after a Workflow became terminal
- `workflow_workspace_prune_risk`
- `branch_diverged_pr_open` — the latest failed Workflow's `pr_open` step
  found the remote PR branch had moved; plans `retry_workflow` from the
  current PR branch
- `stale_branch_diverged_workflow` — an older failed Workflow's recorded
  branch divergence is now stale because the current PR branch already
  matches the protected remote SHA; plans `discard_superseded_branch_output`

`safe_to_auto_repair` only describes whether the repair planner may choose an
automatic action. The classifier and planner are side-effect free; mutations are
centralized in `WorkEngine::RepairExecutor`.

## Repair planning policy

`WorkEngine::RepairPlanner` maps each issue to the narrowest safe action using
the issue evidence, `Step::Kind` repair semantics, workflow trigger kind,
`RunFailureClassifier` output, retry budgets, workspace/session availability,
and external health.

Planner examples:

- A queued Run with no SolidQueue claim returns `reenqueue_run` for the same
  Run.
- A queued Run whose SolidQueue execution failed also returns `reenqueue_run`;
  the persisted Run remains the source of truth.
- A queued Run left on a dead worker/storage-affinity queue is automatically
  re-enqueued after the queued-Run grace period. Immediately before mutation,
  the executor confirms that the same execution is still ready and its exact
  queue still has no live consumer; otherwise the repair is skipped. A valid
  repair deletes the stale queue row, clears Workflow affinity, and routes the
  same Run again through normal capability-aware dispatch.
- A stale queued Run with an existing queue claim returns
  `diagnose_queue_starvation`; it does not duplicate work.
- A queued Run in a healthy re-enqueue loop returns `reenqueue_run`, but the
  executor first clears workflow worker affinity and deletes the current queue
  row. The repair is intentionally different from "enqueue it again on the
  same placement": the signal is that the queue is already doing that without
  the Run ever starting.
- A queued Run is never planned for `reenqueue_run` while its Workflow has a
  pending (unperformed, unskipped) `AutoRetryAttempt` — that attempt already
  owns recovery for the Workflow, so racing it with a second repair path is
  what turns a single grader failure into a run storm.
- A queued `grader_collect` Run that already lost a queue claim (dead resume
  queue or a failed SolidQueue execution — not the "never had a claim" case)
  returns `operator_review_cached_grader_failure` instead of `reenqueue_run`
  when `GraderConclusionCache` already has a failed aggregate conclusion for
  the Workflow's current head SHA and grader fingerprint: the outcome is
  already known, so re-enqueueing would just replay it. A Run that never had
  a queue claim at all still gets one legitimate `reenqueue_run`, since it
  has to execute once to progress the retry-until loop deterministically.
- Paused Run queues return `wait_for_queue_resume`, preserving the operator's
  pause instead of creating duplicate queue pressure.
- A running Workflow whose previous Step succeeded but whose queued successor
  has no Run returns `resume_queued_step`; the executor calls
  `StepDispatcher.resume_deferred_phase`, so manual pause, provider availability,
  and phase-admission gates are rechecked before the missing Run is created.
  Unless the same pass also reported `workspace_missing` for that Workflow:
  the resumed Run needs the workspace immediately, so the plan becomes
  `wait_for_workspace_to_return` and nothing is enqueued. This is the
  narrower `workspace_missing` classification, not "can this process see the
  directory" -- a workspace on another live worker is normal and still
  resumes. A power cut that took three compute nodes down showed why it
  matters: the automatic resume fired every ~30 seconds for four hours at a
  machine that was switched off, re-enqueueing a Run that bailed instantly
  each time, while the `workspace_missing` issue raised beside it waited for
  an operator. The condition cleared by itself when the nodes came back and
  the Run started normally, which is what a waiting plan expects.
- A stale running Run first plans to mark the Run as `worker_died`, then
  prefers `ResumeWorkflowEnqueuer` when an agent session exists, otherwise
  `RetryFailedStepEnqueuer` when the workflow workspace exists, otherwise a
  fresh retry workflow only when the usual workflow retry gate is safe. The
  normal stale-heartbeat deadline remains `Run::STALE_HEARTBEAT_THRESHOLD`
  for ambiguous cases with active worker evidence.
- A `worker_died` failure can be independently noticed by more than one issue
  classifier for the exact same still-failed Run — for example a missing
  resumable session and the `worker_died` failure classification both
  proposing the same `retry_failed_step` repair, one immediate and one backed
  off. `auto_retry_blocker_for`'s "retry already pending" check only stops the
  second detector's plan while the first `AutoRetryAttempt` is still pending;
  once `AutoRetryJob` marks it performed, a later reconciler pass over the
  same Run could otherwise schedule a second attempt on top of it before
  replacement work is visible. `schedule_auto_retry!` dedups `worker_died`
  unconditionally instead: once any unskipped `AutoRetryAttempt` exists for a
  given `(run, retry_kind)` pair, no further attempt is scheduled for it,
  regardless of `scheduled_at` or `performed_at`. This is what keeps a
  pressured host's `visual_diff` (or any other) worker_died Run from
  accumulating duplicate retry attempts across repeated reconciler passes; see
  [Multi-worker architecture](multi-worker.md) for the related per-host `visual_diff` preview admission
  guard.
- When a `worker_died` failure has a critical `run_resource_summary`
  host-pressure level, `RunFailureClassifier` records
  `worker_died_under_resource_pressure` instead of retryable `worker_died`.
  That classification is non-retryable so Syrus does not spend automatic
  repair iterations on a run that likely died because its worker host was
  already under critical CPU, memory, disk, or IO pressure.
  **Unless a rolling deploy was in flight.** A deploy does both halves of this
  at once — it drains workers with SIGTERM, killing whatever they were running,
  and it spikes CPU and IO across every node while images pull and pods start
  and die. So the run dies *because* of the deploy, and the deploy's own load is
  what makes the host read "critical", turning a retryable worker death into a
  permanent one. It is self-reinforcing: the heavier the rollout, the more runs
  it kills and the more of them it marks unretryable. The classifier detects a
  rollout as two distinct worker `InstanceVersion` versions with pods starting
  within `DEPLOY_ROLLOVER_WINDOW` (10 minutes) of the failure — steady state
  only ever has one — and falls back to plain retryable `worker_died`. Erring
  toward retryable is the safe direction: a retry is bounded by the attempt
  budget, where a wrong "not retryable" strands the Job for good.
- A detached running Run can become repairable sooner: if the Run is older than
  the normal orphan grace, has no active SolidQueue RunJob (or only a
  `ProcessPrunedError` failed execution), has no live `SpawnedProcess`, and has
  not heartbeated for `DETACHED_WORKER_EVIDENCE_GRACE`, the same worker-died
  repair planner is allowed without waiting for the 30-minute stale-heartbeat
  backstop. Before that grace elapses, the issue remains wait-only and reports
  `check_after` as `last_heartbeat_at + DETACHED_WORKER_EVIDENCE_GRACE`.
- Global rate-limit issues return wait-only `schedule_retry_after_rate_limit`
  plans with `retry_after` from the provider circuit or GitHub reset
  time/backoff. Concrete failed Runs classified as `rate_limited` or
  `provider_usage_limit` return automatic `schedule_retry_after_rate_limit`
  plans that create a delayed `AutoRetryAttempt`. Provider usage limits prefer
  Codex structured usage reset windows, then provider reset text parsed from
  the failure time, then the conservative provider-circuit backoff. When the
  delayed `AutoRetryJob` fires, it re-checks provider availability and
  reschedules the same attempt if the circuit still reports a future
  `retry_after`; it does not consume the attempt as skipped.
- Deterministic idempotent step failures, as declared by `Step::Kind`, may plan
  an in-place failed-step retry when the workspace and retry budget allow it.
- **The rung cursor is the loop's only termination condition.** Each failure
  climbs a `RepairLadder`: a declared, ordered list of rungs, one table entry
  per Problem code (`RepairLadder::TABLE`; a code without an entry climbs
  `RepairLadder::DEFAULT`). A persisted `RepairLadderCursor`, one row per
  (job, provider, Problem code), says how many rungs are used. Creating an
  `AutoRetryAttempt` -- by any retry path -- advances it, so a planner that
  keeps proposing retries runs out of automatic rungs
  (`RepairLadder.automatic_limit_for`: 20 for `worker_died`, 8 for the outage
  codes, 3 otherwise). The scope is the Problem, not the classification text of
  one attempt, so a changed classification cannot restart the ladder.
  The last rung of every ladder is break glass, and automatic rungs precede
  operator rungs; `RepairLadder.new` refuses a ladder that is not shaped so.
  A skip settles with a structured `skip_disposition`, written where the skip
  happens and never read back from the reason's text: `charged` (the default)
  keeps the rung used; `wait` -- a condition outside the Job's control that is
  expected to clear (the Job went terminal, the source workflow or step was
  superseded or recovered, the default provider changed, the branch was
  rewritten, a classification changed) -- gives the rung back. **A wait is
  bounded**: a cursor grants `RepairLadder::MAX_WAITS` of them, after which a
  wait charges like any skip. That bound replaces the old text-matched
  exemption list, where a permanent reason mistaken for a transient one was
  unbounded recursion -- the attempt skipped, the budget not advanced, the
  planner planning another, immediately. Production hit this twice, through
  `"source workflow was already superseded"` (~50 runs, 8,000-9,300 attempts
  each over eight days in August) and through `"failure classification
  changed"`, which `AutoRetryJob` wrote whenever a fresh classification was
  non-retryable whether or not it had changed (~460,000 attempts at two per
  second). Non-retryable skips are `charged`, and that path does not clear the
  backoff or re-request reconciliation -- both of which belong to a genuine
  *transition*, not a permanent verdict. The model is
  `formal/SyrusModel/RepairLadder.lean`.
- **A WAIT on a typed probe holds the one attempt, in time.** A failure whose
  cause lies outside the Job (`Probes::FOR_PROBLEM`: the package network,
  GitHub, the database; chosen from the Problem code, never from text) waits on
  its probe (`Probes::Result`: passed, failed or unavailable, with a code and
  evidence) before `AutoRetryJob` runs the attempt. `ProbeWait.decide` returns
  `release` (probe passed), `hold` (still failing, reschedule at the probe's
  own retry time, never later than the deadline) or `expire`
  (`RepairLadder::WAIT_CAP` after the first look, recorded on the attempt as
  `probe_wait` and `probe_wait_started_at`). No attempt is created or skipped
  and the rung cursor never moves (`ProbeWait.lean`
  `wait_never_advances_ladder`, `wait_ends_on_probe_change`,
  `wait_ends_within_cap`). The provider probes exist for the ladder rungs of the
  later children; the provider-circuit wait is unchanged.
- **A landing start refusal parks the Workflow.** Failed dependency, stack or
  Job not ready, no capable worker before the first Run, and a main-health
  release for a repair all go through `StepDispatcher.park_landing_start!` (or
  release the repository landing slot, for the repair): the landing stays
  queued with its start block, the WorkUnit gives back the slot (PrestartSlot)
  and a phase-admission recheck is scheduled. Nothing fails the Workflow, so
  nothing spends a retry budget. A landing already under way that cannot place
  a step still fails and is held (`fail_in_flight_landing_workflow!`), because
  parking it mid-landing would surrender the slot (`LandingSlot.lean`).
- **Repository configuration issues hold the main-grader schedule.**
  `RepositoryConfigIssue` records a base branch missing on the remote (opened
  when a Workflow fails with the declared `base_branch_missing` Problem for the
  repository's base branch) or a `.syrus.yml` that does not parse (opened and
  cleared by `RepoDefaultBranchSyrusYml`). `RepositoryConfigIssue.hold_schedule?`
  re-asks the issue's probe at most every five minutes and clears the issue when
  it passes; the main-branch-health plugin's poll and grader jobs return early
  while any issue stays open. The repository detail payload lists them as
  `config_issues`.
- **The in-place rerun and the ladder share one identical-failure budget.**
  `StepDispatcher#retry_step_after_infrastructure_failure!` reruns a
  retryable Step in place, and the ladder then starts fresh Workflows;
  budgeted separately they multiplied, so a deterministic timeout failed
  `(INFRASTRUCTURE_STEP_RETRY_LIMIT + 1) * (MAX_ATTEMPTS + 1)` = 12 times.
  `Runs::RepeatedFailure` keys both on (Job, step kind,
  `Runs::FailureFingerprint`) -- the fingerprint the `retry_storms`
  invariant groups by. The in-place rerun stops as soon as a rerun fails
  exactly like the Run before it (the next remediation is a fresh Workflow),
  and neither loop retries once the Job has failed that step that way
  `MAX_IDENTICAL_FAILURES` (4) times since its latest reopen; the planner then
  names the hold `operator_review_retry_budget_exhausted` with
  `identical_failures` in its preconditions. Lost or unprovisioned workers,
  rate and usage limits, and workspace-recovery failures are exempt: their
  retry already changes the conditions and has its own budget. So are
  external outages (`AutoRetryAttempt::OUTAGE_CLASSIFICATIONS`:
  `github_api_transient`, `provider_transient`, `prepare_network_transient`,
  `storage_unavailable`), which repeat identically by nature; they skip the
  repeated-failure circuit too and are retried on `OUTAGE_BACKOFFS` (5m,
  10m, then 20m) while the outage is younger than `OUTAGE_RETRY_HORIZON`
  (90 minutes), with `MAX_OUTAGE_ATTEMPTS` only as a backstop.
  `formal/SyrusModel/RetryTermination.lean` (`identical_retries_bound`) and
  `CascadeReplay.lean` (`repeated_never_reruns`) model it.
- The repeated-failure circuit is a second backstop for deterministic
  infrastructure/application crashes that keep rebuilding work but cannot be
  fixed by trying again. For each failed Run with a `RunDiagnostic`,
  `WorkEngine::RepeatedFailureCircuit` fingerprints the failure from the
  captured app revision (`GIT_SHA`), exception class, exception message, and
  first stack frames. When the latest failed workflow attempt for a Job has
  three failed attempts in a row with the same fingerprint and app revision,
  the reconciler emits `repeated_failure_circuit_open` instead of the ordinary
  retryable or nonretryable failure issue. The planner maps that issue to
  `operator_review_repeated_failure_circuit`, an operator-only plan: no
  `AutoRetryAttempt` is created, and rebuild-style remediations such as
  `rebuild_merge_train` are suppressed. A new deploy naturally resets the
  streak because the revision is part of the fingerprint; a different
  exception, message, or top stack frame also starts a new streak.

  The circuit logs the open condition and returns the latest fingerprint, app
  revision, streak count, threshold, error class/message, top stack frames, and
  current Job/Workflow/Step/Run identifiers in reconciler evidence. Operators
  should inspect that evidence and only retry manually after the underlying
  condition has changed or they deliberately decide the evidence was a false
  positive.
- Git publication, landing, and semantic failures return operator-review plans
  unless an existing safe rebuild path is declared, such as merge-train rebuild.
- `branch_diverged_pr_open` is never planned while the same Workflow already
  has a `branch_divergence_recovery_pending` artifact — a force-push (or other)
  recovery is already in flight for that exact divergence, so a competing
  `retry_workflow` would only race the branch it is about to settle. The
  pending marker clears on completion (success or failure), so a genuinely
  failed recovery attempt still leaves `retry_workflow` free to run on the next
  pass. `BranchDivergenceRecovery` is the single idempotency key for this
  path: every mutating action (force-push, discard, adopt-current-head)
  refuses to replay once `branch_divergence_recovery` is already recorded for
  the Workflow, and a successful recovery skips (as a `wait`)
  any pending `retry_workflow`
  `AutoRetryAttempt` for the same Job and cancels any queued (not yet started)
  retry Workflow the earlier planning pass already spawned — covering both the
  plain `retry` WorkUnit kind and its `RunCheckpointResume`-first sibling
  `checkpoint_resume` (`WorkDefinitions.retry_workflow_attempt_kinds`), via
  the shared `WorkUnits::WorkflowCancellation.cancel_queued_retry_workflows_for_job!`.
- Main-health, dependency, stack, and capacity blocks return waiting plans, not
  failed retries. If a queued Workflow still has
  `stack_dependencies_not_ready` persisted but the current dependency resolver
  returns no unsatisfied dependencies, the reconciler emits
  `stale_dependency_start_block` with an automatic
  `clear_stale_start_block_and_start_workflow` repair. Admission/resource
  start blocks whose retry timestamp is missing or already elapsed are treated
  as due for recheck, so the reconciler re-drives the start gate instead of
  reporting an indefinite wait. Deliberate indefinite holds, such as manual
  pauses, remain wait-only until the operator clears them.
- If a Job is queued after its latest Workflow was cancelled before creating
  a first Run, and that Workflow still records an active start block such as
  broken main health, an unresolved dependency/stack wait, an urgent-job hold,
  or an Epic-wide workflow lock, the reconciler emits
  `queued_job_after_cancelled_start_block` with a wait-only
  `wait_for_cancelled_start_block_to_clear` plan. The generic cancelled
  Workflow retry and requested WorkIntent relaunch paths both suppress new
  Workflow materialization until the current blocker clears, avoiding
  per-minute recreate/cancel storms from the global stale-run sweep.
- Terminal Workflows with stale queued/running descendants plan
  `cancel_terminal_workflow_active_descendants`, which cancels those child
  Steps/Runs without changing the terminal Workflow outcome. This handles old
  failed/cancelled Workflows whose downstream queued tail would otherwise stay
  visible forever. Cleanup blockers that still have other live descendant
  evidence remain operator-review plans.

## Stuck visibility and explanations

Admin stuck surfaces are reconciler-backed. The dedicated stuck list, token
admin stuck API, `admin_stuck_jobs`, and `explain_stuck_job` all expose the
same issue kinds, evidence, repair plans, and derived attention state. The
admin overview is intentionally read-only against the latest cached stuck
snapshot refreshed by the global reconciler or by opening the dedicated stuck
list; it must not run a global reconciliation inline because that path can be
too expensive for the dashboard and the `admin_overview` chat tool.

The React admin overview and dedicated stuck list paginate visible stuck items
in 50-item pages. The `admin_stuck_jobs` chat tool also defaults to 50 items,
accepts `page` and `per` (capped at 100), and returns page totals plus
next/previous availability. The `/api/v1/app/admin/stuck` and `/api/v1/admin/stuck`
payloads accept `page` and return live `pagination` metadata with the total
count; the overview embeds the first page from the cached snapshot plus
`stuck_pagination` so the health tile can show the last known total without
rendering every row or blocking on reconciliation.

The dedicated Stuck page uses the shared admin data-table shell. It exposes a
short operator description, a chip-based `FilterBar`, a column selector, and
sortable headers. The app API returns `filter_schema`, `filter`, and `filters`
metadata for severity, attention status, issue kind, Job ID, Workflow ID, and
Run ID; these filters are applied to the cached snapshot before pagination.
Sorts are explicit via `sort` / `direction` (`severity`, `status`, `kind`,
`detail`, `context`, or `age`). With no explicit sort, the cached reconciler
order is preserved so the page keeps the same priority ordering the stuck
classifier produced.

The Admin -> Work Units page (`/admin/work_units`) is the operator diagnostic
surface for desired work (`WorkIntent`) and runtime attempts (`WorkUnit`). It
uses the same shared table panel conventions as the other operations pages:
chip filters, top summary/pagination/column selector, sortable headers, the
table body, and bottom pagination. Its app payload returns `filter_schema`,
`filter`, `filters`, and `pagination`; filterable fields include intent/unit
state and kind, scope type, repository ID, Job ID, and Workflow ID. Sorts are
explicit via `sort` / `direction` (`requested`, `kind`, `state`, `scope`, or
`repository`). Because unit filters join through `work_units` and
`work_unit_members`, the payload counts distinct WorkIntent IDs so one intent
with several matching units does not duplicate the total or break pagination.

The admin Reconciler Events page (`/admin/reconciler_activity`) is the
operator activity log for what the reconciler did and why. Read-only inspections
used by admin stuck surfaces do not create activity rows. Repairing reconciler
runs record `run_started`, detailed issue/plan/execution rows for applied or
failed repair executions, and a `run_finished` or `run_failed` summary. Skipped
executions are usually aggregated in the summary counts instead of expanded
every minute, so recurring passes do not flood the log with unchanged
operator-review/waiting items. The exception is a skipped execution for an
issue the classifier marked `safe_to_auto_repair` with an auto-executable plan:
that is expanded as warning activity, with the `issue_kind` attached to the
`repair_executed` row, because "safe but not applied" needs operator-visible
attention on the next repairing tick. The app API endpoint is
`/api/v1/app/admin/reconciler_activity`; the token admin API endpoint is
`/api/v1/admin/reconciler_activity`. Both are paginated newest-first and accept
`event_type`, `job_id`, `workflow_id`, and `run_id` filters.
The `work_engine_reconciler_activity` registry policy keeps the activity table bounded to the
last 7 days.

- `auto_repairable` when the plan is safe for automatic execution
- `waiting` when the plan is blocked by queue capacity, dependency or stack
  readiness, main-branch health, provider rate limits, or queue-claim
  diagnosis
- `operator_action_required` for semantic failures, unsafe state drift, missing
  workspaces, and other non-idempotent cases
- `repaired` when a repair execution result reports an applied action

The stuck copy distinguishes stale queue claims, queue starvation/capacity
pressure, dependency blocks, unsuccessful closed dependencies, main-health
blocks, retryable failed steps, and semantic/operator-needed failures from the
reconciler issue and repair-plan pair.

`stuck_main_branch_repair_job` is the operator-visible safety net for a broken
main branch whose automatic repair Job exists but has not reached active
runtime work. It fires when the repository is still broken and the blocking
main-branch repair Job has remained in `needs_triage`, `triaging`, or `queued`
past `MainHealthChangedService::STUCK_REPAIR_ALERT_AFTER`. The repair plan is
operator-only (`operator_review_main_branch_repair`): inspect the Job, retry or
force-fail it, and let `MainHealthChangedService` create a replacement if main
is still broken. Admin system alerts link to `/admin/stuck?refresh=1` for this
condition so the dedicated stuck page refreshes its reconciler snapshot before
displaying the evidence.

## Repair execution

`WorkEngine::ReconcileJob` calls the reconciler with `execute_repairs: true`.
The executor:

- skips every plan that is not marked `auto_executable`
- re-checks local preconditions immediately before mutating
- appends system `JobLog` audit entries before and after each action when a Run
  is available
- records direct state transitions with `StateTransition.with_source("reconciler")`
- schedules retry, resume, failed-step, and workflow recovery through
  `AutoRetryAttempt` and `AutoRetryJob` instead of bypassing the retry ledger

`schedule_auto_retry!` (the shared entry point behind every `retry_workflow`,
`failed_step`, and `resume_failed_step` action, including the
`mark_worker_died_and_*` family) also enforces a shared idempotency key scoped
to the specific failed Run: once any retry_kind has an unskipped
`AutoRetryAttempt` for that Run — pending or already performed — no other
retry_kind may schedule a second one for it. This closes the gap the
workflow-wide "pending" check alone leaves open: once an earlier attempt for
the same Run flips from pending to performed, that check no longer blocks a
later repair pass from concluding "nothing pending" and scheduling a second,
overlapping retry for a failure that already has one in flight (worker-died
reconciliation used to be able to apply `mark_worker_died_and_resume_failed_step`
and then, a pass later, independently apply the plain `resume_failed_step`
repair for the same Run). The key is scoped to the Run rather than the Job or
Workflow, so unrelated sibling Runs — e.g. other `grader_fanout` Steps still
running in the same Workflow — are never blocked by another Run's retry.

The outer `ReconcileJob`/`call_locked!` concurrency guard (above) is the
primary defense against two reconcile passes double-applying the same repair.
A handful of the highest-traffic `WorkEngine::RepairExecutor::Policies`
classes additionally take a row lock and re-check their preconditions
immediately before mutating, mirroring the pattern `schedule_auto_retry!` has
always used for `AutoRetryAttempt` creation: `ReenqueueRun`, `StartWorkflow`,
and `CancelWorkflowForClosedJob` each wrap their final state check and mutation
in `record.with_lock { record.reload; ... }`. Most other Policies classes still
do a bare check-then-act without a row lock, relying on the outer guard plus
their own idempotent preconditions.

Current automatic repairs include re-enqueueing queued Runs with no queue claim,
or queued Runs whose pinned host-admission deferral budget has been exhausted,
starting queued Workflows whose first Step has no Run when readiness gates pass,
resuming queued successor Steps that missed the post-success handoff,
clearing stale dependency start blocks whose dependency resolution is now
satisfied,
marking dead running Runs as `worker_died` and scheduling the planned retry path,
retrying or resuming safe failed Runs, finishing running Workflows whose
descendants are terminal, closing completed main-grader Jobs, and applying
unambiguous Job state drift transitions through the legacy state plan.
