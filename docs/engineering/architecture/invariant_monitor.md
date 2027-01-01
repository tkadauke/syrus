# Invariant monitor

The invariant monitor codifies the operator's periodic failure sweep. Each
invariant is a small check over persisted state that must hold at every
moment; a violation names its subject and carries the evidence needed to act.

## API

`app/services/invariants.rb` is the entry point:

```ruby
report = Invariants.evaluate(now: Time.current)                        # every invariant
report = Invariants.evaluate(now: now, only: %w[retry_storms])        # a subset
report = Invariants.evaluate(now: now, scope: Invariants::Scope.for_jobs(job_ids))
report = Invariants.evaluate(now: now, options: { "retry_storms" => { max_failures: 3 } })

report.ok?           # no violations and no invariant raised
report.violations    # [Invariants::Violation]
report.errors        # results whose invariant raised; the others still ran

Invariants::FailedBlockers.call(now: now, min_age: 30.minutes)         # one check
```

Invariants are pure: they read the database, compare times against the `now:`
they are given, and never write. That is what lets the same objects serve
three callers:

- `InvariantMonitorJob` (recurring, every 15 minutes) evaluates the whole
  instance and hands the report to `Invariants::Recorder`, the only writer. The
  recorder keeps one open `InvariantViolation` row per fingerprint, refreshes
  it while the violation persists, and resolves it the first clean evaluation
  that no longer reports it. An invariant that raised resolves nothing.
- `GET /api/v1/admin/invariants` evaluates live (`?only=`, `?job_id=`,
  `?include_resolved=true`) and annotates each violation with the recorded
  episode's `first_detected_at` and `detection_count`.
- The work-engine simulator asserts them after every tick of every scenario
  (`WorkEngine::Simulation::InvariantAssertions`), with `Scope.for_jobs`
  limiting evaluation to the scenario's Jobs. Duration thresholds are zeroed
  there and replaced by persistence in ticks, since a simulated tick takes no
  wall-clock time; scenarios that model a violating state declare it under
  `invariants: expected:`. The simulator's fuzz mode
  (`bin/simulator --fuzz`) uses the same assertions as its main oracle. See
  `spec/fixtures/work_engine_simulations/README.md`.

Open episodes also raise the admin `invariant_violations` system alert
(severity `warn`, banner only); its dismissal key is the set of open
fingerprints, so a dismissed banner returns when that set changes.

A `Violation` has a `fingerprint` (`invariant:SubjectType:id[:discriminator]`,
bounded to 200 characters), a `severity` (`critical` or `warning`), a
translated `message` built from `message_params`
(`services.invariants.<key>.violation`), structured `details`, `affected_ids`,
and `since`, when the violating condition began.

## Invariants

| Key | Holds when | Defaults |
|---|---|---|
| `landing_progress` | An approved or landing Job has a queued/running Run, an active WorkUnit (directly or through its Epic), a waiting WorkIntent, or a named landing-queue reason (blocker, Jobs ahead, manual pause, or a requested-changes / unapplied-feedback hold, which keeps the Job out of the queue so it never gets a persisted reason), or, approved, waits for a landing lane another landing holds. | `threshold: 2h` since the last Run, Workflow, or WorkUnit update. |
| `approval_backing` | Every approved or landing Job carries a recorded approval (`approved_at` and `approved_via`). Withdrawing an approval moves the Job to implemented; a Job without one cannot pass `LandingApprovalGate`, and a landing already running for it fails "PR is not approved". Critical; detection only. | none |
| `slot_holders` | Rebase-cap units have a queued/running workflow, an unpaused Job, and no pause request; no terminal unit holds an active lock; landing lane locks are not held by units blocked on an operator-cleared reason or by runnable units whose workflow ended. | `grace: 15m` |
| `retry_storms` | No Job fails the same step kind with the same fingerprint (problem code, error class, and error message with numbers, hex ids, and workspace and agent-home paths masked; the classification only when no error was recorded, since the classifier can label one error differently per run) more than `max_failures` times in `window`. Critical when the classification says retryable. An external outage (every failure an `AutoRetryAttempt::OUTAGE_CLASSIFICATIONS` one) retried on its backoff is not a storm unless it fails more than `outage_max_failures` times in the window or identical failures still arrive `outage_horizon` after an earlier one. | `max_failures: 5`, `window: 1h`, `outage_max_failures: 30`, `outage_horizon: 2h` |
| `provider_outages` | No agent provider stays unable to run agent steps. Per provider, the agentic Runs that failed since its most recent agentic success (usage and rate limits excluded) are a violation when there are `max_consecutive_failures` of them spanning at least `min_duration`, or when `max_start_failures` of them are `agent_start_failed` (the agent process never started). Unlike the provider circuit breaker it needs no spread across unrelated Jobs, so a provider only one Job uses is still caught. Critical; detection only. | `window: 30d`, `max_consecutive_failures: 5`, `min_duration: 1h`, `max_start_failures: 2` |
| `failed_blockers` | No failed Job is the stack parent or a declared dependency of a Job still waiting (backlog through approved). The violation lists the blocked Jobs and Epics and the last failure's classification and retryable flag. | `min_age: 1h` |
| `abandoned_blockers` | No waiting Job depends on a blocker that finished without succeeding: a Job closed in a way its dependency's satisfaction mode treats as terminal-unsuccessful (a PR closed unmerged), or an Epic whose Jobs are all closed while it never became done. Detection only; it does not change what satisfies a dependency. | `min_age: 1h` |
| `zombie_workflows` | No queued/running Workflow is without a queued/running Step and Run while its WorkUnit is not blocked on a reason; no running Job lacks an active Workflow while its latest Workflow ended or stays blocked. | `threshold: 2h`, `blocked_threshold: 3d` |
| `paused_rebase_holds` | No operator-paused rebase or stack rebase (WorkUnit blocked on `manual_pause`) holds approved or landing Jobs of its stack. It no longer takes a rebase slot, but merge trains and job bundles for the stack refuse to race it (resumed, it would force-push member branches), so it holds them until an operator resumes or cancels it. Warning severity; detection only. | `min_age: 1h` |
| `wait_cycles` | No blocked WorkUnits wait on each other in a cycle through the workflows their blocked reason names (`blocking_workflow_id`, e.g. an epic-wide workflow and a patient rebase's publisher). Each unit in the cycle has a named reason, so every other invariant reads it as held. | `grace: 15m` |
| `unowned_chat_busy_flags` | A busy chat has a claimed turn or a queued or running turn job. The monitor measures age from the last message, falling back to the chat update time. Critical. | `grace: 15m` |
| `overdue_chat_wakeups` | A pending wakeup is within its grace period after `fire_at`. A scheduled retry does not restart the clock. Warning. | `grace: 30m` |

## Relationship to the reconciler

Several invariants overlap `WorkEngine::Reconciler` detectors on purpose. The
reconciler classifies issues and plans repairs; the monitor only asserts. When
a repair did not happen, or a state no detector recognizes persists, the
invariant keeps reporting it.

## Adding an invariant

Subclass `Invariants::Base`, declare `DEFAULTS`, implement `#violations`
reading only persisted state and comparing against `now`, honour `scope`
(`scope.restrict(relation, :job_id)`), register it in `Invariants.registry`,
and add `services.invariants.<key>.title` / `.violation` in English, German,
and Latin. Specs need a violating fixture and a non-violating one.
