# Work Engine Simulation Scenarios

These YAML files seed deterministic database states for
`WorkEngine::Simulation::ScenarioRunner`. The simulator then drives the real
reconciler, retry enqueuer, WorkIntent/WorkUnit scheduling, and step dispatcher
while faking only the execution boundary.

Run one scenario:

```sh
bin/simulator spec/fixtures/work_engine_simulations/single_initial_success.yml
```

A result prints its last 20 events; set `SIMULATOR_FULL_LOG=1` to print all
of them.

Run the regression set:

```sh
bin/simulator
```

`bin/simulator` runs every YAML scenario in this directory in series and exits
non-zero when any scenario ends in an unexpected status, which makes it usable
as a grader. By default, `success` and declared-valid `waiting` outcomes pass.
Use `expected_status: stuck` only for diagnostic fixtures that deliberately
verify a stuck condition is detected.

Scenarios can set `max_ticks:` to bound how long that fixture runs. Prefer a
small value for intentional `stuck` diagnostics so the grader proves the
condition without burning the global default tick budget. The CLI
`--max-ticks` flag overrides per-scenario values.

Use these fixtures for incidents that can be represented as persisted state:
Jobs, Epics, WorkIntents, WorkUnits, Workflows, Steps, Runs, locks, and run
diagnostics. For production bugs, copy the smallest relevant shape into a new
YAML file, verify it reproduces the stuck state, fix the bug, then keep the
scenario as a regression.

Most scenarios ignore `workspace_missing` by default because synthetic runs do
not need real workflow directories. To make missing workspaces part of the
scenario, opt into all reconciler diagnostics:

```yaml
reconciler:
  ignored_issue_kinds: []
```

Scenarios that intentionally stop at a valid non-terminal boundary should
declare `wait_states`. This is how the suite represents production states such
as "the first job in an epic is implemented and waiting for operator approval"
or "a downstream epic is waiting for an upstream epic to land." Waiting is not
treated as stuck, but it is opt-in so accidental quiescence still fails the
scenario:

```yaml
success_states:
  first:
    - approved
wait_states:
  first:
    - implemented
```

Scenarios can also include condition-driven external events. Prefer these over
tick numbers so adding or removing workflow steps does not make the fixture
brittle. Useful events include an operator approving implemented Jobs, marking
an upstream Epic complete, GitHub checks changing state, main moving forward,
or a Job being closed externally:

```yaml
events:
  - name: approve once ready
    once: true
    when:
      job:
        id: feature
        state: implemented
    do:
      approve: feature
```

Failed-workflow scenarios can assert the current Job-page recovery answer. The
expectation pins the decision kind, recommended action, target step kind, and
whether the failure classification is declared eligible for automatic retry:

```yaml
expect:
  recovery:
    feature:
      decision_kind: measured_failure
      action: repair_with_guidance
      target_step_kind: prepare
      automatic: false
```

Use the `operator_recover` action to execute that recommendation through the
same failed-step retry, implementation retry, or replacement-Job restart
selected by the Job page. A restart adds the replacement to the simulator's
tracked Jobs so its new workflow also runs to the scenario's outcome:

```yaml
events:
  - name: recover the failed attempt
    when: { job: { id: feature, state: failed } }
    do: { operator_recover: feature }
```

Provider usage can be exhausted and refreshed mid-scenario to reproduce a
quota-outage pause and its automatic resume. `exhaust_provider_usage` records
exhausted usage evidence so the real availability gate, circuit breaker, and
reconciler react; `refresh_provider_usage` records available evidence; and
`wake_provider_admission` runs the real admission wakeup plus the deferred
phase resume the enqueued `WorkflowPhaseAdmissionJob` would run (there are no
queue workers in a simulation). All three take a provider name or
`{ provider: }` hash and default to `codex`:

```yaml
events:
  - name: exhaust codex usage once workflows are running
    once: true
    when:
      any:
        - workflow: { job: first, state: running }
    do:
      exhaust_provider_usage: codex
```

`set_provider_status` records any provider state (`{ provider:, status: }`)
and, with `remaining_percent:`, a usage-probe reading of the usage left, which
the low-usage pause and usage routing conditions read. A scenario's `user:`
block may set `provider_availability_pause_thresholds` and list
`provider_routing_rules` (user-scoped, in order, with the `trigger`,
`conditions`, and `action` the routing rules API takes), and
`expect.run_evidence` entries may filter by `agent_provider:` to pin which
provider a Step's Run went to.

