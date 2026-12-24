# Monitors

The `monitors` plugin runs short deterministic checks against deployed apps and
starts an agent only when a confirmed failure needs investigating. It is
experimental and disabled by default, depends on Credential Store, and an admin
enables instance beta mode before opting into it from **Admin → Plugins**.

This part of the plugin holds the records, the rule service, and the runner
that executes monitor runs. The scheduler and the UI arrive in later parts.

## Settings

Under **Admin → Plugins → Monitors**: `runner_pool_size` (default 2, at most
32) is how many monitor runs one worker executes at the same time;
`step_result_retention_days` (default 90) and `artifact_retention_days`
(default 14) are recorded now and take effect once run retention exists.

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

A shared module is named source text with immutable numbered versions. A
definition lists the modules it uses; an unpinned reference is pinned to the
module's current version when saved. Running module code arrives with script
steps.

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
skipped count goes up by one. A manual, dry-run or confirmation run that finds
one in flight is refused with the run that is in the way.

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
