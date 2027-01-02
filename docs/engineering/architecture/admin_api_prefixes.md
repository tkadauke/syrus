# Admin API Prefix Ownership

Syrus has two admin API prefixes because the admin React UI and external
operator tooling grew at different speeds. They are not interchangeable.

## Rule

`/api/v1/admin/*` is the operator and automation API. It is token-only,
inherits from `ActionController::API`, returns JSON-only payloads, uses
uniform `{ error: { code, message } }` errors, supports bad-token rate
limiting, and should prefer external-reference lookup parameters such as
`repo=owner/name`, `issue_number`, and `pr_number` when a caller may not know a
database ID.

`/api/v1/app/admin/*` serves the admin UI inside the authenticated app. It is
session-or-token authenticated through the app API stack, has CSRF/session
semantics, and may return page-shaped payloads built around React components:
filter trees, sort descriptors, pagination metadata, sidebar counts, and
control schemas. Admin-only mutations that are only launched from in-app
operator screens, such as stuck-Job repair buttons or Job detail controls,
belong here rather than under the user-facing `/api/v1/app/*` paths.

New externally scriptable operator capabilities belong under
`/api/v1/admin/*`. New admin-screen data fetches or mutations that exist only
to drive React UI state belong under `/api/v1/app/admin/*`. If the same
capability needs both consumers, expose it deliberately on both prefixes and
keep the payload/auth contract for each consumer explicit.

The Recovery dialogs in Job detail and Chat settings use
`POST /api/v1/app/admin/recovery/preview` to review a specific target and
`POST /api/v1/app/admin/recovery/submit` to submit the signed review. These
UI endpoints preserve the owning repair workflow's confirmation requirements.

The plugin convergence read and local-quarantine recovery action are UI-only
app-admin routes. Desired-state inspection and apply remain token-authenticated
operator API operations under `/api/v1/admin/*` for automation.

The Actions menu and its protected admin screens use
`/api/v1/app/admin/release_operations/*` to review selections, stage or
discard plugin changes, cancel image builds, manage macOS worker releases
and drains, and update coworker base releases. These UI requests bind the
acting administrator to the account that opened Actions and recheck selected
targets. The separate operator API remains the entry point for automation.

The macOS worker updater routes under `/api/v1/app/admin/macos_worker_update`
(desired release, status reports, and the release artifact download) are
machine-credential surfaces for the Mac updater's scoped token, alongside the
operator-driven drain controls. Publishing and activating a release, and
reading rollout status, are deploy automation and live on the operator API at
`/api/v1/admin/macos_worker_releases`.

The packaged-plugin installer routes are app-admin surfaces. The registry
catalog and registry-source management endpoints are page-shaped operations
used by the administrator browser. The remaining installer routes are shared
by the administrator page and the built-in CLI, which uses the authenticated
app API; they stage uploads, registry or stored releases, removals,
confirmations, and lockfile transfers. The installer applies the revision
reviewed on the Plugins screen. Automated fleet-wide application uses the
token-only operator API.

`POST /api/v1/admin/pending_actions/invoke` is the generic operator
automation bridge for `PendingActions` operations. The request names an
`action_key`, a JSON `payload`, and a required `reason`; the API call itself is
the confirmation, so the operation runs synchronously after validation and
records an `AdminAction` audit row with the acting user, payload, reason, and
result. Validation failures and operation-raised `ArgumentError`s return
client errors, not server errors. Actions that intrinsically require a chat
session or persisted `ChatPendingAction` record are rejected before execution
instead of being reported as successfully invoked.

Plugin-declared admin API routes follow the same rule. A plugin route intended
for operator automation should declare the `/api/v1/admin/*` prefix; a plugin
route intended only for the in-app admin UI should declare the
`/api/v1/app/admin/*` prefix. Static form metadata such as the MySQL browser's
credential-scope options is a UI-shaped app-admin endpoint, not an operator API.
Connected-account provider configuration follows the same pattern: its read and
update endpoints exist only to drive the plugin's in-app administrator form.
The local-backup inventory, validation, pinning, deletion, download, and manual
creation routes likewise exist only to drive its in-app administrator page.
The Monitors list, in-flight, run-inspector, run-again and artifact routes exist
only to drive its in-app administrator page; live run progress arrives over the
plugin's admin-only Action Cable channel.

Data Invariants exposes token-only operator automation under
`/api/v1/admin/data_invariants`. Administrators can list targets and rules,
activate or disable a rule, start a manual check, inspect its progress and outcome,
and request cancellation. The administrator-only session routes for listing,
activating and disabling rules remain at `/api/v1/app/admin/data_invariants/rules`.
Both admin APIs omit SQL and credentials. The sidebar at `/data_invariants`
uses separate session routes at `/api/v1/app/data_invariants` with per-rule
read grants and per-target actions. Only editors can retrieve SQL.