Other external events: `merge_pr` runs the real closed-PR resolution with
the merged flag as the injected fact (`{ job:, merged: }`, default true);
`report_pr_feedback` ingests a fabricated review comment through the real
ingester and dispatches the `pr_comment` workflow when it qualifies
(`{ job:, body:, handle: }`); `report_ci_failure` dispatches the real
`CiFailure` workflow after establishing the safety preconditions the poller
verifies (`{ job:, failed_checks:, base_sha:, base_healthy: }`; pass
`base_healthy: false` to exercise the suppression instead);
`set_job_provider` switches a job's provider through the real setting change
(`{ job:, provider: }`); `break_main_branch` / `heal_main_branch` flip the
repo health columns the main-health gate reads; `resume_deferred_phase`
models a queued `WorkflowPhaseAdmissionJob` waking a workflow phase after a
WorkUnit gate passes (`{ job:, step: }`, with `step` optional). Failure outcomes can carry
a `failure_code` (`- status: failure` plus `failure_code:`), stamped like a
real step handler would stamp it so `Try` branches match. They can also
carry a `problem_code` (with `error_class`/`error_message`), recorded on the
Run's diagnostic as the Problem the real handler would have declared, so the
run classifiers decide retryability from it before reading any text. Pin the
declared answer with `expect.run_evidence` (`{ job:, step:, classification: }`):
the simulator fails every Run with `agent_outcome: error`, which is itself
retryable, so retry *behavior* alone does not prove which input decided it.
A `run_evidence` entry may also take `state:` and bound how many Runs match
with `count:`, `min_count:`, or `max_count:` -- how a scenario pins that a
retry policy stopped where it should, not merely that it ran.
Workflow event
conditions accept `start_blocked:` alongside `state:` to match on the
current start-block reason.

A Job can seed its Workflow history in order with `workflows:` (an earlier
failed attempt, then the current one). A seeded `auto_retry_attempts:` entry
answers the Job's latest Workflow, or the latest of `workflow_kind:`; give
`workflow_index:` (0 = the oldest) to make it answer an older one. A
simulated auto retry that is skipped prints its skipped reason in the event
log, so `events:` can pin *why* it was skipped.

Feature flags can be enabled for a scenario with a top-level `features:` map,
and repository columns can be set under `repository:`. For distributed-workflow
regressions, set both `features.distributed_workflow_dag: true` and
`repository.distributed_workflow_dag_enabled: true`; manually seeded steps then
receive the same `placement_policy` their `Step::Kind` would receive in a real
workflow unless the fixture overrides it.

Scenarios normally run the reconciler scoped to the seeded Jobs so stale local
test data cannot perturb a fixture. Epic-wide or ownership-crossing scenarios
that need a full-instance reconciler view can opt in explicitly:

```yaml
runner:
  global_reconcile: true
```

Steps are simulated, so a `grader_collect` normally passes whatever its
graders did. A scenario about whether a failed required grader may be
dismissed as inherited opts into the real rung-0 decision: with
`runner: { adjudicate_grader_collect: true }`, a collect with no scripted
outcome asks `Adjudicators::InheritedGraderFailure` about the failed required
graders of its iteration, passes when it dismisses them, and otherwise fails
with `grader_failure`. When every failed required grader's Run is classified
as infrastructure (a `timeout` among them), the collect instead fails as a
transient round the loop regrades without a repair -- unless the real
`GraderTimeoutEscalation` finds a timeout repeating on the same tree and
selection, which fails it as `grader_timeout_repeated` and earns a repair.

The simulated `grader_fanout` inserts no graders of its own. List them under
`runner: { fanout_graders: [ { name: tests, required: true } ] }` and every
fanout materializes those grader Steps for its iteration, so a grade loop's
later iterations have graders to run. A scripted grader outcome may carry
`grader_details` (`timed_out`, `target_fingerprints`, ...), stamped on the
grader Step as the real grader records them; the tree it graded is the head
of the Workflow's latest agentic Run, so a regrade sees the same tree and a
repair a new one. A failure outcome's `step_details` are merged into its
Step's details before the failure propagates.

