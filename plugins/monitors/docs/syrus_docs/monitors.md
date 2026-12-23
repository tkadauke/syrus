# Monitors

The `monitors` plugin runs short deterministic checks against deployed apps and
starts an agent only when a confirmed failure needs investigating. It is
experimental and disabled by default, depends on Credential Store, and an admin
enables instance beta mode before opting into it from **Admin → Plugins**.

This part of the plugin holds the records and the rule service. Running
monitors, the scheduler and the UI arrive in later parts.

## Settings

Under **Admin → Plugins → Monitors**: `step_result_retention_days` (default 90)
and `artifact_retention_days` (default 14). They are recorded now and take
effect once monitor runs and their retention exist.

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
