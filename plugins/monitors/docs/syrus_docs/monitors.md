# Monitors

The `monitors` plugin runs short deterministic checks against deployed apps and
starts an agent only when a confirmed failure needs investigating. It is
experimental and disabled by default, depends on Credential Store, and an admin
enables instance beta mode before opting into it from **Admin → Plugins**.

This part of the plugin holds the records, the rule service, the runner that
executes monitor runs, the scheduler, manual and dry runs, and retention, and
the first part of the UI: the monitors list, the runs in flight and the run
inspector (see [The Monitors page](#the-monitors-page)).

## Settings

Under **Admin → Plugins → Monitors**: `runner_pool_size` (default 2, at most
32) is how many monitor runs one worker executes at the same time;
`step_result_retention_days` (default 90) and `artifact_retention_days`
(default 14) set how long step results and artifacts are kept (see
[Retention](#retention)).

## Targets

A target is a named place to check. It has:

- a **base URL** (`http` or `https`, no credentials in the URL);
- an **allow-list of hosts** steps may reach. The base URL's host is always on
  it;
- **credential references**: a short name (`api`) mapped to the name of a
  credential in Credential Store. Steps use the short name; secrets never sit
  in step data or results. Saving a target checks that each credential exists
  and is usable;
- an optional **revision source**: an HTTP request (`method`, `path`) plus a
  `json_path` into the response that reports the deployed revision.

## Monitors and versions

A monitor belongs to one target and has a schedule (`interval_minutes`, 1 to
60), an optional `after_deploy` run, an alert policy (`investigate` or
`alert_only`), notification channels and `product_regression_handling`
(`offer_fix`, the default, or `file_automatically`). These settings apply as
soon as they are saved.

The checks live in a **version**: an immutable, numbered definition. Saving a
changed definition creates the next version. A monitor can be disabled with a
reason and an optional expiry; an expired disable reads as enabled and is
switched back on by the scheduler tick.

## Definition

```json
{
  "variables": { "greeting": "hello" },
  "modules": [{ "name": "helpers" }],
  "steps": [
    {
      "id": "health",
      "type": "http",
      "config": { "method": "GET", "path": "/health", "timeout_ms": 5000 },
      "assertions": [
        { "id": "ok", "type": "status", "op": "equals", "value": 200 },
        { "id": "state", "type": "json", "path": "$.state", "op": "equals", "value": "ok" },
        { "id": "fast", "type": "latency", "max_ms": 800 }
      ],
      "extracts": [{ "name": "revision", "source": "json", "path": "$.revision" }]
    }
  ],
  "teardown": []
}
```

Step types: `http`, `browser`, `poll`, `email`, `tcp`, `tls`, `wait`, `script`.
Assertions: `status`, `header`, `json`, `json_schema`, `body_contains`,
`latency`, `element`, `url`, `cert_expiry`, `script`. Each applies only to the
step types it fits; the rule service refuses an assertion that does not.

`json` assertions compare with `equals`, `not_equals`, `exists`, `missing`,
`contains`, the length comparisons (`length_equals`, `length_at_least`,
`length_at_most`, `length_greater_than`, `length_less_than`) and the numeric
comparisons (`number_equals`, `number_at_least`, `number_at_most`,
`number_greater_than`, `number_less_than`). There is no regular-expression
operator; asking for one is refused.

Strings in a step config may use `{{name}}` for a variable. A variable must be
declared under `variables` or extracted by an earlier step. A disabled step
carries `enabled: false`, a `disabled_reason` and an optional
`disabled_until`.

## The rule service

Every change goes through one rule service, whether it comes from a person or
an agent. It validates the definition, resolves credentials, variables and
shared modules, creates versions and diffs them.

A change **loosens** a check when it:

- removes an assertion or a step,
- widens a deadline or a latency budget,
- relaxes a comparison (the new one accepts something the old one rejected), or
- disables a step without an expiry.

A loosening change is saved as a **pending** version. It does not become the
monitor's current version until an operator approves it; rejecting it leaves
the current version unchanged. An approval is refused if the monitor changed
since the version was proposed. Changes that do not loosen a check become
current immediately.

## Refusals

Anything the rule service declines comes back as a typed reason code (for
example `variable_unresolved` or `regex_operator_not_supported`) with the path
into the definition and the values involved, plus a message translated into the
user's language. Callers read the code and fields, never the message.

## Shared modules

A shared module is named TypeScript source with immutable numbered versions. A
definition lists the modules it uses; an unpinned reference is pinned to the
module's current version when saved, and a run uses the version it pinned. A
script imports a declared module as `import { x } from "monitor:<name>"`, and a
`script` step or assertion can run one of its exports directly with `module`
and `export`. A module's source is type-checked when it is saved. A script, or a module,
that imports a module the definition does not list does not type-check, so a
module that imports another needs that one listed too.

## Built-in steps and assertions

The runner executes `http`, `poll` and `wait` itself.

- **`http`** sends `method`, `headers` and `body` (a string, or JSON that is
  sent with `content-type: application/json`) to `path` on the target's base
  URL, or to an absolute `url`. `credential` names one of the target's
  credential references. The credential's payload is a bare string (a bearer
  token), JSON with `token`, JSON with `username` and `password` (basic
  authentication) or JSON with `header` and `value`. The request and the
  response are kept as `request_body` and `response_body` artifacts. A
  `401` or `403` on a request that carried a credential is `auth_failed`, naming
  the reference. Redirects are not followed; a `3xx` is a response the
  assertions judge.
- **`poll`** runs `config.step` every `interval_ms` until the poll step's own
  assertions pass, or ends with `timeout` (`deadline_ms`, and the last state
  seen) when the deadline runs out. A setup failure ends it at once. Only the
  last attempt's evidence is kept.
- **`wait`** pauses for `duration_ms`.

Assertions are checked in order and the first failure decides: `status`
(`equals`, `in_range`), `header` (`equals`, `contains`, `exists`, `missing`),
`json` (every operator above, by `$.path`), `json_schema` (a subset of JSON
Schema: `type`, `enum`, `const`, `properties`, `required`,
`additionalProperties`, `items`, `minItems`, `maxItems`, `minLength`,
`maxLength`, `minimum`, `maximum`, the exclusive bounds, `allOf`, `anyOf`,
`oneOf` and `not`; another keyword makes the step `setup_failed` rather than
being ignored), `body_contains` and `latency`. A failing assertion records its
id, what it expected, what was actual and where it was observed (`status`,
`header:<name>`, `body:<path>`, `body` or `latency`).

An `extract` (`source` `json`, `header`, `status` or `body`) is kept only when
the step passed, and fills `{{name}}` in later steps. A value that is not
there, or a `{{name}}` with no value, is `setup_failed` naming the variable.

Every request is checked against the target's `allowed_hosts` first. A host
that is not allowed is `setup_failed` (`host:<host>`) before any request is
sent. Secrets, including every resolved credential value, are redacted from
every stored result and artifact.

## Scripts

A `script` step runs a TypeScript function that does what the built-in steps
cannot. Its config has either `source` (a module with a default export) or
`module` and `export` (an export of a declared shared module), `timeout_ms`
(the deadline, default 30000) and `credentials`, the names of the target's
credential references the script may attach. The script receives `ctx`:

- `ctx.http.request({ method, path | url, headers, body, credential,
  timeout_ms })` sends a request to a host on the target's allow-list and
  returns `{ status, ok, headers, body, json() }`. `credential` names one of the
  step's `credentials`. A host that is not allowed is `setup_failed`
  (`host:<host>`); an unreachable host or a timeout keeps its own outcome. A
  `401` is a response the script judges, not `auth_failed`.
- `ctx.vars` holds the run's variables (strings, numbers and booleans). Writes
  stay for later steps and for teardown, even when the script then fails or
  times out.
- `ctx.expect(actual, label)` offers the comparisons of the `json` assertion
  (`equals`, `contains`, `number_at_least`, `length_equals`, `exists` and so on;
  there is no regular expression). A failed expectation records the expected and
  actual values and fails the step with `assertion_failed`, even if the script
  catches the error it throws.
- `ctx.log(...)` keeps lines as a `script_log` artifact. `ctx.sleep(ms)` waits.
  `ctx.run` and `ctx.target` describe the run. `ctx.page` is null until browser
  steps exist.

A script step passes when its function returns. It ends with `assertion_failed`
when an expectation fails, `timeout` when it overruns its deadline,
`setup_failed`, `unreachable` or `timeout` when a `ctx.http` call it did not
handle failed, and `script_error` (error class and stack) for any other throw,
for source Node cannot run, and for a sandbox that was killed. A script
assertion has the same shape, `(ctx, result)`, and no `ctx.http`: its outcome is
the step's outcome, and a failed expectation is reported under the assertion's
id with `observed_at` `script:<label>`.

TypeScript is checked when a version is saved, against the types of `ctx`. A
type error refuses the save (`script_type_error`, with the line, column and
TypeScript error code), as does a script that has no function to run, an import
other than `monitor:<name>`, and syntax that is not only type annotations (no
enums or namespaces; imports of types use `import type`). If the checker cannot
run the save is refused (`type_checker_failed`), never accepted unchecked.

Every script runs in its own Node process, started with an empty environment,
Node's permission model (no file system, child processes, workers or native
addons), a heap cap of 128 MB and a fresh JavaScript context that has no
`process`, `require`, `fetch` or timers and refuses code built from strings. The
runner kills it when its deadline passes. Its only way out is the context it is
given.

## Teardown

Teardown steps (`teardown` in the definition) run after the main steps on every
path out of a run: every step passed, one failed or timed out, a script crashed,
or the run was cancelled. They run in order with the variables the steps had
set, and their results are recorded in their own phase, shown apart from the
steps'. A teardown step fails like any step, and that failure is recorded and
flagged on the run (`teardown_failed?`) so alerting can use it in a later release, but only the main steps decide
whether a run passed or failed. A run whose worker is lost is `interrupted` and
is not a teardown path.

## Runs

A **run** is one execution of one monitor version. It is `queued`, then
`running`, then in exactly one terminal state:

| State | Meaning |
| --- | --- |
| `passed` | Every step passed or was skipped. |
| `failed` | At least one step failed. |
| `cancelled` | The run was cancelled. |
| `interrupted` | The worker or the runner was lost, or no worker could take the run. |

Only `failed` counts as a failure. An `interrupted` run is never a failure and
never counts towards an incident. A run records why it started: `schedule`,
`deploy`, `manual`, `dry_run` or `confirmation_repeat`, and the target's
revision at its start.

Monitor runs have their own records and never create Jobs, Workflows, Steps or
Runs, so they do not appear in the Job list.

**One run at a time.** A monitor has at most one run in flight. A scheduled or
deploy run that is due while another is in flight is skipped, and the monitor's
skipped count goes up by one. A manual or confirmation run that finds one in
flight is refused with the run that is in the way. A dry run belongs to no
monitor and never takes this slot.

**Step results.** Each run keeps one result per step with a typed outcome and
its fields: `passed`; `assertion_failed` (assertion, expected, actual, where
observed); `timeout` (deadline, last state seen); `unreachable` (host,
transport error class); `auth_failed` (which credential); `script_error` (error
class, stack); `setup_failed` (the step or variable that could not be
prepared); `skipped` (the earlier step failed, or the step is disabled). Teardown
steps always run and never decide whether the run passed. Screenshots, bodies
and logs are kept as artifacts for investigations; they never decide an
outcome. Secrets are redacted from every stored value.

**The runner.** A run is executed by one Node process on a worker, start to
finish, from its version's definition. Each worker runs at most
`runner_pool_size` runs at once. A run goes only to a worker whose capabilities
satisfy it: once browser steps exist, a run with a browser step needs a worker
with the `browser` feature. The runner reports through four operations only:
start the run, record a step result, attach an artifact, finish the run.

**Cancelling.** Cancelling a queued run ends it at once. A running run is asked
to stop; the runner skips its remaining steps, runs teardown and ends the run
as `cancelled`. Cancelling a run that has ended is refused.

**Lost workers.** When a worker restarts or disappears, or a runner stops
reporting for five minutes, its in-flight runs become `interrupted`. A run that
no worker takes within ten minutes is also `interrupted`, with the reason
`no_capable_worker` when no live worker has what it needs.

## The scheduler

One recurring tick, about once a minute, starts the runs that are due and
switches expired disables back on. A monitor is **due** when it is enabled, has
a current version, and its `interval_minutes` have passed since its last
scheduled run was queued (a monitor that never ran is due at once). A due
monitor with no run in flight gets exactly one run, with the trigger
`schedule`. A due monitor that has a run in flight is skipped and the skip is
counted; because the skip also restarts the interval, a run that stays in flight
is counted once per interval, not on every tick. A manual run does not move the
schedule. A disabled monitor is never started; when its disable has expired the
tick turns it back on first and starts it if it is due.

## Running a monitor now

`run now` starts a `manual` run of the monitor's current version outside the
schedule. It is refused with `run_in_flight`, naming the run in the way, when
the monitor already has a run queued or running, and with
`monitor_has_no_version` when it has nothing to run.

## Dry runs

A **dry run** executes a definition that has not been saved against its target,
creating no monitor and no version. The definition is validated first and
refused with the usual typed reasons when it is invalid. The result is kept as a
dry-run record (a run with the trigger `dry_run`, its step results and
artifacts); it belongs to no monitor, so it is left out of run history, pass
rates and incidents, and it does not count as a run in flight.

**Saving a version needs a passing dry run.** Creating a monitor, or saving a
changed definition of one, is refused with `dry_run_required` unless a dry run
of that exact definition against the same target has passed within the last
hour. The refusal says what the latest dry run of that definition did
(`none`, `queued`, `running`, `failed`, `cancelled`, `interrupted`, or
`passed` when it is too old). A change to settings alone, and disabling or
enabling a step, need no dry run.

## Retention

A recurring purge, checked on the scheduler tick and run at most once an hour,
enforces two instance settings: step results are kept
`step_result_retention_days` (default 90) and artifacts (screenshots, bodies
and logs) `artifact_retention_days` (default 14). A run stays after its step
results are purged, so history and pass rates survive. A dry-run record that is
older than the step result retention is deleted with its results.

## The Monitors page

**Monitors** in the sidebar opens the monitors page for every signed-in user.
It shows the runs in flight above the monitors list.

**In flight** lists each run that is queued or running: the monitor, its
state, the step it is on (`Step 2 of 3: pay`) and the time elapsed against the
run's deadline, which is the sum of the deadlines and timeouts of its enabled
steps. A run past that total is marked in red. The list updates live over
Action Cable as steps are recorded and as runs start and end, so it needs no
refresh. A dry run appears here too, labelled with its target.

**Monitors** lists every monitor with:

- its **state**: *passing*, *failing*, *flaky*, *disabled* or *no result yet*.
  A monitor is failing when its latest run that passed or failed failed; flaky
  when that run passed but one of the last ten such runs failed; disabled while
  it is switched off (an expired disable reads as enabled). Interrupted and
  cancelled runs never count either way, and neither do dry runs;
- its **last run** of any state, linking to the run inspector;
- its **30-day pass rate** over passed and failed runs, with the run count as a
  tooltip;
- a **duration sparkline** of its last 30 passed or failed runs, oldest first.

The list uses the shared filter bar: filter by `name`, `state` or
`alert_policy`. It does not use smart folders. A monitors list is short, and
the `state` chip already answers the one question a saved folder would, so
persisted folders would add navigation without adding reach.

### Run inspector

Open a run from either list, or at `/monitors/runs/<id>`. It shows the run's
state, trigger, timings, the version and target revision it ran, and why it
ended when it was interrupted or cancelled. Then, for every step in order:

- its **outcome** (`passed`, `assertion_failed`, `timeout`, `unreachable`,
  `auth_failed`, `script_error`, `setup_failed` or `skipped`) and duration;
- the outcome's typed fields, for example the failing assertion with its
  **expected** and **actual** values and where it was observed, the deadline of
  a timeout, or the error class and stack of a script error;
- the step's **assertions**;
- its evidence: **request** and **response** bodies, the **script log**, and
  screenshots. A step also shows a **browser console** and **network log** once
  a step type that records them exists. Text longer than 64 KiB is shortened
  with a note; the stored artifact is whole until retention removes it.

A step the run has not reached yet is listed as *not run yet*. The
**teardown** steps follow in their own section; a failed teardown step is shown
but never decides the run. While a run is executing, the inspector updates live
as each step result arrives.

**Run again** starts a new `manual` run of the same monitor and opens it. It
needs an administrator, is refused with `run_in_flight` (naming the run in the
way) while the monitor has a run in flight, and is not offered for a dry run.

### JSON API

All endpoints are under `/api/v1/app/monitors` and answer `plugin_disabled`
while the plugin is off.

| Method | Path | Returns |
| --- | --- | --- |
| `GET` | `/api/v1/app/monitors` | The monitors list with `filter`, `filter_schema` and `pagination`. Accepts the shared filter query `q` and `page`. |
| `GET` | `/api/v1/app/monitors/in_flight` | The runs queued or running, each with `current_step`, `steps_done`, `steps_total` and `deadline_seconds`. |
| `GET` | `/api/v1/app/monitors/runs/:id` | One run with every step, teardown step and artifact. |
| `POST` | `/api/v1/app/monitors/runs/:id/run_again` | Starts a manual run (administrators). Refusals are `{ error: { code, message, fields } }`. |
| `GET` | `/api/v1/app/monitors/artifacts/:id/content` | A screenshot, served inline as `image/png`, `image/jpeg` or `image/webp` only. |

Live updates use the `MonitorsChannel` Action Cable channel: without a
`run_id` it streams every run executing now; with one it streams that run's
state and step results.