With `repository.trust_clean_rebase_grade: true`, a successful
`merge_train_rebase` advances the train's base SHA (the outcome's
`new_base_sha`, or a simulated one) and runs the step's real carry-forward
decision against the Job's prior landing validation, so a carried grade skips
the following grade loop exactly as production would.

The same key lets a solo landing's `auto_merge` model a base that moved
after its grade: an outcome with `base_moved_to: <sha>` advances the Job's
validated base, rewrites the head, and runs the step's real carry-forward
decision. A carried grade merges in that step; a declined one fails it with
`landing_base_moved_regrade`, so the Workflow's Try branch runs the landing
grade loop before the next `auto_merge` (script one outcome per attempt).

Distributed runtime can be modeled with a top-level `runtime:` block. `workers`
round-robins active Runs across simulated hosts; `step_workers` pins a specific
step kind or named grader (`grader:rspec`) to a host; and
`worker_storage_keys` gives those hosts stable workflow-storage identities.
Mutable workflow steps that already have a `workflow.worker_storage_key`
are routed back to the host owning that storage key; immutable-source grader
steps may still run on any configured worker. This models the production
contract that post-grader repair/publication steps must not accidentally run
inside a distributed grader worker that lacks the mutable workflow workspace.

Scenarios that verify durable Git refs can declare exact, immutable resolutions
under `runtime.repository_revisions`. The simulation provider answers only
those refs and falls through for ordinary repository content reads:

```yaml
runtime:
  repository_revisions:
    main: base-sha
    refs/syrus/checkpoints/scenarios/example: checkpoint-sha
```

```yaml
runtime:
  workers:
    - worker-a
    - worker-b
  step_workers:
    grader:lint: worker-a
    grader:rspec: worker-b
  worker_storage_keys:
    worker-a: storage-a
    worker-b: storage-b
```

Workspace-loss scenarios can opt into explicit filesystem state and deterministic
reconstruction. `lose_storage` removes the owning workflow's simulated checkout,
records durable lifecycle evidence, and clears stale routing affinity. A
reconstructable workspace is recreated on the configured live storage and its
stranded Runs are requeued; an unreconstructable workspace exercises the real
automatic workflow-retry path:

```yaml
runtime:
  workspace:
    exists: true
    reconstructable: true
    recovered_worker: worker-b
    recovered_storage_key: storage-b
events:
  - when: { workflow: { job: feature, state: running } }
    do: { lose_storage: { job: feature } }
```

Use `expect.workspace_events`, `expect.workflow_artifacts`, and
`expect.run_evidence` to assert persisted lifecycle events, recovery
diagnostics, and failure classifications in addition to final queue state.

Use `lose_worker` to model a host disappearing while a Run is active. The event
stales the worker heartbeat, Solid Queue process heartbeat, spawned-process
heartbeat, and Run heartbeat; the simulator then leaves that Run alone so the
real reconciler can detect `running_run_without_live_worker_evidence` and drive
the worker-died recovery path:

```yaml
events:
  - name: lose lint worker
    when:
      run:
        job: feature
        step: grader
        name: lint
        state: running
    do:
      lose_worker:
        hostname: worker-a
```

Use `reroute_host_rejected_run` to exercise distributed grader admission from a
pressured worker through a hostname-targeted queue. The action creates fresh
worker health and queue evidence for the rejecting and target workers; setting
the same `worker_storage_key` for both specifically covers shared-RWX fleets:

```yaml
do:
  reroute_host_rejected_run:
    job: feature
    step: grader
    name: lint
    rejecting_hostname: worker-a
    target_hostname: worker-b
    worker_storage_key: shared-rwx
```

Manual workflows can use stable per-step keys for graph edges:

```yaml
steps:
  - key: fanout
    kind: grader_fanout
    state: succeeded
  - key: collect
    kind: grader_collect
    depends_on: [fanout]
```

For end-to-end orchestration scenarios, use `expect:` to describe the final
world state. This lets a scenario model "the operator approves once ready, then
the landing queue drains" without treating the intermediate approval wait as
the desired endpoint. `expect:` also accepts `events`, a list of required
substrings over the tick event log -- use it to pin that the middle of the
story happened, not just the final state. Without this, a pause-then-resume
scenario whose pause silently stops engaging still passes on the final state
alone. Use `absent_events` and `absent_active_steps` for negative assertions
such as "do not enqueue publication while a grader barrier is dirty":

