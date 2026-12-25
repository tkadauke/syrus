# Monitors

The `monitors` plugin runs short deterministic checks against deployed apps and
starts an agent only when a confirmed failure needs investigating. It is
experimental and disabled by default, depends on Credential Store, and an admin
enables instance beta mode before opting into it from **Admin → Plugins**.

This part of the plugin holds the records, the rule service, the runner that
executes monitor runs, the scheduler, manual and dry runs, retention, and the
UI: the monitors list, the runs in flight, the run inspector, the monitor page,
and the editor, targets and controls (see [The Monitors page](#the-monitors-page)
and [Creating and editing monitors](#creating-and-editing-monitors)).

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
- an optional **repository**: the repository whose code the target runs.
  Investigations and the fix Jobs they propose go there, and a target without
  one cannot be investigated;
- an optional **revision source**: an HTTP request (`method`, `path`) plus a
  `json_path` into the response that reports the deployed revision (see
  [Deploys and revisions](#deploys-and-revisions)).

## Monitors and versions

A monitor belongs to one target and has a schedule (`interval_minutes`, 1 to
1440), an optional `after_deploy` run, an alert policy (`investigate` or
`alert_only`), notification channels and `product_regression_handling`
(`offer_fix`, the default, or `file_automatically`). These settings apply as
soon as they are saved.

The checks live in a **version**: an immutable, numbered definition. Saving a
changed definition creates the next version. A monitor can be disabled with a
reason and an optional expiry; an expired disable reads as enabled and is
switched back on by the scheduler tick.

## Syrus staging starter pack

The plugin ships the importable `syrus_staging` pack for a production Syrus
instance to watch staging. Import asks for the target name, base URL,
allow-listed hosts and repository; the Credential Store names exposed as
`staging_api` and `github_api`; and the enabled provider/worker-OS pairs. The
rule service validates those answers, resolves both credentials, type-checks
the shared module and requires a passing dry run of every definition before it
atomically creates anything.

The pack installs seven alert-only monitors: sign-in and dashboard and engine
health every 5 minutes; provider probes every 30 minutes; chat and issue intake
hourly; a direct Job through PR creation every 2 hours and after deploys; and
landing nightly. Direct-Job teardown closes its canary PR and deletes its
branch on every exit path. Monitor runs remain plugin records and do not create
Syrus Jobs, Workflows, Steps or Runs.

Before importing, configure the staging provider accounts, install the staging
GitHub App on the canary repository, and put a staging monitor API token in the
production Credential Store. The pack references these operator-owned
credentials; it does not create them.

## Dead-man switch

`GET /api/v1/monitors/heartbeat` needs no credentials and returns the Unix time
of the newest recorded monitor step result as plain text (or an empty body
before the first result). It deliberately exposes no target, monitor, outcome
or run details.

Kubernetes operators can enable `monitorsDeadManSwitch.enabled` in the Syrus
Helm chart and set `monitorsDeadManSwitch.alertmanagerUrl`. The resulting
CronJob reads the endpoint every five minutes and sends a critical
`SyrusMonitorsDeadMansSwitch` alert through Alertmanager when no result is newer
than 30 minutes. Keep the switch disabled unless the Monitors plugin is enabled.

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

An `email` step polls the target's test-inbox JSON endpoint at
`/api/v1/test-inboxes/<address>/messages`, which returns either a list or
`{"messages": [...]}` with newest messages first. Its `inbox`, optional
`match.subject_contains`, optional exact `match.from`, and `timeout_ms` select
the message. The result exposes the message as JSON, its `body`, and its
explicit `links` or the HTTP(S) links found in the body; `json` and
`body_contains` assertions apply. A timeout records `no_matching_message` and
the last message count, rather than interpreting response prose.

`tcp` connects to `host` and `port`; `tls` performs a TLS handshake (port 443
by default), exposes `not_after` and `expiry_days`, and supports the
`cert_expiry` assertion's `min_days`. Both hosts must be on the target's
allow-list. Connection, timeout and certificate failures are classified where
they occur as structured outcomes.

**Templates.** Administrators manage versioned definitions under **Admin →
Monitors → Templates**. A template declares lowercase variable names and uses
them as `{{name}}` placeholders. Creating a monitor from the UI or
`monitor_create` supplies `template_id` and exactly one value for every
variable. When variable names change, the editor collects an updated value row
for every derived monitor; removed variables are pruned. Saving a template
atomically validates and creates a new rendered version of every monitor made
from it through the same rule service. A rendered change that loosens a check
becomes a pending monitor version and still needs operator approval.

**Browser steps.** A `browser` step drives a headless Chromium (Playwright) in
the run's own Node process. Its `actions` run in order:

| Action | Fields | What it does |
| --- | --- | --- |
| `visit` | `path` or `url` | Opens a page on the target's base URL, or an absolute URL on an allowed host |
| `fill` | `selector`, `value` | Types into the first matching field |
| `select` | `selector`, `value` | Chooses an option of a `<select>` by value |
| `click` | `selector` | Clicks the first matching element |
| `wait_for` | `selector` | Waits until the element is visible |
| `screenshot` | `name` | Keeps a screenshot as evidence |

`{{variable}}` templates are filled in every action. One browser, one page and
its cookies last for the whole run, so a later browser step, a script's
`ctx.page` and teardown continue where an earlier step left the page. A step's
optional `credential` attaches the named credential's headers to its requests.
`timeout_ms` (default 60000) is the step's deadline; an action that overruns it
ends the step with `timeout` and the action it was in. `extract` can save the
final `url` or the `text` of an element (its `path` is the selector).

The `element` assertion looks at the first element matching its `selector`:
`visible`, `hidden`, `text` (`equals` or `contains`) or `count` (the numeric
comparisons). A missing element is not visible, has no text and counts zero. The
`url` assertion compares the `path` or the `full` URL with `equals` or
`contains`. Selectors are CSS or Playwright selectors, evaluated by the browser,
not by Syrus. There is no regular-expression operator.

Every request the page makes is held to the target's allow-list, including the
hops of a redirect, sub-requests and WebSockets. A navigation to a host outside
it ends the step with `setup_failed` naming the host; a blocked sub-request
(an image, a script) is kept in the network log marked `blocked`. A navigation
the network refuses ends the step with `unreachable` naming the host.

Each browser step keeps its **console log** and **network log** (method, URL
and status or failure of each request; no headers or bodies, capped at 500
entries each) and a **screenshot** of the page as the step left it, whether the
step passed or failed. They appear in the run inspector and never decide an
outcome.

For a script, `ctx.page` offers `goto(target)` (a path or an allowed absolute
URL), `fill`, `select`, `click`, `waitFor`, `text(selector)`,
`count(selector)`, `isVisible(selector)`, `url()` and `screenshot()`. Each is
held to the same allow-list and fails the script step with the same typed
outcomes.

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
  `ctx.run` and `ctx.target` describe the run. `ctx.page` is the run's browser
  page when the monitor has a browser step, and null otherwise (see Browser
  steps).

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
satisfy it: a run with a browser step (also one a poll repeats, or one in
teardown) needs a worker with the `browser` runtime capability. A worker
advertises it when the worker image's Chromium (`/opt/syrus-browser/chromium`,
or the path in `MONITORS_BROWSER_PATH`) runs. A run needing a browser waits for
such a worker, and is interrupted with `no_capable_worker` when none is live. The runner reports through four operations only:
start the run, record a step result, attach an artifact, finish the run.

**Cancelling.** Cancelling a queued run ends it at once. A running run is asked
to stop; the runner skips its remaining steps, runs teardown and ends the run
as `cancelled`. Cancelling a run that has ended is refused.

**Lost workers.** When a worker restarts or disappears, or a runner stops
reporting for five minutes, its in-flight runs become `interrupted`. A run that
no worker takes within ten minutes is also `interrupted`, with the reason
`no_capable_worker` when no live worker has what it needs.

## Confirmation, flakes and incidents

A single failed run is not trusted. When a run of a monitor fails, it is
repeated after 30 seconds and, if that repeat fails too, again after 2 minutes.
Each repeat runs the same version as the run it repeats and has the trigger
`confirmation_repeat`.

- **A repeat that passes records a flake** and nothing else: the monitor's flake
  count goes up by one, no incident is opened and nobody is alerted. A monitor
  with a flake in the last 24 hours reads as `flaky` in the list.
- **Repeats that fail confirm the failure.** A confirmed failure opens one
  **incident** per **fingerprint**: the monitor, the failing step and the
  outcome code of its first failing step. A later confirmed failure with the
  same fingerprint is added to that incident (its failure count goes up) instead
  of opening another; a different step or outcome code opens a second incident.
  The fingerprint is built from the typed step result, never from a message.
- **An incident closes itself after two passing runs in a row.** Every passing
  run that is not a repeat counts as one pass for each open incident of the
  monitor; a failed run starts the count again. A repeat that passes is a flake
  and counts as no pass.
- **Acknowledging an incident** records who saw it and why. A reason is
  required, an incident is acknowledged once, and only an open incident can be
  acknowledged. An acknowledged incident stays open until it closes by passing.

Only a run that passed or failed takes part. An `interrupted` or `cancelled`
run, and a dry run, never count towards confirmation or incidents, never break
a streak of passes and never close an incident. If a repeat is interrupted or
cancelled the confirmation stops there, with no flake and no incident; the next
failed run starts a new confirmation. A repeat that finds another run of the
monitor in flight is offered again a few times and then dropped.

## Alerts and the operator surface

A confirmed failure is told to the operators once, and a flake never is.

- **An incident that opens sends exactly one alert**, when it is created. A
  further confirmed failure that extends the open incident sends none, and a
  failed run whose repeat passed (a flake) opens no incident and sends none.
  Once the incident has closed, a new confirmed failure opens a new incident
  and alerts again.
- **A failed teardown sends one alert for its run**, whatever the steps
  decided: the run keeps its result, and the alert links to the run inspector.
- **The channels are the monitor's notification channels.** Every alert is
  created as an in-app notification for each administrator (kinds
  `monitor_incident_opened`, `monitor_teardown_failed` and
  `monitor_investigation_escalated`, which an operator can
  switch off in their notification preferences) and, beside it, goes out on
  each channel the monitor lists: `telegram` and `discord` to the
  administrator's linked account on that platform, and `mail` to their email
  address. A channel that is not installed, or that an administrator has not
  linked, is skipped, and one failing never keeps the others from being tried.
  The text is in the administrator's language.
- **Open incidents show on the operator surface.** While an open incident has
  not been acknowledged, an alarm banner on the admin pages names the affected
  monitors and links to the incidents page, beside other alerts such as
  invariant violations. Acknowledging the incident (or its closing) takes it
  off the banner.

## Investigations

When an incident opens and its monitor's alert policy is `investigate`, Syrus
starts one investigation-only Job on the target's repository and records it as
the incident's investigation. With any other policy an operator starts it from
the incident (**Investigate**) or with `monitor_investigate`, which asks for
confirmation. An incident has at most one investigation, ever: asking again
refuses with `investigation_already_started`. An operator's start is refused
with `target_repository_unlinked` while the target links no repository, and with
`incident_not_open` once the incident has closed.

The agent gets a short overview in its prompt and reads the rest with
`read_monitor_investigation_input`: the version with steps, assertions and
script source; every step result; requests and responses; screenshots, console
and network logs; script logs and stacks; variables with secrets redacted; the
confirmation repeats; the last passing run; the flake history; and the revisions
and deploys in between. It ends with `submit_monitor_investigation`:

- a **verdict**: `product_regression`, `environment`, `provider_outage`,
  `monitor_defect` or `inconclusive`;
- a summary and **evidence**, each entry a reference to a step result or an
  artifact of the monitor's runs (`{ kind: "step_result" | "artifact", id }`);
- exactly one **proposal**, except for `inconclusive`: a `fix_job` (title and
  drafted description), a `monitor_change` (a new `definition` and/or
  `settings`), or a `rollback` of a named `deploy_event_id` of the target.

The investigation never applies its proposal. The incident shows the verdict and
the proposal with Accept and Reject. Accepting a fix Job files an ordinary Job
on the target's repository; accepting a monitor change saves it through the
rule service, so a loosening change is still held for approval and a change that
needs a passing dry run is refused until it has one (the proposal stays
pending); accepting a rollback records the decision and notifies the
administrators, since Syrus does not roll back deploys itself. Rejecting changes
nothing. A decision is final. A monitor whose `product_regression` handling is
`file_automatically` files the fix Job of a `product_regression` verdict itself,
without the accept step.

An `inconclusive` verdict and an investigation that fails (the target has no
repository, the Job could not be created, or the Job failed or closed without a
verdict) go to the operator as one `monitor_investigation_escalated`
notification. They are never retried.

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

A tick also reads the revision of every target that has an enabled monitor with
`after_deploy` set (see below).

## Deploys and revisions

A target with a **revision source** can tell the plugin when it was deployed.
The source is an HTTP request (`method`, `path`, optional `headers` and a
`credential` named on the target) and a `json_path` into the response, for
example `GET /version` and `$.build.sha`. The request goes only to a host on the
target's allow-list. The revision is a non-empty string or an integer; any
other value, a response that is not JSON, a non-success status, a missing path
or a connection failure means the revision could not be read, and nothing is
recorded.

- **Every run records the revision** its target is at when it starts (the run
  inspector and the run history show it, and scripts see it as
  `ctx.run.targetRevision`). A run started by a deploy keeps the revision that
  deploy was seen at. A run whose revision cannot be read starts without one.
- **Detection.** On each scheduler tick the revision of every target with an
  enabled `after_deploy` monitor is read. The target remembers the revision it
  was last seen at. The first revision ever read is a baseline and records no
  deploy. A later, different revision records a **deploy event** (old revision,
  new revision, time and whether it was `detected` or `announced`) and starts
  every enabled `after_deploy` monitor of the target, with the trigger `deploy`
  and the new revision. A monitor with a run in flight is skipped and counted,
  as for any due run. Reading the same revision again records nothing.
- **Announcing a deploy.** A deploy pipeline can announce a deploy instead of
  waiting for the next tick: `POST /api/v1/admin/monitors/targets/<id>/deploys`
  with the JSON body `{"revision": "<revision>"}` and an administrator's API
  token (`Authorization: Bearer <token>`). It records the same event and starts
  the same monitors. The answer is `201` with `recorded: true`, the `deploy`
  and the started `runs`; announcing the revision the target is already at
  records nothing and answers `200` with `recorded: false`. A blank or
  non-string revision is refused with the code `revision_invalid`; without a
  valid token the request is `401`, and for a non-administrator `403`.
- **Where deploys show.** A failed run in the run inspector, an incident and
  the monitor page list the deploys of the target between the monitor's last
  passing run and the failure (the most recent 20). The monitor page also lists
  the target's recent deploys.

Deploy events are never edited and monitor runs still create no Jobs, Workflows,
Steps or Runs.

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
`passed` when it is too old). The passing dry run must have recorded a
non-skipped result for every step enabled in that definition. A change to
settings alone and disabling a step need no dry run. Enabling a step requires
a passing dry run of the resulting definition that executed that step and
every other enabled step.

## The Monitors page

Signed-in operators open **Monitors** from the main navigation. The page needs
the plugin to be enabled. It has two tabs and a run inspector.

**Monitors** lists every monitor with:

- its **state**: `passing` (the newest finished run passed and none of the
  last 10 failed), `failing` (the newest finished run failed), `flaky` (the
  newest passed but one of the last 10 failed, or a flake was recorded in the
  last 24 hours), `disabled` (switched off, and
  an expired disable reads as enabled) or no runs yet. Only runs that passed or
  failed count; a cancelled or interrupted run never changes a state;
- its **flake count**, shown under the state once the monitor has flaked;
- its **last run**, linking to the run inspector;
- its **30-day pass rate**: passed runs over passed and failed runs that
  finished in the last 30 days (dry runs are never counted);
- a **sparkline** of the duration of its last 30 finished runs.

The shared filter bar filters by `name`, `state` and `alert policy`. The filter
lives in the page's `q` URL parameter, so a filtered list can be shared by
link. The list has no saved views (smart folders): monitors are a small,
instance-wide set that operators manage, so there is no long list to
carve views from.

**In flight** shows the runs queued or running now, the step each is on
("step 2 of 3" and its id), the elapsed time of the run and of that step
against their deadlines, and when the run started. A run's deadline is the sum
of the deadlines of the steps that will run (a step's `timeout_ms` or
`deadline_ms`, or how long a `wait` step waits); a bar turns red once elapsed
time passes it. The view updates live as runs start, record each step result
and end, so it needs no refresh. Dry runs belong to no monitor and are not
listed.

The **run inspector** (`/monitors/runs/<id>`) shows one run:

- the summary: state, trigger, version, target, target revision, worker,
  start time and duration. An interrupted run says why and that this is not a
  failure of the monitor;
- every **step** with its typed outcome and the fields the outcome carries: for
  a failed assertion the assertion, the expected and the actual value and
  where it was observed; for a timeout the deadline and the last state seen,
  and so on. Each step also shows its timing, its assertions and its request
  (the step's configuration and the request body, if one was kept), the
  response body, **script log** lines (numbered), browser console and network
  logs, and screenshots. Text
  evidence is shown redacted, and cut after 64 KB with a link to download the
  rest. Failed and pending steps open by default;
- the **teardown** results, kept apart from the steps; a failed teardown is
  flagged and never changes the outcome;
- a **Run again** button, which queues a `manual` run of the same version. It
  is unavailable while another run of the monitor is in flight (it links to
  that run) and for a dry run.

The **monitor page** (`/monitors/<id>`, opened from a monitor's name in the
list) shows its configuration and current steps, run history and per-step
duration charts, incidents, and saved versions. The run history distinguishes
passes, flakes, failures, cancellations, and interruptions; dry runs are
excluded. Versions include approval state and a structured diff that identifies
changes which loosen a check.

The page and live updates use these authenticated application endpoints, which
return a typed error `code` and a translated `message`:

| Endpoint | Returns |
| --- | --- |
| `GET /api/v1/app/monitors` | The list rows, the filter and its schema. Accepts the filter bar's `q`. |
| `GET /api/v1/app/monitors/in_flight` | The runs queued or running, with progress. |
| `GET /api/v1/app/monitors/:id` | One monitor: settings, current steps with assertions, teardown, pending version count and the incidents panel. `404` for an unknown monitor. |
| `GET /api/v1/app/monitors/:id/history` | The timeline (`runs`, each with `kind` of `passed`, `flaked`, `failed`, `cancelled`, `interrupted`, `queued` or `running`) and `step_durations` per step. Accepts `limit` (up to 200) and `before_id`; `next_before_id` is the cursor for older runs. |
| `POST /api/v1/app/monitors/:id/incidents/:incident_id/acknowledge` | Acknowledges an open incident of the monitor with a `reason`. |
| `GET /api/v1/app/monitors/:id/versions` | The versions, newest first, with approval state and change counts. |
| `GET /api/v1/app/monitors/:id/diff?from=<n>&to=<m>` | The structured diff between two version numbers, each change marked `loosening` or not. `404 version_not_found` when either version does not exist. |
| `GET /api/v1/app/monitors/runs/:id` | One run with every step and teardown result. |
| `POST /api/v1/app/monitors/runs/:id/run_again` | Queues a manual run (`201`), or `409 run_in_flight` / `422 run_again_unavailable`. |
| `GET /api/v1/app/monitors/runs/:run_id/artifacts/:id` | One artifact: a screenshot inline, any text as a plain-text download. |

The **incidents page** (`/monitors/incidents`, linked from the Monitors
page) lists the incidents of every monitor in three groups: **open** (not yet
acknowledged), **acknowledged** (still open, with the reason) and the 50 most
recently **closed**. Each row names its monitor, its failing step and outcome
code, how many confirmed failures it has and when it opened or closed, links to
its first and latest run, and offers **Acknowledge** while it is open and
unacknowledged. The same links and Acknowledge action are in the monitor
page's incidents panel.

| Endpoint | Returns |
| --- | --- |
| `GET /api/v1/app/monitors/incidents` | `open`, `acknowledged` and `closed` incidents of all monitors, each with its `status`, its `monitor` and its `first_run_id` and `last_run_id`, and `closed_limit`. |

The **incidents page** (`/admin/monitors/incidents`, linked from the Monitors
page) lists the incidents of every monitor in three groups: **open** (not yet
acknowledged), **acknowledged** (still open, with the reason) and the 50 most
recently **closed**. Each row names its monitor, its failing step and outcome
code, how many confirmed failures it has and when it opened or closed, links to
its first and latest run, and offers **Acknowledge** while it is open and
unacknowledged. The same links and Acknowledge action are in the monitor
page's incidents panel.

| Endpoint | Returns |
| --- | --- |
| `GET /api/v1/app/admin/monitors/incidents` | `open`, `acknowledged` and `closed` incidents of all monitors, each with its `status`, its `monitor` and its `first_run_id` and `last_run_id`, and `closed_limit`. |

Live updates arrive on the `MonitorsChannel` Action Cable channel, which only
signed-in users can subscribe to.

## Creating and editing monitors

Signed-in users create and change monitors in the UI. Every action goes to the
same rule service the MCP tools use, so the UI accepts exactly what a tool
would accept and refuses exactly what it would refuse. A refusal is shown as a
list of typed reasons, each at its place in the definition; a part of the
editor that is not valid JSON is reported before anything is sent.

- **New monitor** (`/monitors/new`) and **Edit monitor**
  (`/monitors/<id>/edit`, from the monitor page) hold the name, target,
  interval, after-deploy run, alert policy, notification channels and
  `product_regression` handling, then the **steps** and **teardown steps**. A
  step has an id, a type, an enabled state (with a reason and optional expiry
  when disabled), its config, assertions and extracts, typed as JSON because
  their shape depends on the type, and, for a `script` step, its TypeScript
  source. Steps can be added, removed and reordered. Shared module references
  and variables are edited as JSON below the steps.
- A **dry run** is required before a changed definition can be saved. **Run dry
  run** starts one against the target and shows the result in the run inspector
  layout (each step's outcome, expected and actual values, timings and
  evidence), updating as steps finish. The dry run counts only for the exact
  definition and target it ran: changing anything afterwards starts over and
  disables **Save** again. Changing only a monitor's settings needs no dry run.
- A change that **loosens a check** is saved as a pending version and does not
  take effect. The editor says so and the monitor keeps running its previous
  version. The monitor page lists the pending version under **Awaiting
  approval** with its diff and **Approve** and **Reject** buttons (a rejection
  takes an optional reason). Approving makes the version current; a version
  that is no longer pending, or no longer based on the current version, is
  refused.
- **Targets** (`/monitors/targets`) creates and edits targets: the base
  URL, the allow-list of hosts (one per line; the base URL's host is always
  allowed), credential references (a short name mapped to a Credential Store
  credential chosen from a list of names; secrets are never shown) and the
  optional revision source (request and JSON path).
- **Shared modules** (`/monitors/modules`) creates modules and saves new
  versions of a module's TypeScript source, which is type-checked first.
- **Controls** on the monitor page: **Run now** (refused with the run in the
  way when one is in flight), **Disable monitor** with a required reason and an
  optional expiry (it also asks an in-flight run to stop) and **Enable
  monitor**, and **Disable step** / **Enable step** on each step. A step
  disabled with an expiry is skipped until it expires; one disabled without an
  expiry loosens the check, so it is held for approval.

The write endpoints are available to signed-in users through the same top-level
Monitors surface. They answer refusals with the typed error `code` and an
`issues` list of `{ code, path, fields, message }`:

| Endpoint | Does |
| --- | --- |
| `GET /api/v1/app/monitors/options` | The step and assertion types, setting values, targets and modules the editor offers. |
| `GET /api/v1/app/monitors/:id/definition` | The current definition and settings, and the pending version number. |
| `POST /api/v1/app/monitors` | Creates a monitor (`name`, `target_id`, `definition`, `settings`). `422` with the refusals, for example `dry_run_required`. |
| `PATCH /api/v1/app/monitors/:id` | Saves `settings` and/or a `definition`. The answer says whether the version is `held_for_approval`. |
| `POST /api/v1/app/monitors/dry_run` | Queues a dry run of `definition` against `target_id` (`201`, read through the run endpoint). |
| `POST /api/v1/app/monitors/:id/run_now` | Starts a manual run (`201`, or `409 run_in_flight`). |
| `POST /api/v1/app/monitors/:id/disable` / `enable` | Disables (`reason`, optional ISO 8601 `until`) or enables the monitor. |
| `POST /api/v1/app/monitors/:id/steps/:step_id/disable` / `enable` | The same for one step; a disable without `until` is held for approval. |
| `POST /api/v1/app/monitors/:id/versions/:number/approve` / `reject` | Decides a pending version (`409` when it is not pending). |
| `GET`, `POST`, `PATCH /api/v1/app/monitors/targets` | Lists, creates and edits targets. |
| `GET`, `POST`, `PATCH /api/v1/app/monitors/modules` | Lists, creates and saves new versions of shared modules. |


## MCP tools

Chat agents that are administrators get twelve typed tools, all calling the
same rule service as the UI, so a change the UI accepts is a change a tool
accepts and the reverse. A refused call returns an error whose `code` and
`issues` list (`{ code, path, fields, message }`) are the typed reasons; branch
on the code, never on the message.

| Tool | Does |
| --- | --- |
| `monitor_list`, `monitor_show` | Read monitors (optional `query` and `state` filters) and one monitor with its current definition, incidents and the number of versions waiting for approval. |
| `monitor_runs` | With `monitor_id`: run history with step durations. With `run_id`: one run, dry runs included, with every step's typed outcome. |
| `monitor_targets` | Read targets; credentials appear by name only. |
| `monitor_dry_run` | Validates a `definition` for a `target_id` and queues a dry run. Read the result with `monitor_runs`. |
| `monitor_create`, `monitor_update` | Save a monitor or a new version. |
| `monitor_pause`, `monitor_resume` | Disable or enable a monitor, or one step with `step_id`; a pause needs a `reason` and may carry an ISO 8601 `until`. |
| `monitor_run_now` | Start a run outside the schedule. |
| `monitor_acknowledge` | Mark an open incident as known, with a `reason`. |
| `monitor_investigate` | Refuses with `investigation_unavailable` until investigations exist. |

Every write tool checks the change first, exactly as the editor does (the
definition is valid, scripts type-check, variables and credentials resolve and
a passing dry run of that definition exists), and refuses with a typed reason
before any confirmation card is shown. Only a change that passes gets a
confirmation card, and confirming it runs the same rule service again. A change
that loosens a check (removes an assertion or step, widens a deadline or
latency budget, relaxes a comparison, or disables a step without an expiry) is
saved as a pending version that needs operator approval, from the tool as from
the UI; the answer says `held_for_approval`. Pausing a monitor also asks its
in-flight runs to stop. Nothing a tool does creates a Job, Workflow, Step or
Run.


## Creating and editing monitors

Administrators create and change monitors in the UI. Every action goes to the
same rule service the MCP tools use, so the UI accepts exactly what a tool
would accept and refuses exactly what it would refuse. A refusal is shown as a
list of typed reasons, each at its place in the definition; a part of the
editor that is not valid JSON is reported before anything is sent.

- **New monitor** (`/admin/monitors/new`) and **Edit monitor**
  (`/admin/monitors/<id>/edit`, from the monitor page) hold the name, target,
  interval, after-deploy run, alert policy, notification channels and
  `product_regression` handling, then the **steps** and **teardown steps**. A
  step has an id, a type, an enabled state (with a reason and optional expiry
  when disabled), its config, assertions and extracts, typed as JSON because
  their shape depends on the type, and, for a `script` step, its TypeScript
  source. Steps can be added, removed and reordered. Shared module references
  and variables are edited as JSON below the steps.
- A **dry run** is required before a changed definition can be saved. **Run dry
  run** starts one against the target and shows the result in the run inspector
  layout (each step's outcome, expected and actual values, timings and
  evidence), updating as steps finish. The dry run counts only for the exact
  definition and target it ran: changing anything afterwards starts over and
  disables **Save** again. Changing only a monitor's settings needs no dry run.
- A change that **loosens a check** is saved as a pending version and does not
  take effect. The editor says so and the monitor keeps running its previous
  version. The monitor page lists the pending version under **Awaiting
  approval** with its diff and **Approve** and **Reject** buttons (a rejection
  takes an optional reason). Approving makes the version current; a version
  that is no longer pending, or no longer based on the current version, is
  refused.
- **Targets** (`/admin/monitors/targets`) creates and edits targets: the base
  URL, the allow-list of hosts (one per line; the base URL's host is always
  allowed), credential references (a short name mapped to a Credential Store
  credential chosen from a list of names; secrets are never shown) and the
  optional revision source (request and JSON path).
- **Shared modules** (`/admin/monitors/modules`) creates modules and saves new
  versions of a module's TypeScript source, which is type-checked first.
- **Controls** on the monitor page: **Run now** (refused with the run in the
  way when one is in flight), **Disable monitor** with a required reason and an
  optional expiry (it also asks an in-flight run to stop) and **Enable
  monitor**, and **Disable step** / **Enable step** on each step. A step
  disabled with an expiry is skipped until it expires; one disabled without an
  expiry loosens the check, so it is held for approval.

The write endpoints, all for administrators and answering refusals with the
typed error `code` and an `issues` list of `{ code, path, fields, message }`:

| Endpoint | Does |
| --- | --- |
| `GET /api/v1/app/admin/monitors/options` | The step and assertion types, setting values, targets and modules the editor offers. |
| `GET /api/v1/app/admin/monitors/:id/definition` | The current definition and settings, and the pending version number. |
| `POST /api/v1/app/admin/monitors` | Creates a monitor (`name`, `target_id`, `definition`, `settings`). `422` with the refusals, for example `dry_run_required`. |
| `PATCH /api/v1/app/admin/monitors/:id` | Saves `settings` and/or a `definition`. The answer says whether the version is `held_for_approval`. |
| `POST /api/v1/app/admin/monitors/dry_run` | Queues a dry run of `definition` against `target_id` (`201`, read through the run endpoint). |
| `POST /api/v1/app/admin/monitors/:id/run_now` | Starts a manual run (`201`, or `409 run_in_flight`). |
| `POST /api/v1/app/admin/monitors/:id/disable` / `enable` | Disables (`reason`, optional ISO 8601 `until`) or enables the monitor. |
| `POST /api/v1/app/admin/monitors/:id/steps/:step_id/disable` / `enable` | The same for one step; a disable without `until` is held for approval. |
| `POST /api/v1/app/admin/monitors/:id/versions/:number/approve` / `reject` | Decides a pending version (`409` when it is not pending). |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/targets` | Lists, creates and edits targets. |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/modules` | Lists, creates and saves new versions of shared modules. |


## MCP tools

Chat agents that are administrators get twelve typed tools, all calling the
same rule service as the UI, so a change the UI accepts is a change a tool
accepts and the reverse. A refused call returns an error whose `code` and
`issues` list (`{ code, path, fields, message }`) are the typed reasons; branch
on the code, never on the message.

| Tool | Does |
| --- | --- |
| `monitor_list`, `monitor_show` | Read monitors (optional `query` and `state` filters) and one monitor with its current definition, incidents and the number of versions waiting for approval. |
| `monitor_runs` | With `monitor_id`: run history with step durations. With `run_id`: one run, dry runs included, with every step's typed outcome. |
| `monitor_targets` | Read targets; credentials appear by name only. |
| `monitor_dry_run` | Validates a `definition` for a `target_id` and queues a dry run. Read the result with `monitor_runs`. |
| `monitor_create`, `monitor_update` | Save a monitor or a new version. |
| `monitor_pause`, `monitor_resume` | Disable or enable a monitor, or one step with `step_id`; a pause needs a `reason` and may carry an ISO 8601 `until`. |
| `monitor_run_now` | Start a run outside the schedule. |
| `monitor_acknowledge` | Mark an open incident as known, with a `reason`. |
| `monitor_investigate` | Starts the investigation of an open incident (`incident_id`) after a confirmation card. Refuses with `incident_not_open`, `investigation_already_started` or `target_repository_unlinked`. |

Every write tool checks the change first, exactly as the editor does (the
definition is valid, scripts type-check, variables and credentials resolve and
a passing dry run of that definition exists), and refuses with a typed reason
before any confirmation card is shown. Only a change that passes gets a
confirmation card, and confirming it runs the same rule service again. A change
that loosens a check (removes an assertion or step, widens a deadline or
latency budget, relaxes a comparison, or disables a step without an expiry) is
saved as a pending version that needs operator approval, from the tool as from
the UI; the answer says `held_for_approval`. Pausing a monitor also asks its
in-flight runs to stop. Nothing a tool does creates a Job, Workflow, Step or
Run.


Two further tools exist only for the agent of an investigation Job:
`read_monitor_investigation_input` (the failing run's input by section, or one
artifact by `artifact_id`) and `submit_monitor_investigation` (see
[Investigations](#investigations)).

## Creating and editing monitors

Administrators create and change monitors in the UI. Every action goes to the
same rule service the MCP tools use, so the UI accepts exactly what a tool
would accept and refuses exactly what it would refuse. A refusal is shown as a
list of typed reasons, each at its place in the definition; a part of the
editor that is not valid JSON is reported before anything is sent.

- **New monitor** (`/admin/monitors/new`) and **Edit monitor**
  (`/admin/monitors/<id>/edit`, from the monitor page) hold the name, target,
  interval, after-deploy run, alert policy, notification channels and
  `product_regression` handling, then the **steps** and **teardown steps**. A
  step has an id, a type, an enabled state (with a reason and optional expiry
  when disabled), its config, assertions and extracts, typed as JSON because
  their shape depends on the type, and, for a `script` step, its TypeScript
  source. Steps can be added, removed and reordered. Shared module references
  and variables are edited as JSON below the steps.
- A **dry run** is required before a changed definition can be saved. **Run dry
  run** starts one against the target and shows the result in the run inspector
  layout (each step's outcome, expected and actual values, timings and
  evidence), updating as steps finish. The dry run counts only for the exact
  definition and target it ran: changing anything afterwards starts over and
  disables **Save** again. Changing only a monitor's settings needs no dry run.
- A change that **loosens a check** is saved as a pending version and does not
  take effect. The editor says so and the monitor keeps running its previous
  version. The monitor page lists the pending version under **Awaiting
  approval** with its diff and **Approve** and **Reject** buttons (a rejection
  takes an optional reason). Approving makes the version current; a version
  that is no longer pending, or no longer based on the current version, is
  refused.
- **Targets** (`/admin/monitors/targets`) creates and edits targets: the base
  URL, the allow-list of hosts (one per line; the base URL's host is always
  allowed), credential references (a short name mapped to a Credential Store
  credential chosen from a list of names; secrets are never shown) and the
  optional revision source (request and JSON path).
- **Shared modules** (`/admin/monitors/modules`) creates modules and saves new
  versions of a module's TypeScript source, which is type-checked first.
- **Controls** on the monitor page: **Run now** (refused with the run in the
  way when one is in flight), **Disable monitor** with a required reason and an
  optional expiry (it also asks an in-flight run to stop) and **Enable
  monitor**, and **Disable step** / **Enable step** on each step. A step
  disabled with an expiry is skipped until it expires; one disabled without an
  expiry loosens the check, so it is held for approval.

The write endpoints, all for administrators and answering refusals with the
typed error `code` and an `issues` list of `{ code, path, fields, message }`:

| Endpoint | Does |
| --- | --- |
| `GET /api/v1/app/admin/monitors/options` | The step and assertion types, setting values, targets and modules the editor offers. |
| `GET /api/v1/app/admin/monitors/:id/definition` | The current definition and settings, and the pending version number. |
| `POST /api/v1/app/admin/monitors` | Creates a monitor (`name`, `target_id`, `definition`, `settings`). `422` with the refusals, for example `dry_run_required`. |
| `PATCH /api/v1/app/admin/monitors/:id` | Saves `settings` and/or a `definition`. The answer says whether the version is `held_for_approval`. |
| `POST /api/v1/app/admin/monitors/dry_run` | Queues a dry run of `definition` against `target_id` (`201`, read through the run endpoint). |
| `POST /api/v1/app/admin/monitors/:id/run_now` | Starts a manual run (`201`, or `409 run_in_flight`). |
| `POST /api/v1/app/admin/monitors/:id/disable` / `enable` | Disables (`reason`, optional ISO 8601 `until`) or enables the monitor. |
| `POST /api/v1/app/admin/monitors/:id/steps/:step_id/disable` / `enable` | The same for one step; a disable without `until` is held for approval. |
| `POST /api/v1/app/admin/monitors/:id/versions/:number/approve` / `reject` | Decides a pending version (`409` when it is not pending). |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/targets` | Lists, creates and edits targets. |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/modules` | Lists, creates and saves new versions of shared modules. |


## MCP tools

Chat agents that are administrators get twelve typed tools, all calling the
same rule service as the UI, so a change the UI accepts is a change a tool
accepts and the reverse. A refused call returns an error whose `code` and
`issues` list (`{ code, path, fields, message }`) are the typed reasons; branch
on the code, never on the message.

| Tool | Does |
| --- | --- |
| `monitor_list`, `monitor_show` | Read monitors (optional `query` and `state` filters) and one monitor with its current definition, incidents and the number of versions waiting for approval. |
| `monitor_runs` | With `monitor_id`: run history with step durations. With `run_id`: one run, dry runs included, with every step's typed outcome. |
| `monitor_targets` | Read targets; credentials appear by name only. |
| `monitor_dry_run` | Validates a `definition` for a `target_id` and queues a dry run. Read the result with `monitor_runs`. |
| `monitor_create`, `monitor_update` | Save a monitor or a new version. |
| `monitor_pause`, `monitor_resume` | Disable or enable a monitor, or one step with `step_id`; a pause needs a `reason` and may carry an ISO 8601 `until`. |
| `monitor_run_now` | Start a run outside the schedule. |
| `monitor_acknowledge` | Mark an open incident as known, with a `reason`. |
| `monitor_investigate` | Starts the investigation of an open incident (`incident_id`) after a confirmation card. Refuses with `incident_not_open`, `investigation_already_started` or `target_repository_unlinked`. |

Every write tool checks the change first, exactly as the editor does (the
definition is valid, scripts type-check, variables and credentials resolve and
a passing dry run of that definition exists), and refuses with a typed reason
before any confirmation card is shown. Only a change that passes gets a
confirmation card, and confirming it runs the same rule service again. A change
that loosens a check (removes an assertion or step, widens a deadline or
latency budget, relaxes a comparison, or disables a step without an expiry) is
saved as a pending version that needs operator approval, from the tool as from
the UI; the answer says `held_for_approval`. Pausing a monitor also asks its
in-flight runs to stop. Nothing a tool does creates a Job, Workflow, Step or
Run.


Two further tools exist only for the agent of an investigation Job:
`read_monitor_investigation_input` (the failing run's input by section, or one
artifact by `artifact_id`) and `submit_monitor_investigation` (see
[Investigations](#investigations)).

## Creating and editing monitors

Administrators create and change monitors in the UI. Every action goes to the
same rule service the MCP tools use, so the UI accepts exactly what a tool
would accept and refuses exactly what it would refuse. A refusal is shown as a
list of typed reasons, each at its place in the definition; a part of the
editor that is not valid JSON is reported before anything is sent.

- **New monitor** (`/admin/monitors/new`) and **Edit monitor**
  (`/admin/monitors/<id>/edit`, from the monitor page) hold the name, target,
  interval, after-deploy run, alert policy, notification channels and
  `product_regression` handling, then the **steps** and **teardown steps**. A
  step has an id, a type, an enabled state (with a reason and optional expiry
  when disabled), its config, assertions and extracts, typed as JSON because
  their shape depends on the type, and, for a `script` step, its TypeScript
  source. Steps can be added, removed and reordered. Shared module references
  and variables are edited as JSON below the steps.
- A **dry run** is required before a changed definition can be saved. **Run dry
  run** starts one against the target and shows the result in the run inspector
  layout (each step's outcome, expected and actual values, timings and
  evidence), updating as steps finish. The dry run counts only for the exact
  definition and target it ran: changing anything afterwards starts over and
  disables **Save** again. Changing only a monitor's settings needs no dry run.
- A change that **loosens a check** is saved as a pending version and does not
  take effect. The editor says so and the monitor keeps running its previous
  version. The monitor page lists the pending version under **Awaiting
  approval** with its diff and **Approve** and **Reject** buttons (a rejection
  takes an optional reason). Approving makes the version current; a version
  that is no longer pending, or no longer based on the current version, is
  refused.
- **Targets** (`/admin/monitors/targets`) creates and edits targets: the base
  URL, the allow-list of hosts (one per line; the base URL's host is always
  allowed), credential references (a short name mapped to a Credential Store
  credential chosen from a list of names; secrets are never shown) and the
  optional revision source (request and JSON path).
- **Shared modules** (`/admin/monitors/modules`) creates modules and saves new
  versions of a module's TypeScript source, which is type-checked first.
- **Controls** on the monitor page: **Run now** (refused with the run in the
  way when one is in flight), **Disable monitor** with a required reason and an
  optional expiry (it also asks an in-flight run to stop) and **Enable
  monitor**, and **Disable step** / **Enable step** on each step. A step
  disabled with an expiry is skipped until it expires; one disabled without an
  expiry loosens the check, so it is held for approval.

The write endpoints, all for administrators and answering refusals with the
typed error `code` and an `issues` list of `{ code, path, fields, message }`:

| Endpoint | Does |
| --- | --- |
| `GET /api/v1/app/admin/monitors/options` | The step and assertion types, setting values, targets and modules the editor offers. |
| `GET /api/v1/app/admin/monitors/:id/definition` | The current definition and settings, and the pending version number. |
| `POST /api/v1/app/admin/monitors` | Creates a monitor (`name`, `target_id`, `definition`, `settings`). `422` with the refusals, for example `dry_run_required`. |
| `PATCH /api/v1/app/admin/monitors/:id` | Saves `settings` and/or a `definition`. The answer says whether the version is `held_for_approval`. |
| `POST /api/v1/app/admin/monitors/dry_run` | Queues a dry run of `definition` against `target_id` (`201`, read through the run endpoint). |
| `POST /api/v1/app/admin/monitors/:id/run_now` | Starts a manual run (`201`, or `409 run_in_flight`). |
| `POST /api/v1/app/admin/monitors/:id/disable` / `enable` | Disables (`reason`, optional ISO 8601 `until`) or enables the monitor. |
| `POST /api/v1/app/admin/monitors/:id/steps/:step_id/disable` / `enable` | The same for one step; a disable without `until` is held for approval. |
| `POST /api/v1/app/admin/monitors/:id/versions/:number/approve` / `reject` | Decides a pending version (`409` when it is not pending). |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/targets` | Lists, creates and edits targets. |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/modules` | Lists, creates and saves new versions of shared modules. |


## Creating and editing monitors

Administrators create and change monitors in the UI. Every action goes to the
same rule service the MCP tools use, so the UI accepts exactly what a tool
would accept and refuses exactly what it would refuse. A refusal is shown as a
list of typed reasons, each at its place in the definition; a part of the
editor that is not valid JSON is reported before anything is sent.

- **New monitor** (`/admin/monitors/new`) and **Edit monitor**
  (`/admin/monitors/<id>/edit`, from the monitor page) hold the name, target,
  interval, after-deploy run, alert policy, notification channels and
  `product_regression` handling, then the **steps** and **teardown steps**. A
  step has an id, a type, an enabled state (with a reason and optional expiry
  when disabled), its config, assertions and extracts, typed as JSON because
  their shape depends on the type, and, for a `script` step, its TypeScript
  source. Steps can be added, removed and reordered. Shared module references
  and variables are edited as JSON below the steps.
- A **dry run** is required before a changed definition can be saved. **Run dry
  run** starts one against the target and shows the result in the run inspector
  layout (each step's outcome, expected and actual values, timings and
  evidence), updating as steps finish. The dry run counts only for the exact
  definition and target it ran: changing anything afterwards starts over and
  disables **Save** again. Changing only a monitor's settings needs no dry run.
- A change that **loosens a check** is saved as a pending version and does not
  take effect. The editor says so and the monitor keeps running its previous
  version. The monitor page lists the pending version under **Awaiting
  approval** with its diff and **Approve** and **Reject** buttons (a rejection
  takes an optional reason). Approving makes the version current; a version
  that is no longer pending, or no longer based on the current version, is
  refused.
- **Targets** (`/admin/monitors/targets`) creates and edits targets: the base
  URL, the allow-list of hosts (one per line; the base URL's host is always
  allowed), credential references (a short name mapped to a Credential Store
  credential chosen from a list of names; secrets are never shown) and the
  optional revision source (request and JSON path).
- **Shared modules** (`/admin/monitors/modules`) creates modules and saves new
  versions of a module's TypeScript source, which is type-checked first.
- **Controls** on the monitor page: **Run now** (refused with the run in the
  way when one is in flight), **Disable monitor** with a required reason and an
  optional expiry (it also asks an in-flight run to stop) and **Enable
  monitor**, and **Disable step** / **Enable step** on each step. A step
  disabled with an expiry is skipped until it expires; one disabled without an
  expiry loosens the check, so it is held for approval.

The write endpoints, all for administrators and answering refusals with the
typed error `code` and an `issues` list of `{ code, path, fields, message }`:

| Endpoint | Does |
| --- | --- |
| `GET /api/v1/app/admin/monitors/options` | The step and assertion types, setting values, targets and modules the editor offers. |
| `GET /api/v1/app/admin/monitors/:id/definition` | The current definition and settings, and the pending version number. |
| `POST /api/v1/app/admin/monitors` | Creates a monitor (`name`, `target_id`, `definition`, `settings`). `422` with the refusals, for example `dry_run_required`. |
| `PATCH /api/v1/app/admin/monitors/:id` | Saves `settings` and/or a `definition`. The answer says whether the version is `held_for_approval`. |
| `POST /api/v1/app/admin/monitors/dry_run` | Queues a dry run of `definition` against `target_id` (`201`, read through the run endpoint). |
| `POST /api/v1/app/admin/monitors/:id/run_now` | Starts a manual run (`201`, or `409 run_in_flight`). |
| `POST /api/v1/app/admin/monitors/:id/disable` / `enable` | Disables (`reason`, optional ISO 8601 `until`) or enables the monitor. |
| `POST /api/v1/app/admin/monitors/:id/steps/:step_id/disable` / `enable` | The same for one step; a disable without `until` is held for approval. |
| `POST /api/v1/app/admin/monitors/:id/versions/:number/approve` / `reject` | Decides a pending version (`409` when it is not pending). |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/targets` | Lists, creates and edits targets. |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/modules` | Lists, creates and saves new versions of shared modules. |


## MCP tools

Chat agents that are administrators get twelve typed tools, all calling the
same rule service as the UI, so a change the UI accepts is a change a tool
accepts and the reverse. A refused call returns an error whose `code` and
`issues` list (`{ code, path, fields, message }`) are the typed reasons; branch
on the code, never on the message.

| Tool | Does |
| --- | --- |
| `monitor_list`, `monitor_show` | Read monitors (optional `query` and `state` filters) and one monitor with its current definition, incidents and the number of versions waiting for approval. |
| `monitor_runs` | With `monitor_id`: run history with step durations. With `run_id`: one run, dry runs included, with every step's typed outcome. |
| `monitor_targets` | Read targets; credentials appear by name only. |
| `monitor_dry_run` | Validates a `definition` for a `target_id` and queues a dry run. Read the result with `monitor_runs`. |
| `monitor_create`, `monitor_update` | Save a monitor or a new version. |
| `monitor_pause`, `monitor_resume` | Disable or enable a monitor, or one step with `step_id`; a pause needs a `reason` and may carry an ISO 8601 `until`. |
| `monitor_run_now` | Start a run outside the schedule. |
| `monitor_acknowledge` | Mark an open incident as known, with a `reason`. |
| `monitor_investigate` | Starts the investigation of an open incident (`incident_id`) after a confirmation card. Refuses with `incident_not_open`, `investigation_already_started` or `target_repository_unlinked`. |

Every write tool checks the change first, exactly as the editor does (the
definition is valid, scripts type-check, variables and credentials resolve and
a passing dry run of that definition exists), and refuses with a typed reason
before any confirmation card is shown. Only a change that passes gets a
confirmation card, and confirming it runs the same rule service again. A change
that loosens a check (removes an assertion or step, widens a deadline or
latency budget, relaxes a comparison, or disables a step without an expiry) is
saved as a pending version that needs operator approval, from the tool as from
the UI; the answer says `held_for_approval`. Pausing a monitor also asks its
in-flight runs to stop. Nothing a tool does creates a Job, Workflow, Step or
Run.


Two further tools exist only for the agent of an investigation Job:
`read_monitor_investigation_input` (the failing run's input by section, or one
artifact by `artifact_id`) and `submit_monitor_investigation` (see
[Investigations](#investigations)).

## Creating and editing monitors

Administrators create and change monitors in the UI. Every action goes to the
same rule service the MCP tools use, so the UI accepts exactly what a tool
would accept and refuses exactly what it would refuse. A refusal is shown as a
list of typed reasons, each at its place in the definition; a part of the
editor that is not valid JSON is reported before anything is sent.

- **New monitor** (`/admin/monitors/new`) and **Edit monitor**
  (`/admin/monitors/<id>/edit`, from the monitor page) hold the name, target,
  interval, after-deploy run, alert policy, notification channels and
  `product_regression` handling, then the **steps** and **teardown steps**. A
  step has an id, a type, an enabled state (with a reason and optional expiry
  when disabled), its config, assertions and extracts, typed as JSON because
  their shape depends on the type, and, for a `script` step, its TypeScript
  source. Steps can be added, removed and reordered. Shared module references
  and variables are edited as JSON below the steps.
- A **dry run** is required before a changed definition can be saved. **Run dry
  run** starts one against the target and shows the result in the run inspector
  layout (each step's outcome, expected and actual values, timings and
  evidence), updating as steps finish. The dry run counts only for the exact
  definition and target it ran: changing anything afterwards starts over and
  disables **Save** again. Changing only a monitor's settings needs no dry run.
- A change that **loosens a check** is saved as a pending version and does not
  take effect. The editor says so and the monitor keeps running its previous
  version. The monitor page lists the pending version under **Awaiting
  approval** with its diff and **Approve** and **Reject** buttons (a rejection
  takes an optional reason). Approving makes the version current; a version
  that is no longer pending, or no longer based on the current version, is
  refused.
- **Targets** (`/admin/monitors/targets`) creates and edits targets: the base
  URL, the allow-list of hosts (one per line; the base URL's host is always
  allowed), credential references (a short name mapped to a Credential Store
  credential chosen from a list of names; secrets are never shown) and the
  optional revision source (request and JSON path).
- **Shared modules** (`/admin/monitors/modules`) creates modules and saves new
  versions of a module's TypeScript source, which is type-checked first.
- **Controls** on the monitor page: **Run now** (refused with the run in the
  way when one is in flight), **Disable monitor** with a required reason and an
  optional expiry (it also asks an in-flight run to stop) and **Enable
  monitor**, and **Disable step** / **Enable step** on each step. A step
  disabled with an expiry is skipped until it expires; one disabled without an
  expiry loosens the check, so it is held for approval.

The write endpoints, all for administrators and answering refusals with the
typed error `code` and an `issues` list of `{ code, path, fields, message }`:

| Endpoint | Does |
| --- | --- |
| `GET /api/v1/app/admin/monitors/options` | The step and assertion types, setting values, targets and modules the editor offers. |
| `GET /api/v1/app/admin/monitors/:id/definition` | The current definition and settings, and the pending version number. |
| `POST /api/v1/app/admin/monitors` | Creates a monitor (`name`, `target_id`, `definition`, `settings`). `422` with the refusals, for example `dry_run_required`. |
| `PATCH /api/v1/app/admin/monitors/:id` | Saves `settings` and/or a `definition`. The answer says whether the version is `held_for_approval`. |
| `POST /api/v1/app/admin/monitors/dry_run` | Queues a dry run of `definition` against `target_id` (`201`, read through the run endpoint). |
| `POST /api/v1/app/admin/monitors/:id/run_now` | Starts a manual run (`201`, or `409 run_in_flight`). |
| `POST /api/v1/app/admin/monitors/:id/disable` / `enable` | Disables (`reason`, optional ISO 8601 `until`) or enables the monitor. |
| `POST /api/v1/app/admin/monitors/:id/steps/:step_id/disable` / `enable` | The same for one step; a disable without `until` is held for approval. |
| `POST /api/v1/app/admin/monitors/:id/versions/:number/approve` / `reject` | Decides a pending version (`409` when it is not pending). |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/targets` | Lists, creates and edits targets. |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/modules` | Lists, creates and saves new versions of shared modules. |


## MCP tools

Chat agents that are administrators get twelve typed tools, all calling the
same rule service as the UI, so a change the UI accepts is a change a tool
accepts and the reverse. A refused call returns an error whose `code` and
`issues` list (`{ code, path, fields, message }`) are the typed reasons; branch
on the code, never on the message.

| Tool | Does |
| --- | --- |
| `monitor_list`, `monitor_show` | Read monitors (optional `query` and `state` filters) and one monitor with its current definition, incidents and the number of versions waiting for approval. |
| `monitor_runs` | With `monitor_id`: run history with step durations. With `run_id`: one run, dry runs included, with every step's typed outcome. |
| `monitor_targets` | Read targets; credentials appear by name only. |
| `monitor_dry_run` | Validates a `definition` for a `target_id` and queues a dry run. Read the result with `monitor_runs`. |
| `monitor_create`, `monitor_update` | Save a monitor or a new version. |
| `monitor_pause`, `monitor_resume` | Disable or enable a monitor, or one step with `step_id`; a pause needs a `reason` and may carry an ISO 8601 `until`. |
| `monitor_run_now` | Start a run outside the schedule. |
| `monitor_acknowledge` | Mark an open incident as known, with a `reason`. |
| `monitor_investigate` | Starts the investigation of an open incident (`incident_id`) after a confirmation card. Refuses with `incident_not_open`, `investigation_already_started` or `target_repository_unlinked`. |

Every write tool checks the change first, exactly as the editor does (the
definition is valid, scripts type-check, variables and credentials resolve and
a passing dry run of that definition exists), and refuses with a typed reason
before any confirmation card is shown. Only a change that passes gets a
confirmation card, and confirming it runs the same rule service again. A change
that loosens a check (removes an assertion or step, widens a deadline or
latency budget, relaxes a comparison, or disables a step without an expiry) is
saved as a pending version that needs operator approval, from the tool as from
the UI; the answer says `held_for_approval`. Pausing a monitor also asks its
in-flight runs to stop. Nothing a tool does creates a Job, Workflow, Step or
Run.


Two further tools exist only for the agent of an investigation Job:
`read_monitor_investigation_input` (the failing run's input by section, or one
artifact by `artifact_id`) and `submit_monitor_investigation` (see
[Investigations](#investigations)).

## Creating and editing monitors

Administrators create and change monitors in the UI. Every action goes to the
same rule service the MCP tools use, so the UI accepts exactly what a tool
would accept and refuses exactly what it would refuse. A refusal is shown as a
list of typed reasons, each at its place in the definition; a part of the
editor that is not valid JSON is reported before anything is sent.

- **New monitor** (`/admin/monitors/new`) and **Edit monitor**
  (`/admin/monitors/<id>/edit`, from the monitor page) hold the name, target,
  interval, after-deploy run, alert policy, notification channels and
  `product_regression` handling, then the **steps** and **teardown steps**. A
  step has an id, a type, an enabled state (with a reason and optional expiry
  when disabled), its config, assertions and extracts, typed as JSON because
  their shape depends on the type, and, for a `script` step, its TypeScript
  source. Steps can be added, removed and reordered. Shared module references
  and variables are edited as JSON below the steps.
- A **dry run** is required before a changed definition can be saved. **Run dry
  run** starts one against the target and shows the result in the run inspector
  layout (each step's outcome, expected and actual values, timings and
  evidence), updating as steps finish. The dry run counts only for the exact
  definition and target it ran: changing anything afterwards starts over and
  disables **Save** again. Changing only a monitor's settings needs no dry run.
- A change that **loosens a check** is saved as a pending version and does not
  take effect. The editor says so and the monitor keeps running its previous
  version. The monitor page lists the pending version under **Awaiting
  approval** with its diff and **Approve** and **Reject** buttons (a rejection
  takes an optional reason). Approving makes the version current; a version
  that is no longer pending, or no longer based on the current version, is
  refused.
- **Targets** (`/admin/monitors/targets`) creates and edits targets: the base
  URL, the allow-list of hosts (one per line; the base URL's host is always
  allowed), credential references (a short name mapped to a Credential Store
  credential chosen from a list of names; secrets are never shown) and the
  optional revision source (request and JSON path).
- **Shared modules** (`/admin/monitors/modules`) creates modules and saves new
  versions of a module's TypeScript source, which is type-checked first.
- **Controls** on the monitor page: **Run now** (refused with the run in the
  way when one is in flight), **Disable monitor** with a required reason and an
  optional expiry (it also asks an in-flight run to stop) and **Enable
  monitor**, and **Disable step** / **Enable step** on each step. A step
  disabled with an expiry is skipped until it expires; one disabled without an
  expiry loosens the check, so it is held for approval.

The write endpoints, all for administrators and answering refusals with the
typed error `code` and an `issues` list of `{ code, path, fields, message }`:

| Endpoint | Does |
| --- | --- |
| `GET /api/v1/app/admin/monitors/options` | The step and assertion types, setting values, targets and modules the editor offers. |
| `GET /api/v1/app/admin/monitors/:id/definition` | The current definition and settings, and the pending version number. |
| `POST /api/v1/app/admin/monitors` | Creates a monitor (`name`, `target_id`, `definition`, `settings`). `422` with the refusals, for example `dry_run_required`. |
| `PATCH /api/v1/app/admin/monitors/:id` | Saves `settings` and/or a `definition`. The answer says whether the version is `held_for_approval`. |
| `POST /api/v1/app/admin/monitors/dry_run` | Queues a dry run of `definition` against `target_id` (`201`, read through the run endpoint). |
| `POST /api/v1/app/admin/monitors/:id/run_now` | Starts a manual run (`201`, or `409 run_in_flight`). |
| `POST /api/v1/app/admin/monitors/:id/disable` / `enable` | Disables (`reason`, optional ISO 8601 `until`) or enables the monitor. |
| `POST /api/v1/app/admin/monitors/:id/steps/:step_id/disable` / `enable` | The same for one step; a disable without `until` is held for approval, while enabling requires a passing dry run of the resulting definition that executed every enabled step. |
| `POST /api/v1/app/admin/monitors/:id/versions/:number/approve` / `reject` | Decides a pending version (`409` when it is not pending). |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/targets` | Lists, creates and edits targets. |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/modules` | Lists, creates and saves new versions of shared modules. |


## MCP tools

Chat agents that are administrators get twelve typed tools, all calling the
same rule service as the UI, so a change the UI accepts is a change a tool
accepts and the reverse. A refused call returns an error whose `code` and
`issues` list (`{ code, path, fields, message }`) are the typed reasons; branch
on the code, never on the message.

| Tool | Does |
| --- | --- |
| `monitor_list`, `monitor_show` | Read monitors (optional `query` and `state` filters) and one monitor with its current definition, incidents and the number of versions waiting for approval. |
| `monitor_runs` | With `monitor_id`: run history with step durations. With `run_id`: one run, dry runs included, with every step's typed outcome. |
| `monitor_targets` | Read targets; credentials appear by name only. |
| `monitor_dry_run` | Validates a `definition` for a `target_id` and queues a dry run. Read the result with `monitor_runs`. |
| `monitor_create`, `monitor_update` | Save a monitor or a new version. |
| `monitor_pause`, `monitor_resume` | Disable or enable a monitor, or one step with `step_id`; a pause needs a `reason` and may carry an ISO 8601 `until`. Resuming a step requires a passing dry run of the resulting definition that executed every enabled step. |
| `monitor_run_now` | Start a run outside the schedule. |
| `monitor_acknowledge` | Mark an open incident as known, with a `reason`. |
| `monitor_investigate` | Starts the investigation of an open incident (`incident_id`) after a confirmation card. Refuses with `incident_not_open`, `investigation_already_started` or `target_repository_unlinked`. |

Every write tool checks the change first, exactly as the editor does (the
definition is valid, scripts type-check, variables and credentials resolve and
a passing dry run of that definition exists), and refuses with a typed reason
before any confirmation card is shown. Only a change that passes gets a
confirmation card, and confirming it runs the same rule service again. A change
that loosens a check (removes an assertion or step, widens a deadline or
latency budget, relaxes a comparison, or disables a step without an expiry) is
saved as a pending version that needs operator approval, from the tool as from
the UI; the answer says `held_for_approval`. Pausing a monitor also asks its
in-flight runs to stop. Nothing a tool does creates a Job, Workflow, Step or
Run.


Two further tools exist only for the agent of an investigation Job:
`read_monitor_investigation_input` (the failing run's input by section, or one
artifact by `artifact_id`) and `submit_monitor_investigation` (see
[Investigations](#investigations)).

## Creating and editing monitors

Administrators create and change monitors in the UI. Every action goes to the
same rule service the MCP tools use, so the UI accepts exactly what a tool
would accept and refuses exactly what it would refuse. A refusal is shown as a
list of typed reasons, each at its place in the definition; a part of the
editor that is not valid JSON is reported before anything is sent.

- **New monitor** (`/admin/monitors/new`) and **Edit monitor**
  (`/admin/monitors/<id>/edit`, from the monitor page) hold the name, target,
  interval, after-deploy run, alert policy, notification channels and
  `product_regression` handling, then the **steps** and **teardown steps**. A
  step has an id, a type, an enabled state (with a reason and optional expiry
  when disabled), its config, assertions and extracts, typed as JSON because
  their shape depends on the type, and, for a `script` step, its TypeScript
  source. Steps can be added, removed and reordered. Shared module references
  and variables are edited as JSON below the steps.
- A **dry run** is required before a changed definition can be saved. **Run dry
  run** starts one against the target and shows the result in the run inspector
  layout (each step's outcome, expected and actual values, timings and
  evidence), updating as steps finish. The dry run counts only for the exact
  definition and target it ran: changing anything afterwards starts over and
  disables **Save** again. Changing only a monitor's settings needs no dry run.
- A change that **loosens a check** is saved as a pending version and does not
  take effect. The editor says so and the monitor keeps running its previous
  version. The monitor page lists the pending version under **Awaiting
  approval** with its diff and **Approve** and **Reject** buttons (a rejection
  takes an optional reason). Approving makes the version current; a version
  that is no longer pending, or no longer based on the current version, is
  refused.
- **Targets** (`/admin/monitors/targets`) creates and edits targets: the base
  URL, the allow-list of hosts (one per line; the base URL's host is always
  allowed), credential references (a short name mapped to a Credential Store
  credential chosen from a list of names; secrets are never shown) and the
  optional revision source (request and JSON path).
- **Shared modules** (`/admin/monitors/modules`) creates modules and saves new
  versions of a module's TypeScript source, which is type-checked first.
- **Controls** on the monitor page: **Run now** (refused with the run in the
  way when one is in flight), **Disable monitor** with a required reason and an
  optional expiry (it also asks an in-flight run to stop) and **Enable
  monitor**, and **Disable step** / **Enable step** on each step. A step
  disabled with an expiry is skipped until it expires; one disabled without an
  expiry loosens the check, so it is held for approval.

The write endpoints, all for administrators and answering refusals with the
typed error `code` and an `issues` list of `{ code, path, fields, message }`:

| Endpoint | Does |
| --- | --- |
| `GET /api/v1/app/admin/monitors/options` | The step and assertion types, setting values, targets and modules the editor offers. |
| `GET /api/v1/app/admin/monitors/:id/definition` | The current definition and settings, and the pending version number. |
| `POST /api/v1/app/admin/monitors` | Creates a monitor (`name`, `target_id`, `definition`, `settings`). `422` with the refusals, for example `dry_run_required`. |
| `PATCH /api/v1/app/admin/monitors/:id` | Saves `settings` and/or a `definition`. The answer says whether the version is `held_for_approval`. |
| `POST /api/v1/app/admin/monitors/dry_run` | Queues a dry run of `definition` against `target_id` (`201`, read through the run endpoint). |
| `POST /api/v1/app/admin/monitors/:id/run_now` | Starts a manual run (`201`, or `409 run_in_flight`). |
| `POST /api/v1/app/admin/monitors/:id/disable` / `enable` | Disables (`reason`, optional ISO 8601 `until`) or enables the monitor. |
| `POST /api/v1/app/admin/monitors/:id/steps/:step_id/disable` / `enable` | The same for one step; a disable without `until` is held for approval. |
| `POST /api/v1/app/admin/monitors/:id/versions/:number/approve` / `reject` | Decides a pending version (`409` when it is not pending). |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/targets` | Lists, creates and edits targets. |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/modules` | Lists, creates and saves new versions of shared modules. |


## MCP tools

Chat agents that are administrators get twelve typed tools, all calling the
same rule service as the UI, so a change the UI accepts is a change a tool
accepts and the reverse. A refused call returns an error whose `code` and
`issues` list (`{ code, path, fields, message }`) are the typed reasons; branch
on the code, never on the message.

| Tool | Does |
| --- | --- |
| `monitor_list`, `monitor_show` | Read monitors (optional `query` and `state` filters) and one monitor with its current definition, incidents and the number of versions waiting for approval. |
| `monitor_runs` | With `monitor_id`: run history with step durations. With `run_id`: one run, dry runs included, with every step's typed outcome. |
| `monitor_targets` | Read targets; credentials appear by name only. |
| `monitor_dry_run` | Validates a `definition` for a `target_id` and queues a dry run. Read the result with `monitor_runs`. |
| `monitor_create`, `monitor_update` | Save a monitor or a new version. |
| `monitor_pause`, `monitor_resume` | Disable or enable a monitor, or one step with `step_id`; a pause needs a `reason` and may carry an ISO 8601 `until`. |
| `monitor_run_now` | Start a run outside the schedule. |
| `monitor_acknowledge` | Mark an open incident as known, with a `reason`. |
| `monitor_investigate` | Starts the investigation of an open incident (`incident_id`) after a confirmation card. Refuses with `incident_not_open`, `investigation_already_started` or `target_repository_unlinked`. |

Every write tool checks the change first, exactly as the editor does (the
definition is valid, scripts type-check, variables and credentials resolve and
a passing dry run of that definition exists), and refuses with a typed reason
before any confirmation card is shown. Only a change that passes gets a
confirmation card, and confirming it runs the same rule service again. A change
that loosens a check (removes an assertion or step, widens a deadline or
latency budget, relaxes a comparison, or disables a step without an expiry) is
saved as a pending version that needs operator approval, from the tool as from
the UI; the answer says `held_for_approval`. Pausing a monitor also asks its
in-flight runs to stop. Nothing a tool does creates a Job, Workflow, Step or
Run.


Two further tools exist only for the agent of an investigation Job:
`read_monitor_investigation_input` (the failing run's input by section, or one
artifact by `artifact_id`) and `submit_monitor_investigation` (see
[Investigations](#investigations)).

## Creating and editing monitors

Administrators create and change monitors in the UI. Every action goes to the
same rule service the MCP tools use, so the UI accepts exactly what a tool
would accept and refuses exactly what it would refuse. A refusal is shown as a
list of typed reasons, each at its place in the definition; a part of the
editor that is not valid JSON is reported before anything is sent.

- **New monitor** (`/admin/monitors/new`) and **Edit monitor**
  (`/admin/monitors/<id>/edit`, from the monitor page) hold the name, target,
  interval, after-deploy run, alert policy, notification channels and
  `product_regression` handling, then the **steps** and **teardown steps**. A
  step has an id, a type, an enabled state (with a reason and optional expiry
  when disabled), its config, assertions and extracts, typed as JSON because
  their shape depends on the type, and, for a `script` step, its TypeScript
  source. Steps can be added, removed and reordered. Shared module references
  and variables are edited as JSON below the steps.
- A **dry run** is required before a changed definition can be saved. **Run dry
  run** starts one against the target and shows the result in the run inspector
  layout (each step's outcome, expected and actual values, timings and
  evidence), updating as steps finish. The dry run counts only for the exact
  definition and target it ran: changing anything afterwards starts over and
  disables **Save** again. Changing only a monitor's settings needs no dry run.
- A change that **loosens a check** is saved as a pending version and does not
  take effect. The editor says so and the monitor keeps running its previous
  version. The monitor page lists the pending version under **Awaiting
  approval** with its diff and **Approve** and **Reject** buttons (a rejection
  takes an optional reason). Approving makes the version current; a version
  that is no longer pending, or no longer based on the current version, is
  refused.
- **Targets** (`/admin/monitors/targets`) creates and edits targets: the base
  URL, the allow-list of hosts (one per line; the base URL's host is always
  allowed), credential references (a short name mapped to a Credential Store
  credential chosen from a list of names; secrets are never shown) and the
  optional revision source (request and JSON path).
- **Shared modules** (`/admin/monitors/modules`) creates modules and saves new
  versions of a module's TypeScript source, which is type-checked first.
- **Controls** on the monitor page: **Run now** (refused with the run in the
  way when one is in flight), **Disable monitor** with a required reason and an
  optional expiry (it also asks an in-flight run to stop) and **Enable
  monitor**, and **Disable step** / **Enable step** on each step. A step
  disabled with an expiry is skipped until it expires; one disabled without an
  expiry loosens the check, so it is held for approval.

The write endpoints, all for administrators and answering refusals with the
typed error `code` and an `issues` list of `{ code, path, fields, message }`:

| Endpoint | Does |
| --- | --- |
| `GET /api/v1/app/admin/monitors/options` | The step and assertion types, setting values, targets and modules the editor offers. |
| `GET /api/v1/app/admin/monitors/:id/definition` | The current definition and settings, and the pending version number. |
| `POST /api/v1/app/admin/monitors` | Creates a monitor (`name`, `target_id`, `definition`, `settings`). `422` with the refusals, for example `dry_run_required`. |
| `PATCH /api/v1/app/admin/monitors/:id` | Saves `settings` and/or a `definition`. The answer says whether the version is `held_for_approval`. |
| `POST /api/v1/app/admin/monitors/dry_run` | Queues a dry run of `definition` against `target_id` (`201`, read through the run endpoint). |
| `POST /api/v1/app/admin/monitors/:id/run_now` | Starts a manual run (`201`, or `409 run_in_flight`). |
| `POST /api/v1/app/admin/monitors/:id/disable` / `enable` | Disables (`reason`, optional ISO 8601 `until`) or enables the monitor. |
| `POST /api/v1/app/admin/monitors/:id/steps/:step_id/disable` / `enable` | The same for one step; a disable without `until` is held for approval. |
| `POST /api/v1/app/admin/monitors/:id/versions/:number/approve` / `reject` | Decides a pending version (`409` when it is not pending). |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/targets` | Lists, creates and edits targets. |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/modules` | Lists, creates and saves new versions of shared modules. |


## MCP tools

Chat agents that are administrators get twelve typed tools, all calling the
same rule service as the UI, so a change the UI accepts is a change a tool
accepts and the reverse. A refused call returns an error whose `code` and
`issues` list (`{ code, path, fields, message }`) are the typed reasons; branch
on the code, never on the message.

| Tool | Does |
| --- | --- |
| `monitor_list`, `monitor_show` | Read monitors (optional `query` and `state` filters) and one monitor with its current definition, incidents and the number of versions waiting for approval. |
| `monitor_runs` | With `monitor_id`: run history with step durations. With `run_id`: one run, dry runs included, with every step's typed outcome. |
| `monitor_targets` | Read targets; credentials appear by name only. |
| `monitor_dry_run` | Validates a `definition` for a `target_id` and queues a dry run. Read the result with `monitor_runs`. |
| `monitor_create`, `monitor_update` | Save a monitor or a new version. |
| `monitor_pause`, `monitor_resume` | Disable or enable a monitor, or one step with `step_id`; a pause needs a `reason` and may carry an ISO 8601 `until`. |
| `monitor_run_now` | Start a run outside the schedule. |
| `monitor_acknowledge` | Mark an open incident as known, with a `reason`. |
| `monitor_investigate` | Starts the investigation of an open incident (`incident_id`) after a confirmation card. Refuses with `incident_not_open`, `investigation_already_started` or `target_repository_unlinked`. |

Every write tool checks the change first, exactly as the editor does (the
definition is valid, scripts type-check, variables and credentials resolve and
a passing dry run of that definition exists), and refuses with a typed reason
before any confirmation card is shown. Only a change that passes gets a
confirmation card, and confirming it runs the same rule service again. A change
that loosens a check (removes an assertion or step, widens a deadline or
latency budget, relaxes a comparison, or disables a step without an expiry) is
saved as a pending version that needs operator approval, from the tool as from
the UI; the answer says `held_for_approval`. Pausing a monitor also asks its
in-flight runs to stop. Nothing a tool does creates a Job, Workflow, Step or
Run.


Two further tools exist only for the agent of an investigation Job:
`read_monitor_investigation_input` (the failing run's input by section, or one
artifact by `artifact_id`) and `submit_monitor_investigation` (see
[Investigations](#investigations)).

## Creating and editing monitors

Administrators create and change monitors in the UI. Every action goes to the
same rule service the MCP tools use, so the UI accepts exactly what a tool
would accept and refuses exactly what it would refuse. A refusal is shown as a
list of typed reasons, each at its place in the definition; a part of the
editor that is not valid JSON is reported before anything is sent.

- **New monitor** (`/admin/monitors/new`) and **Edit monitor**
  (`/admin/monitors/<id>/edit`, from the monitor page) hold the name, target,
  interval, after-deploy run, alert policy, notification channels and
  `product_regression` handling, then the **steps** and **teardown steps**. A
  step has an id, a type, an enabled state (with a reason and optional expiry
  when disabled), its config, assertions and extracts, typed as JSON because
  their shape depends on the type, and, for a `script` step, its TypeScript
  source. Steps can be added, removed and reordered. Shared module references
  and variables are edited as JSON below the steps.
- A **dry run** is required before a changed definition can be saved. **Run dry
  run** starts one against the target and shows the result in the run inspector
  layout (each step's outcome, expected and actual values, timings and
  evidence), updating as steps finish. The dry run counts only for the exact
  definition and target it ran: changing anything afterwards starts over and
  disables **Save** again. Changing only a monitor's settings needs no dry run.
- A change that **loosens a check** is saved as a pending version and does not
  take effect. The editor says so and the monitor keeps running its previous
  version. The monitor page lists the pending version under **Awaiting
  approval** with its diff and **Approve** and **Reject** buttons (a rejection
  takes an optional reason). Approving makes the version current; a version
  that is no longer pending, or no longer based on the current version, is
  refused.
- **Targets** (`/admin/monitors/targets`) creates and edits targets: the base
  URL, the allow-list of hosts (one per line; the base URL's host is always
  allowed), credential references (a short name mapped to a Credential Store
  credential chosen from a list of names; secrets are never shown) and the
  optional revision source (request and JSON path).
- **Shared modules** (`/admin/monitors/modules`) creates modules and saves new
  versions of a module's TypeScript source, which is type-checked first.
- **Controls** on the monitor page: **Run now** (refused with the run in the
  way when one is in flight), **Disable monitor** with a required reason and an
  optional expiry (it also asks an in-flight run to stop) and **Enable
  monitor**, and **Disable step** / **Enable step** on each step. A step
  disabled with an expiry is skipped until it expires; one disabled without an
  expiry loosens the check, so it is held for approval.

The write endpoints, all for administrators and answering refusals with the
typed error `code` and an `issues` list of `{ code, path, fields, message }`:

| Endpoint | Does |
| --- | --- |
| `GET /api/v1/app/admin/monitors/options` | The step and assertion types, setting values, targets and modules the editor offers. |
| `GET /api/v1/app/admin/monitors/:id/definition` | The current definition and settings, and the pending version number. |
| `POST /api/v1/app/admin/monitors` | Creates a monitor (`name`, `target_id`, `definition`, `settings`). `422` with the refusals, for example `dry_run_required`. |
| `PATCH /api/v1/app/admin/monitors/:id` | Saves `settings` and/or a `definition`. The answer says whether the version is `held_for_approval`. |
| `POST /api/v1/app/admin/monitors/dry_run` | Queues a dry run of `definition` against `target_id` (`201`, read through the run endpoint). |
| `POST /api/v1/app/admin/monitors/:id/run_now` | Starts a manual run (`201`, or `409 run_in_flight`). |
| `POST /api/v1/app/admin/monitors/:id/disable` / `enable` | Disables (`reason`, optional ISO 8601 `until`) or enables the monitor. |
| `POST /api/v1/app/admin/monitors/:id/steps/:step_id/disable` / `enable` | The same for one step; a disable without `until` is held for approval. |
| `POST /api/v1/app/admin/monitors/:id/versions/:number/approve` / `reject` | Decides a pending version (`409` when it is not pending). |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/targets` | Lists, creates and edits targets. |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/modules` | Lists, creates and saves new versions of shared modules. |


## MCP tools

Chat agents that are administrators get twelve typed tools, all calling the
same rule service as the UI, so a change the UI accepts is a change a tool
accepts and the reverse. A refused call returns an error whose `code` and
`issues` list (`{ code, path, fields, message }`) are the typed reasons; branch
on the code, never on the message.

| Tool | Does |
| --- | --- |
| `monitor_list`, `monitor_show` | Read monitors (optional `query` and `state` filters) and one monitor with its current definition, incidents and the number of versions waiting for approval. |
| `monitor_runs` | With `monitor_id`: run history with step durations. With `run_id`: one run, dry runs included, with every step's typed outcome. |
| `monitor_targets` | Read targets; credentials appear by name only. |
| `monitor_dry_run` | Validates a `definition` for a `target_id` and queues a dry run. Read the result with `monitor_runs`. |
| `monitor_create`, `monitor_update` | Save a monitor or a new version. |
| `monitor_pause`, `monitor_resume` | Disable or enable a monitor, or one step with `step_id`; a pause needs a `reason` and may carry an ISO 8601 `until`. |
| `monitor_run_now` | Start a run outside the schedule. |
| `monitor_acknowledge` | Mark an open incident as known, with a `reason`. |
| `monitor_investigate` | Starts the investigation of an open incident (`incident_id`) after a confirmation card. Refuses with `incident_not_open`, `investigation_already_started` or `target_repository_unlinked`. |

Every write tool checks the change first, exactly as the editor does (the
definition is valid, scripts type-check, variables and credentials resolve and
a passing dry run of that definition exists), and refuses with a typed reason
before any confirmation card is shown. Only a change that passes gets a
confirmation card, and confirming it runs the same rule service again. A change
that loosens a check (removes an assertion or step, widens a deadline or
latency budget, relaxes a comparison, or disables a step without an expiry) is
saved as a pending version that needs operator approval, from the tool as from
the UI; the answer says `held_for_approval`. Pausing a monitor also asks its
in-flight runs to stop. Nothing a tool does creates a Job, Workflow, Step or
Run.


Two further tools exist only for the agent of an investigation Job:
`read_monitor_investigation_input` (the failing run's input by section, or one
artifact by `artifact_id`) and `submit_monitor_investigation` (see
[Investigations](#investigations)).

## Creating and editing monitors

Administrators create and change monitors in the UI. Every action goes to the
same rule service the MCP tools use, so the UI accepts exactly what a tool
would accept and refuses exactly what it would refuse. A refusal is shown as a
list of typed reasons, each at its place in the definition; a part of the
editor that is not valid JSON is reported before anything is sent.

- **New monitor** (`/admin/monitors/new`) and **Edit monitor**
  (`/admin/monitors/<id>/edit`, from the monitor page) hold the name, target,
  interval, after-deploy run, alert policy, notification channels and
  `product_regression` handling, then the **steps** and **teardown steps**. A
  step has an id, a type, an enabled state (with a reason and optional expiry
  when disabled), its config, assertions and extracts, typed as JSON because
  their shape depends on the type, and, for a `script` step, its TypeScript
  source. Steps can be added, removed and reordered. Shared module references
  and variables are edited as JSON below the steps.
- A **dry run** is required before a changed definition can be saved. **Run dry
  run** starts one against the target and shows the result in the run inspector
  layout (each step's outcome, expected and actual values, timings and
  evidence), updating as steps finish. The dry run counts only for the exact
  definition and target it ran: changing anything afterwards starts over and
  disables **Save** again. Changing only a monitor's settings needs no dry run.
- A change that **loosens a check** is saved as a pending version and does not
  take effect. The editor says so and the monitor keeps running its previous
  version. The monitor page lists the pending version under **Awaiting
  approval** with its diff and **Approve** and **Reject** buttons (a rejection
  takes an optional reason). Approving makes the version current; a version
  that is no longer pending, or no longer based on the current version, is
  refused.
- **Targets** (`/admin/monitors/targets`) creates and edits targets: the base
  URL, the allow-list of hosts (one per line; the base URL's host is always
  allowed), credential references (a short name mapped to a Credential Store
  credential chosen from a list of names; secrets are never shown) and the
  optional revision source (request and JSON path).
- **Shared modules** (`/admin/monitors/modules`) creates modules and saves new
  versions of a module's TypeScript source, which is type-checked first.
- **Controls** on the monitor page: **Run now** (refused with the run in the
  way when one is in flight), **Disable monitor** with a required reason and an
  optional expiry (it also asks an in-flight run to stop) and **Enable
  monitor**, and **Disable step** / **Enable step** on each step. A step
  disabled with an expiry is skipped until it expires; one disabled without an
  expiry loosens the check, so it is held for approval.

The write endpoints, all for administrators and answering refusals with the
typed error `code` and an `issues` list of `{ code, path, fields, message }`:

| Endpoint | Does |
| --- | --- |
| `GET /api/v1/app/admin/monitors/options` | The step and assertion types, setting values, targets and modules the editor offers. |
| `GET /api/v1/app/admin/monitors/:id/definition` | The current definition and settings, and the pending version number. |
| `POST /api/v1/app/admin/monitors` | Creates a monitor (`name`, `target_id`, `definition`, `settings`). `422` with the refusals, for example `dry_run_required`. |
| `PATCH /api/v1/app/admin/monitors/:id` | Saves `settings` and/or a `definition`. The answer says whether the version is `held_for_approval`. |
| `POST /api/v1/app/admin/monitors/dry_run` | Queues a dry run of `definition` against `target_id` (`201`, read through the run endpoint). |
| `POST /api/v1/app/admin/monitors/:id/run_now` | Starts a manual run (`201`, or `409 run_in_flight`). |
| `POST /api/v1/app/admin/monitors/:id/disable` / `enable` | Disables (`reason`, optional ISO 8601 `until`) or enables the monitor. |
| `POST /api/v1/app/admin/monitors/:id/steps/:step_id/disable` / `enable` | The same for one step; a disable without `until` is held for approval. |
| `POST /api/v1/app/admin/monitors/:id/versions/:number/approve` / `reject` | Decides a pending version (`409` when it is not pending). |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/targets` | Lists, creates and edits targets. |
| `GET`, `POST`, `PATCH /api/v1/app/admin/monitors/modules` | Lists, creates and saves new versions of shared modules. |


## MCP tools

Chat agents that are administrators get twelve typed tools, all calling the
same rule service as the UI, so a change the UI accepts is a change a tool
accepts and the reverse. A refused call returns an error whose `code` and
`issues` list (`{ code, path, fields, message }`) are the typed reasons; branch
on the code, never on the message.

| Tool | Does |
| --- | --- |
| `monitor_list`, `monitor_show` | Read monitors (optional `query` and `state` filters) and one monitor with its current definition, incidents and the number of versions waiting for approval. |
| `monitor_runs` | With `monitor_id`: run history with step durations. With `run_id`: one run, dry runs included, with every step's typed outcome. |
| `monitor_targets` | Read targets; credentials appear by name only. |
| `monitor_dry_run` | Validates a `definition` for a `target_id` and queues a dry run. Read the result with `monitor_runs`. |
| `monitor_create`, `monitor_update` | Save a monitor or a new version. |
| `monitor_pause`, `monitor_resume` | Disable or enable a monitor, or one step with `step_id`; a pause needs a `reason` and may carry an ISO 8601 `until`. |
| `monitor_run_now` | Start a run outside the schedule. |
| `monitor_acknowledge` | Mark an open incident as known, with a `reason`. |
| `monitor_investigate` | Starts the investigation of an open incident (`incident_id`) after a confirmation card. Refuses with `incident_not_open`, `investigation_already_started` or `target_repository_unlinked`. |

Every write tool checks the change first, exactly as the editor does (the
definition is valid, scripts type-check, variables and credentials resolve and
a passing dry run of that definition exists), and refuses with a typed reason
before any confirmation card is shown. Only a change that passes gets a
confirmation card, and confirming it runs the same rule service again. A change
that loosens a check (removes an assertion or step, widens a deadline or
latency budget, relaxes a comparison, or disables a step without an expiry) is
saved as a pending version that needs operator approval, from the tool as from
the UI; the answer says `held_for_approval`. Pausing a monitor also asks its
in-flight runs to stop. Nothing a tool does creates a Job, Workflow, Step or
Run.


Two further tools exist only for the agent of an investigation Job:
`read_monitor_investigation_input` (the failing run's input by section, or one
artifact by `artifact_id`) and `submit_monitor_investigation` (see
[Investigations](#investigations)).

## Retention

A recurring purge, checked on the scheduler tick and run at most once an hour,
enforces two instance settings: step results are kept
`step_result_retention_days` (default 90) and artifacts (screenshots, bodies
and logs) `artifact_retention_days` (default 14). A run stays after its step
results are purged, so history and pass rates survive. A dry-run record that is
older than the step result retention is deleted with its results.