The Monitors deploy announcement, `POST /api/v1/admin/monitors/targets/:id/deploys`,
is token-only operator automation: a deploy pipeline calls it with an
administrator's API token to record a deploy of a target and start its
after-deploy monitors. It has no in-app counterpart; the UI shows the recorded
deploys through the page-shaped Monitors endpoints.

The delivery-flow export routes are token-only operator automation for
external dashboards that keep their own copy of Syrus' history, such as a
sitehost schedule polling with an administrator token.
`GET /api/v1/admin/flow_export/:dataset` (core) serves repositories, Jobs, Job
lifecycle spans derived from state transitions, and Runs;
`GET /api/v1/admin/test_insights/runs` (test_insights) serves test-suite runs;
and `GET /api/v1/admin/metrics_dashboard/samples` (metrics_dashboard) serves
recorded samples rolled up into five-minute buckets. They are read-only,
bounded by an id or time window per request, and return compact rows in a
declared column order with epoch-second times. Each plugin exports only its own
tables, so the core endpoint stays free of plugin data.

Provider probe creation and result lookup under
`/api/v1/admin/provider_probes` are token-only operator automation. They start
a provider diagnostic on a worker with the requested operating system and
return its typed result; they do not serve an in-app admin page.

The development-only permission factory-reset preview and confirmation routes
are intentionally app-admin-only. They drive the Syrus Dev Permission Model
screen, including its count digest and typed whole-instance confirmation, and
are not a general automation interface.

The generated endpoint inventory lives in
`docs/engineering/architecture/admin_api_catalog.md`; update it with
`bin/surface-catalogs` after route changes.

Capability-surface review lives in `Admin::CapabilitySurfaceRegistry`. It
tracks MCP tools, PendingAction-backed operations, and fixed route-backed
capabilities whose ownership matters even though they are not PendingActions.
Personal API tokens are one such fixed capability: users mint, rotate, and
revoke them through the user API, the CLI consumes them as Bearer tokens, the
admin API does not manage them, and MCP uses scoped invocation credentials
instead.

The user-facing `/api/v1/app/*` namespace must not grow new inline admin
refusal checks. If an endpoint is admin-only, put it under one of the admin
prefixes. The reviewed exceptions are limited to non-migration compatibility
cases such as the maintenance-task sidebar returning an empty badge payload for
non-admin users and the legacy Job lifecycle timeline endpoint.

## Current reviewed overlap

These capabilities currently exist on both prefixes and should not be expanded
without a deliberate migration choice:

- activity
- backend exceptions
- browser errors
- console controls
- Job dependency override and force-fail controls for in-app repair screens
- MCP tool usage
- overview and stuck queues
- permission parity diagnostics
- plugin enablement/configuration
- plugin desired-state convergence (the UI reads the page-shaped convergence
  payload; operator automation reads desired state and applies changes)
- process inventory and kill
- provider-routing hold release
- queue introspection and stale-run reaping
- reconciler activity
- runtime-image health and safe reconciliation (the in-app surface additionally
  offers a session-authenticated CSV audit download)
- restart
- run transcripts, including lazy full-event reads for oversized event bodies
- users
- worker health

The architecture spec snapshots the current core Rails routes and plugin route
metadata on both prefixes. Adding, removing, or moving an admin endpoint must
update that reviewed list so route changes cannot quietly increase the split.

## Gaps implied by the rule

The token-only operator API is missing these existing app-admin capabilities:

- WorkUnit diagnostics;
- settings and secret clearing;
- feature flags;
- retention settings and archive downloads;
- coworker environment policy;
- invitations;
- maintenance tasks;
- macOS worker rollout controls;
- platform polling;
- GitHub App installation diagnostics;
- plugin pages, plugin services, and plugin detail pages;
- Kubernetes and MySQL browser surfaces contributed by plugins.

The in-app admin API is missing these existing operator/API-oriented
capabilities:

- Jobs;
- Epics;
- Runs and run artifacts;
- Chats and raw chat transcripts;
- Workflows and workflow control;
- version and live instance metadata;
- scheduled-task surfaces;
- terminal sessions;
- design docs;
- test insights.

Moving or filling these gaps is migration work. Do not migrate endpoints as
part of unrelated feature work; add the new endpoint to the prefix that owns
its consumer, then sequence compatibility or parity separately.

## Token API payload controls

Token-only admin endpoints keep expensive diagnostics opt-in. Job details
return at most the latest three workflows unless `workflows=latest` or a
numeric limit is supplied; workflow artifacts and classifier inputs require
`verbose=1`. `GET /api/v1/admin/jobs?fields=min` omits mergeability,
emergency-landing, and provenance details. Run diffs and logs require the
corresponding `include=diff,logs` values.

Epic details accept `jobs=false`, cap descriptions at 4,000 bytes by default,
and expose one canonical `owner` object. Chat details cap attachments,
bookmarks, and proposals to their first 50 records and expose their totals;
`related_per` may raise that bound to 100. Message bodies can be bounded with
`content_max`, and `tool_results=false` omits tool-result bodies. Worker health
raw metrics require `include_raw_metrics=true`, while permission-parity grouped
summaries require `summary=1`.