```yaml
expect:
  jobs:
    feature:
      - closed
  queues:
    active_runs: empty
    active_work_units: empty
    landing: empty
  absent_active_steps:
    - merge_train_land
```

`merge_train_counts: { epic_key: n }` pins how many merge trains an Epic ever
had, for proving that a failed train was not relaunched.

Event conditions currently support `job`, `workflow`, `work_unit`, and `queue`,
plus `all`, `any`, and `not` composition. `queue: { landing_blocked_reasons:
{ job_key: reason_key } }` matches the landing-queue entry's blocked reason key,
like the expectation of the same name. Job references can use YAML fixture
keys; the loader translates them to database IDs after seeding.

Run fixtures can include a `solid_queue:` block when the exact queue evidence
matters to the reconciler. Use this for cases where a running or queued Run has
a claimed, ready, scheduled, or failed Solid Queue job:

```yaml
run:
  state: running
  started_at: "2000-01-01 00:00:00 UTC"
  solid_queue:
    queue_name: runs
    claimed: true
```

Mark a running Run `wedged: true` to model a thread hung inside a worker that
is otherwise alive: the simulator never drives that Run, so only the
reconciler can notice and recover it. Pair it with a claimed `solid_queue:`
block to keep the worker's queue claim and process heartbeat live.

Use `host_admission_deferral:` when the reconciler must see repeated
host-admission deferrals for the Run. The loader stamps the created Run,
Step, and Workflow ids into `workflow.artifacts["run_host_admission"]`:

```yaml
run:
  state: queued
  host_admission_deferral:
    reason: local_worker_pressure_critical
    deferral_count: 40
```

## Git topology and pull requests

By default git is faked away and every PR is cleanly mergeable. A scenario
with a top-level `git:` block instead gets a small deterministic model
(`WorkEngine::Simulation::GitWorld`) of the branch DAG and of GitHub's view
of each PR, so incidents that depend on mergeability, rebases, force-pushes,
or deleted branches can be expressed:

```yaml
git:
  delete_branch_on_merge: true   # default; merging deletes the head and
                                 # retargets PRs based on it (GitHub's behavior)
  merge_method: rebase           # default (PullRequestMerger's); also merge, squash
  commits:                       # label -> parents, paths touched, patch id
    base: {}
    parent_old: { parents: [ base ], paths: [ lib/parent.rb ] }
    child_1: { parents: [ parent_old ], paths: [ lib/child.rb ] }
    parent_new: { parents: [ base ], paths: [ lib/parent.rb ], patch: parent-edited }
  branches:
    main: base
    syrus/parent: parent_new
  checkouts:                     # a Job's local workspace (unpublished work)
    child: child_1
  pull_requests:                 # optional per-Job PR overrides
    parent: { base: main, checks: passing, unknown_reads: 0, state: open }
```

A commit is an abstract id with parent pointers, a *patch* id (defaults to
its label) and the *paths* it touches. Rebasing drops a commit whose patch
the target already holds (patch-equivalent) and conflicts when the target's
new commits touch one of its paths with a different patch. A PR's
`mergeable_state` is derived from that: `clean` (head contains the base tip,
checks pass), `blocked` (checks failing), `behind`, `dirty` (merging would
conflict), or `unknown` for `unknown_reads` reads. Every seeded Job with a
`pr_number` and a branch the model knows gets an open PR, based on its open
stack parent's branch or the default branch. `git:<label>` anywhere else in
the scenario (job columns, workflow `artifacts:`) is replaced by that
commit's id.

With a git world:

- `GithubClient.for` answers from the model and the real `PollMergeStateJob`
  runs for every poll the landing queue enqueues, and (standing in for
  `PollAllMergeStatesJob`) for every open Job with a PR whenever the git
  world or the Job's state changed since its last poll. Mergeability
  recording, `AutoMergeGate`, and every rebase dispatch guard run for real.
- Steps move branches: agentic implementation steps commit to the Job's
  checkout; `pr_open` runs the real `StackBaseFreshness` barrier over a
  simulated git checkout (with `Steps::PrOpen`'s failure mapping), pushes,
  and opens the PR; `auto_rebase` / `stack_auto_rebase` rebase onto the base
  the real `RebaseTarget` / `StackRebasePlan` recorded (a conflict falls
  through to the agent step, a missing branch fails like the fetch would);
  `agent_rebase` / `stack_agent_rebase` resolve conflicts; push steps
  publish; `auto_merge` and merge trains merge the PRs. `auto_merge` first
  asks the real `AutoMergeGate` whether the PR is still approved, and fails
  "PR is not approved" when it is not.
- A stacked Job's validation repair runs too. `git.post_rebase_validation:
  { graders: [ a, b ], fails: { a: 1 } }` makes pr_open's post-rebase
  validation fail (`a` fails once; graders after it are not run) and records
  what `Steps::PrOpen` records; `stack_base_agent_rebase` replays the work
  onto the live parent and checkpoints it; `grader_fanout` materializes the
  graders the real `StackBaseValidationRegrade` names (script them as
  `grader:<name>`). `git.lost_workspaces: [ { step: pr_open, occurrence: 2 } ]`
  starts that Step on a worker without the workspace: the branch is rebuilt
  from the published checkpoint at the newest mutation head the real
  `WorkflowWorkspaceRecovery.latest_mutation_head` names. Agentic commit
  steps and `stack_base_agent_rebase` publish checkpoints as the real steps
  do.
- PRs carry GitHub reviews, which `pr_reviews` returns to the poll and the
  gate.
- GitHub calls the model does not cover raise a `StandardError` and are
  named in the event log.

Events: `advance_branch: { branch:, paths:, label:, patch: }`;
`pr_becomes_dirty: job` (the PR's base gains a change overlapping it);
`pr_mergeability_unknown: { job:, reads: }`;
`rewrite_branch: { branch: | job:, onto:, patch_equivalent: true }`
(rebased and force-pushed; `patch_equivalent: false` also edits its
patches); `force_push_branch: { branch: | job:, to: <ref> }`;
`delete_branch: { branch: | job: }`;
`github_review: { job:, state: APPROVED | CHANGES_REQUESTED | DISMISSED, login:, association: MEMBER, bot: false }`
(a review of the PR's current head; `DISMISSED` dismisses that reviewer's
approving reviews). `advance_main`, `merge_pr`,
`set_pr_checks` and `rewrite_stack_parent` act on the model too. Conditions
accept `pull_request: { job:, state:, base:, mergeable_state: }`, and
`expect.git` asserts the final topology:

```yaml
expect:
  git:
    pull_requests:
      child: merged                  # or { state: open, base: main }
    branches:
      main: { contains_patches: [ child_1 ] }
      syrus/child: { descends_from: [ syrus/parent ], excludes: [ parent_old ] }
      syrus/parent: { exists: false }
```

## Invariant assertions

Every scenario asserts the invariant monitor (`app/services/invariants/`)
after every tick, scoped to the scenario's Jobs. Production thresholds are
wall-clock hours, which never elapse in a simulated tick, so the simulator
zeroes them and asserts persistence instead: a violation fails the scenario
(status `violated`) once the same fingerprint has held for its sustain
window of consecutive ticks (`landing_progress` 10, `approval_backing` 1, `slot_holders` 3,
`retry_storms` 1, `failed_blockers` 5, `abandoned_blockers` 5,
`zombie_workflows` 5, `wait_cycles` 3, `paused_rebase_holds` 3), or at once if it
is still present when the scenario ends quiescent (`waiting`, or `stuck`
because nothing changed). A scenario that deliberately models a violating
state declares it, with a reason:

```yaml
invariants:
  only: [zombie_workflows]           # default: every invariant
  except: [landing_progress]
  sustain: { failed_blockers: 20 }   # ticks
  options: { retry_storms: { max_failures: 8 } }
  expected:
    - invariant: failed_blockers
      job: parent                    # optional fixture key
      discriminator: zombie_workflow # optional prefix of the violation's discriminator
      required: true                 # fail if it never appears
      reason: the scenario models a failed dependency holding its dependent
```

Beside the registry, every scenario asserts `graded_train_landing`: a merge
train that rebased onto a moved base must pass a grade loop after that rebase
before a land step succeeds. It has no production monitor (a violation is a
landing that already happened) and fails the scenario on the tick it is seen.
`graded_solo_landing` is the same guarantee for `auto_merge` and
`external_pr_merge`: after a merge step's final clean rebase moved the base,
a later merge step needs a passing `grader_collect` in between, and the
rebasing step itself may merge only when the rebase kept the graded base
commit or base tree.

## Row-lock order

Every scenario also asserts the global row-lock order (`Syrus::LockOrder`,
parents before children). Where the checker is installed -- the test suite
and `bin/simulator` -- the runner records inversions for the duration of the
scenario instead of raising them, because a raise inside the engine is often
rescued and logged, and fails the scenario (status `violated`, as
`invariant lock_order`) on any it recorded.

## Perturbation events

These exist mainly for the fuzzer but work in any scenario. `when: { tick: 7 }`
fires on tick 7 and `when: { tick: { at_least: 7 } }` (with `once: true`) on
the first tick from 7 on; a quiet world is not declared stuck while such an
event is still due. `inject_outcome: { job:, step:, outcome:, count: }`
overrides the scripted outcome of the job's next Run (of that step kind, when
given) -- `worker_died` for a worker dying mid-step, or
`{ status: failure, failure_code: timeout }` for a transient failure.
`pause_work: job` / `unpause_work: job` run the operator's `JobManualPause`.
`rewrite_stack_parent: child` moves the stack parent's head and fails the
child's next `pr_open` with `awaiting_stable_base`, the way the
StackBaseFreshness barrier does when the parent was force-pushed mid-run.
`deploy_restart: { revision: }` kills every Run in flight with `worker_died`
and brings the fleet back on a new revision. `github_outage: { ticks: N }`
fails every GitHub-touching step (`pr_open`, `push`, `auto_merge`,
`merge_train_land`, ...) for N ticks with a declared `github_api_transient`
502. `join_worker: { hostname: }` adds a live worker to the fleet's rotation;
`leave_worker: { hostname: }` loses its heartbeats and takes it out of
rotation (a workflow pinned to its storage still routes back to it).
An event carrying `fuzz:` that cannot apply at its tick (storage loss for a
workflow without a simulated workspace, say) is logged as inapplicable
instead of aborting the scenario.

## Fuzzing

```sh
bin/simulator --fuzz --seed 1 --iterations 300               # every scenario as a seed
bin/simulator --fuzz --seed 1 --iteration 17 path/to/seed.yml # replay one iteration
```

The fuzzer runs each seed once unperturbed (skipping seeds whose baseline
does not pass), then per iteration picks a seed and one to four
perturbations from a catalog -- worker death, transient failures, a grader
killed by a deploy, operator pause and unpause, main moving, breaking and
healing, provider outages, CI flakes, external merges and closes, a provider
switch, spurious wakes and deferred-phase resumes, stack parent rewrites,
worker and storage loss, a deploy restarting the fleet, a GitHub outage
window, main moving again and again, two operators approving or pausing
one Job in the same tick, a worker joining and leaving the fleet, and (for
seeds with a `git:` block) a PR going dirty and a branch rewritten with or
without patch equivalence -- scheduled at ticks inside the seed's own
timeline. Everything is derived from `--seed` and the iteration index, so
an iteration replays exactly.

An iteration fails when an invariant is violated, or when the world stops
without reaching the seed's expected status and some Job is left in a state
that does not say why it stopped (anything but implemented, approved,
landing, closed, failed, or no_change_needed, or held by an operator pause),
or when a run takes row locks out of the global order (see below). A failure is printed with its
replay command and injected events, shrunk by dropping injected events while
the same failure persists, and written to
`tmp/simulator_fuzz/<seed>__seed<N>_iter<I>.yml`. The file carries a `fuzz:`
block, so `bin/simulator` judges it with the fuzzer's oracle and it fails
for as long as the bug reproduces. To promote one, copy it here, replace the
`fuzz:` block with ordinary `expect:` assertions, and fix the bug.

`spec/services/work_engine/simulation/fuzz_pass_spec.rb` runs a small fixed
fuzz pass on every CI run.

## Stand-ins for queue jobs

There are no queue workers in a simulation, so the runner performs two kinds
of enqueued job itself. `WorkflowPhaseAdmissionJob`s (scheduled by blocked
starts and by the dispatcher's provider-transient backoff) run once the world
is quiet, with any `retry_not_before` fast-forwarded the way auto-retry
attempts are; a scenario that models those wakes with explicit
`resume_deferred_phase` events can opt out with
`runner: { phase_admission_jobs: false }`. `PollMergeStateJob`s the landing
queue enqueues on stale mergeability evidence are answered with the injected
fact that the PR is cleanly mergeable at its recorded head -- or, in a
scenario with a `git:` block, run for real against the modeled PR.
