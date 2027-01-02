# Data Invariants

Data Invariants stores rules for finding inconsistent records. Each row returned
by a rule's read-only SQL represents one violation. Use the sidebar to manage rules and inspect checks against the local MySQL primary or external targets.
Enabled rules run on a schedule. Checks use saved SQL. Job filing is opt-in.

In **Go to…**, search **All** by rule name, pack prefix or numeric rule ID.
Each result opens a rule you can read and shows its database target. Packs
have no separate detail page.

## Invariant actions

With Data Invariants enabled, search Actions for **Invariant**. A matching
detail page supplies the current item. Otherwise choose an eligible item by
ID, or search for a database target or rule by name. A pack or a historical
version does not select a rule. If the selection changes, reopen the action
and check the name and ID before continuing.

- **New target** lets an administrator register a database. Use **Edit target**
  to rename one or change its connection. Review the reset before rebinding
  a target with rules.
- On a database target, **Preview rule** tests draft SQL without saving it.
  **New rule** tests and saves a first version.
- On a rule, **Test rule** checks a saved version. **Publish rule** tests and
  saves a new version while the active version stays unchanged. Press Escape
  in the confirmation to return to your draft. **Activate rule** lets you
  test a version, choose cursor handling and confirm activation.
- **Change schedule** sets the interval in seconds. **Disable rule** stops
  checks and preserves the cursor and open violations. **Run check** queues
  a manual check. Administrators can use **Cancel check** on a running attempt.
- On a violation, **Recheck violation** queues a check of the active rule
  when the identity still matches. **Classify violation** records a decision
  and reason without verifying a fix.
- **Edit job policy** opens the rule’s dedicated policy screen. For an eligible
  violation, **File corrective job** shows the repository, requested outcome
  and instructions for review before you confirm.

## Enable and inspect

Turn on instance beta mode, then enable Credential Store and Data Invariants
in **Admin → Plugins**. Both plugins are experimental and off by default.
Use an administrator bearer token with these GET endpoints.

- `/api/v1/admin/data_invariants/targets` lists IDs, names and adapters.
- `/api/v1/admin/data_invariants/rules` lists rule settings and target IDs.

The responses omit SQL, evaluation settings and credential handles. Agent
permissions for observation and management ask for each invocation. Chat agents can
read saved results when the plugin is enabled. Administrators can view all
rules. Other users need an explicit grant per rule for each resource below.
Each read checks current grants, even when repeating an approved request.
Approving an agent request cannot extend those grants. Coworkers also need
their own matching capability enabled. Workflow agents have no access.

| Resource | Chat tools |
| --- | --- |
| Rules | `list_data_invariant_rules`, `read_data_invariant_rule` |
| Checks | `list_data_invariant_checks`, `read_data_invariant_check` |
| Violations | `list_data_invariant_violations`, `read_data_invariant_violation` |
| Job links | `list_data_invariant_job_links` |

Pass `rule_id`, `check_id` or `violation_id` to the corresponding read tool.
Lists, version history and occurrence timelines return up to 20 entries by
default, newest IDs first. Set `limit` up to 50 and pass `next_before_id`
as `before_id` for another page. Wide results may return fewer entries to fit
the 64 KiB response limit. Continue until `next_before_id` is null. Filter checks by `rule_id` or
`rule_version_id`, violations by `rule_id`, and links by `rule_id` or `violation_id`.
Links include only Jobs visible to the user. Reads show failure codes,
cursor progress and masked evidence. They omit SQL, connection details,
raw cursor bounds, row identities and database messages.

## Rule actions in chat

Use numeric IDs. Every action requires `target_id`. For an existing rule,
include its `rule_id` on that target. Supply `version_id` for a saved test,
activation, disable, manual run or cursor reset. Names cannot select records.
All mutations require `confirm: true`. Approval applies to one
exact invocation.
Approval details show the cursor operation and `confirm_same_identity` when
supplied. They omit SQL and bind values.

View grants for saved results do not authorize actions.

Administrators have all actions. Other operators need separate target grants
for editing, testing, activation, running checks and changing cursors.
Except when disabling a rule or filing a Job, the credential must be in scope for the
operator and permit chat access. Operators with activation access can stop
checks even if the credential is missing or restricted to another surface.
Binding a connection does not change its credentials or grants. Coworkers and
workflow agents cannot use these actions.

| Tool | Required actions and inputs |
| --- | --- |
| `list_data_invariant_connections` | Requires the target’s connections grant. Lists authorized saved profiles for its engine. Pass `next_before_id` as `before_id` for another page. Chat requires agent access on the profile. |
| `bind_data_invariant_connection` | Pass the numeric `connection_id` and, for a replica pair, `replica_connection_id`. If `reset_required`, explain the impact on every rule and obtain explicit confirmation before sending `confirm_reset: true`. |
| `test_data_invariant_rule` | Test a saved version or pass a `draft` for a bounded read-only test. |
| `create_data_invariant_rule` | Edit and test. Pass `name` and `draft` to save an inactive first version. |
| `update_data_invariant_rule` | Edit and test. Pass the latest `expected_number` and a complete `draft`. For changed SQL or binds, set `confirm_same_identity` only after checking that the keys still identify the same violations. |
| `enable_data_invariant_rule` | Activate and test. Choose `operation` of `resume`, `full_reset` or `rewind`. The latter two require cursor access. Use `full_reset` for first activation. |
| `disable_data_invariant_rule` | Activation access. Stops checks for the active version. |
| `run_data_invariant_rule` | Run access. Queues a durable check of the enabled version. |
| `reset_data_invariant_cursor` | Cursor access. Stage `full_reset` or `rewind` for the next incremental scan while no checks are active. |

A rewind needs a completed `from_check_id` for the active version.
A draft contains `sql` and `identity_columns`. Optional fields include
`discriminator_column`, `parameters`, `pagination`, `cursor`, `consistency`
and `settings` for `evidence_columns`, `timeout_ms`, `max_rows` and `max_bytes`.
The target supplies the adapter. Tests return validation status, masked samples,
EXPLAIN counts and warning codes. They never save rules, checks, violations,
cursor changes or Jobs.

## Rule lifecycle

Open **Data Invariants** beside **Monitors** in the sidebar. Old Admin
bookmarks redirect after an access check. The app uses a signed-in browser
session under `/api/v1/app/data_invariants`. The administrator APIs above
retain their existing authentication.

- **Database targets** lists targets for visible rules and explicit target
  grants. Administrators can register an external target. In the target or
  latest rule editor, operators with the target’s **connections** grant can
  select saved profiles by ID. Check the label, engine, database and PostgreSQL
  schema. Leave the selection blank to rename only. The picker requires
  Data Invariants read access and works with DB Browser disabled. Only admins
  see the management link when DB Browser is enabled. Never enter login details.
- To replace an unavailable connection, select a new profile of the same
  engine. For a replica pair, choose distinct primary and replica IDs.
  After remapping, test a draft until you republish. Saved tests require
  the original read connection. If the target has rules,
  you also need edit, test, activate and cursor permissions. Confirming stops
  every rule on the target. History stays available. Open each latest version,
  review its SQL, then publish after a bounded test to start fresh violation
  identities. Explicitly activate with **Reset and scan all rows**. In chat,
  use `update_data_invariant_rule` followed by `enable_data_invariant_rule`
  with `operation: "full_reset"`. Syrus targets have no picker.
- Open a target to test a read-only SELECT. Enter comma-separated identity
  columns. Use JSON for keyset pagination and the incremental cursor, or
  `null` to omit either. For example, use `{"columns":["id"],"page_size":50}`
  and `{"strategy":"append_only","columns":["id"]}` with a direct integer
  projection. Put optional typed parameters, consistency and settings in
  the remaining JSON object. Quote large integer parameter values, for example
  `{"name":"minimum","type":"integer","value":"9007199254740993"}`, to keep
  every digit. Also quote large cursor settings such as `"overlap":"9007199254740993"`
  or `"reconcile_interval_seconds":"9007199254740993"`. The editor rejects
  unquoted integers outside the safe range.
  Inspect EXPLAIN counts and scan warnings before saving. The rule page also
  shows the plan and warnings after saving. Review indexes on filtering and
  ordering columns.
- **Rules** links to immutable versions. Open the latest version to edit.
  Rule view grants show settings. SQL and parameter values require edit
  access too. Saving requires edit and test access and gives the creator
  rule view access. Changing the schedule requires edit and activation access.
  For external targets, the credential must also allow the person changing
  the schedule to use it through the app, even if an administrator published the rule.
  Schedule editors also need the background read grant described below.
- **Check history** requires separate check view access per rule. Open a
  check to see its trigger, version, bounds, work, timing, deferrals and
  failure code. Cursor permission reveals bound values. An incomplete check
  has an unknown result even if it has already processed rows.

Non-admin operators use separate target grants for edit, activation, test,
run, cursor operations and connection management. Activation also requires
test access, and reset or rewind requires cursor access. The publisher must
retain run access for scheduled checks. App actions by non-admin users
require a credential available to that user on the `api` surface.
Workers recheck the original user's access.

In **Credential Store**, edit the credential for the saved connection and
choose **Data Invariants access**. New browser connections start with access
off. Choose **Preview only** to validate and preview rules. Choose
**Background checks** to also activate and run them. Save changes.
Background checks add the API surface to a restricted list and grant the shared
`database.scheduled_read` permission. Choosing **Off** removes both invariant
read permissions, including the shared scheduled grant. Review allowed
surfaces separately if you also want to remove API access. The setting
applies to every profile using that credential.

For external MySQL and PostgreSQL connections, explicitly grant the credential
the target host and the `data_invariants` tool on the initiating surface.
Activation and background execution also require `database.scheduled_read`
on the `api` surface. This includes manual checks, retries, resumes and
reconciliation. Browser write access and agent access grant neither permission.
Turning off DB Browser leaves checks available. Revoking the credential or
removing the profile blocks further checks and Job filing. Incomplete checks
remain unknown and cannot advance the cursor or resolve an episode.
Password rotation takes effect on the next lease and preserves the cursor.

Open a rule to see the active and latest saved versions.
A new rule is a draft. Publishing an edit leaves an enabled rule on its active
version. Choose the version and cursor action, then **Test and activate**.
Activation runs a fresh bounded draft test. An unsuccessful test of a different
candidate leaves the active version in place.

**Disable** suspends observation, scheduling and automatic Job eligibility.
Queued work stops immediately. Running checks stop at the next safe boundary,
even after a quick re-enable. Open violations remain open. The last completed
cursor, check history and versions remain available.

For automation, use these administrator endpoints under
`/api/v1/admin/data_invariants/rules/{id}`.

- `POST /disable` suspends an active rule.
- `POST /activate` takes a `version_id` from the rule inventory and an explicit
  `operation`. Choose `full_reset` for first activation, a changed identity,
  source or cursor, or a scan from the beginning. For a compatible incremental
  version, `resume` carries the last completed upper bound. Use `rewind` with
  `from_check_id` to replay from a completed interval of the previous active
  version at or before that bound. The rule applies the configured overlap.
  Run a normal check or wait for the schedule. A failed or cancelled scan
  leaves the decision pending until a successful interval commits.

An invalid rule suspends observation. The inventory includes `invalid_reason`
with a code and version ID, plus recovery instructions. For `schema_drift`,
restore the expected tables, columns, cursor types and comparison operators
or publish a corrected version. For `missing_credentials`, restore the target credential. For
`invalid_query`, correct the SQL and publish a new version. Test and activate
again to resume. A transient connection failure leaves the rule enabled.

## Running checks

The scheduler looks for due rules about once a minute. The first tick after
activation can schedule a check. Later ticks use the rule interval, skip
overlapping scheduled runs and add up to 30 seconds of random delay by default. Scheduled
checks use the operator who published that version. Activation requires
that operator to have run access and credential access in the original
publishing context. If that check fails, the active version stays in place.
The worker checks access again before running. Manual requests use
the requesting operator and leave the schedule unchanged.

Use an administrator bearer token with the following endpoints. Replace
`{id}` with a rule ID for creation and a check ID for inspection or cancellation.

- `POST /api/v1/admin/data_invariants/rules/{id}/checks` requests the active version.
- `GET /api/v1/admin/data_invariants/checks/{id}` returns progress and the outcome.
- `POST /api/v1/admin/data_invariants/checks/{id}/cancel` requests cancellation.
  A running statement may take until its timeout to stop.

Disabling the plugin stops queued checks immediately. In-flight checks stay
in `disabling` or `cancelling` with an unknown outcome and keep their target
slots until the worker stops or the check expires. Re-enabling the plugin
does not resume those checks, even if you switch it back on immediately.

A complete empty result is passing. Each returned row counts as one violation.
Queued, running, skipped, disabled, cancelled, failed and unavailable checks
all have an unknown outcome, even with zero violations. Counts cover completed
pages. Limits apply across the whole check. Checks read pages in one snapshot per attempt. PostgreSQL reports replica status
and the last replay time when available. The API omits cursor values and rows.

## Runtime limits and metrics

Each target defaults to one concurrent check, 20 queued checks and 60 new
check starts per rolling minute. A full queue skips new work. Set the pending
limit to zero to suspend admission. A busy target, a rate limit, workers
waiting for a local database connection or a failed replica lag check
defers the same check for 30–60 seconds. After three deferrals, continued
pressure skips it. You can cancel during backoff. Checks without progress
for 15 minutes expire on a later tick unless eligible for a keyset retry.
For queued checks, the 15 minutes start at the scheduled delivery time or
the last update, whichever comes later. Each lag probe uses a connection
attempt, so a lower connection limit can stop a check before all three
deferrals are used.

Set overrides in the target's `runtime_limits` object. For example,
`{"starts_per_minute":10,"pages":50,"check_ms":90000,"query_ms":2000}`
allows ten starts per minute and limits each check to 50 page attempts
and 90 seconds. Values are positive integers, except that `jitter_seconds`
may be zero.

| Setting | Default | Scope |
| --- | ---: | --- |
| `query_ms` | 60000 | One read, also capped by the rule timeout and remaining check time |
| `query_rows` | 10001 | Rows streamed by one read |
| `query_bytes` | 20971520 | JSON bytes streamed by one read |
| `check_ms` | 600000 | Elapsed time since first start, including retries |
| `statements` | 10010 | Read statements including clock, status, bounds and probes |
| `pages` | 10000 | Candidate page attempts |
| `rows` | 21000 | Streamed rows across reads, including probes and lookahead |
| `bytes` | 67108864 | Streamed JSON bytes across reads |
| `connections` | 4 | Connection attempts across the check, including replica lag probes |
| `starts_per_minute` | 60 | New checks per target |
| `jitter_seconds` | 30 | Maximum scheduling delay, capped at half the interval |
| `max_lag_seconds` | Off | Defer if lag exceeds this threshold or cannot be observed |

A single candidate query reads one page with one statement on one
connection. Session setup and cleanup do not count as reads. Rule row
and byte limits still apply separately to accepted candidates. Exceeding a
budget leaves the outcome unknown and preserves the last completed cursor.
Cancellation is checked between reads and during streaming. PostgreSQL
also checks for cancellation while waiting for a response, including during
session setup and replica observation. If the server stops responding, the
worker closes the connection at the earlier of the read and check deadlines.
A blocked MySQL call may take until its socket timeout to return.

To prefer a read replica, bind its saved connection alongside the primary
before publishing. Publication, tests and checks use the replica.
An unavailable replica never redirects work to the primary. Changing the
source requires a new version and identity reset. PostgreSQL reports the
replay position and age of the last replayed transaction when available.
An idle source can have an old replay timestamp even when caught up.
MySQL uses the executed log position and seconds behind source when the
login can read replica status. Avoid granting additional privileges solely
for telemetry.

The enabled plugin exports unlabeled gauges under `syrus_data_invariants_`
on `/metrics`. `checks_due` counts ready queued checks, `checks_running`
counts occupied slots and `checks_failed` counts failures and unavailable
checks over five minutes. `scan_lag_seconds` measures the oldest queued
delay and `cursor_age_seconds` measures the oldest last successful cursor
update among active versions. `violations_open` includes tolerated episodes.
`violations_recurring` counts open identities with a prior resolved episode.
`pages`, `rows`, `bytes`, `query_ms` and `deferrals` sum work on checks updated
in the last five minutes. Deferrals include queue pressure skips. These
gauges can include the same check across successive samples. No query
text, login, row values or cursor keys appear in metric labels.

## Violation history

Open **Data Invariants → Violations** at `/data_invariants/violations`.
Filter by status or search by identity number, episode number, rule ID,
visible rule name or decision reason. Bookmark the filtered URL to return
to it. The identity number is the first episode number for those keys.
A filter can contain up to 32 conditions, groups and negations combined,
including at most four negations.
Open an episode to compare masked snapshots, follow earlier or later
episodes, and see which targeted check or complete scan closed it.
Changes to hidden non-null values cannot be distinguished in these snapshots.

Viewing violations requires the rule's violation grant. Rule and check links
require their own grants. Job links require both link access and visibility
of the Job. The target's `acknowledge` grant lets you record one decision
with a reason per open episode. You can acknowledge it, waive it, accept
legacy data, or record a reported prevention change. A later episode for
the same identity flags recurrence after that report. Linking or finishing
a Job alone makes no claim about prevention.

**Recheck rule** requires the target's `run` grant and access to the active
credential. It requests a normal manual check of the enabled version.
A bounded check may not reach this identity. An inconclusive check leaves
the last known episode status intact. Disabling the rule or replacing its
identity generation suspends observation of the old identity.

Each committed page records one occurrence per detected violation for that
check. An interrupted check keeps earlier committed pages. A retry skips those
pages. An episode closes automatically only when a successful targeted read
or a complete scan of the current rule version confirms its absence. A fixed
cursor, an explicit SQL limit or a scan resumed across snapshots cannot
establish complete coverage. Failed, truncated, cancelled, disabled and
unavailable checks leave episodes open.

A violation stays in the same episode across repeated checks and compatible
rule edits. Its first detection, latest detection and count cover that episode.
Each occurrence keeps its own evidence snapshot. Only declared evidence
columns are included. Nulls remain null and every other value becomes
`[redacted]` before storage. Snapshots stop at 4,096 JSON bytes.

A waiver or acceptance of legacy data requires a reason. Further detections
still count and preserve that decision. Only verified absence ends the episode.
If the same violation returns, a new episode starts without the earlier waiver or acceptance.

## Upgrade external targets

Have an administrator run the external target migration in the plugin README.
The dry run reports target IDs and connection IDs. Ambiguous matches need
an explicit selection. For a legacy PostgreSQL login with no saved profile,
use `"create"` in its mapping slot to approve profile creation. Keep the
returned numeric ID for rollback. A missing, deleted or mismatched reader
connection blocks reads.
Migration keeps the original credential scope and does not enable agent access.
If the database source changed, reset identity and activate the new version
with a full cursor reset. Equivalent mappings preserve existing history and cursors.

## Register the local database after deployment

Deployment registers no target and starts no checks. The local adapter supports
a Rails MySQL primary over TCP. SQLite and socket-only configurations cannot
use this adapter.

1. Enable MySQL DB Browser alongside Credential Store and Data Invariants.
   Create a dedicated MySQL account with SELECT only on the columns the rules
   require. Use a different username from the Rails application. Check its
   effective grants, including roles.
2. Save one MySQL DB Browser connection for that reader. Match the Rails
   primary host, port (default 3306) and default database exactly. Leave writes
   disabled. Store the password in Credential Store and allow the registering
   administrator to use it through the admin surface.
3. Set `SYRUS_INVARIANTS_READER_CREDENTIAL_ID` to the numeric Credential Store
   ID on the web, worker and console processes and restart them. Keep the
   password out of this setting. The browser connection ID is a different number.
4. As that administrator, open **Data Invariants → Database targets**. Choose
   **Syrus**, enter a name and select **Save target**. If the option is absent,
   check the adapter, reader configuration, plugin states and credential access.
   No credential override is accepted on the target.
5. Open the target to test a query. The reader is checked again when queries
   run. A missing or mismatched reader blocks execution. Rails write credentials
   are never a fallback.

Bundled rule packs are opt-in. Each release has a positive version and a SHA-256
checksum. Loading a release checks its file and definitions. Installing it
samples the queries and stages saved versions as one transaction. A rule keeps
its target-scoped name `pack_id/rule_id` across releases. Repeating the same
release is safe. A changed checksum at the same version, a downgrade, removed
rule, conflicting manual edit or failed sample prevents installation. Review
the staged versions before activating each one. Existing active versions
continue running until explicitly replaced.

Each enabled plugin that owns database tables can contribute a versioned
MySQL pack named `plugin_<plugin name>`. For example, `plugin_monitors`
version 1 checks monitor runs and deployment events. Disabling or removing
the contributor blocks installation, activation and execution of its rules.
You can still inspect saved versions, checks and violations in Data Invariants.
Previously enabled rules can run again when the contributor returns.
The separate SQLite search indexes have offline checks only.

The optional compatibility bridge is off by default. To show existing
Data Invariants findings alongside the legacy monitor, set
`SYRUS_INVARIANT_MONITOR_BRIDGE=1` on the web processes and restart them.
It requires the enabled plugin and administrator access to violations.
The admin banner links to [Data Invariants](/data_invariants/violations).
The unfiltered `GET /api/v1/admin/invariants` includes a `data_invariants`
summary and up to 100 newest open episodes from enabled, valid rules on
the local Syrus target. The count covers all matching episodes. Waived
and accepted legacy findings are omitted. The compatibility API reports
informational findings as warnings. Use each episode's `details.path` to
inspect it with normal Data Invariants permissions.

The bridge reads stored results. It does not register a target, activate
checks, enable automatic Job filing or replace the legacy monitor. The
`only` and `job_id` filters continue to query legacy checks, and
`include_resolved=true` still returns legacy history. During comparison
both monitors may report the same problem. Review overlap, missed findings,
false positives and query load before deciding whether to change production
monitoring. To roll back, unset the variable and restart the web processes.
Both histories and the independent rule schedules remain intact.

The optional MySQL pack `syrus_relational` version 1 checks approval records,
unreleased locks, active work under terminal parents, idle Workflows,
running Jobs without active Workflows, failed or abandoned dependencies
and stranded landing ownership. Lock leaks and stalled landing lanes have
a 15-minute grace period. Blockers get one hour and idle work gets two
hours, extended to three days for a running Job whose last Workflow is
blocked. Terminal WorkUnit lock ownership is also reported immediately,
once per owner. Each rule requests a full scan every hour to catch changes
to related records.

Version 1 of `syrus_operational` for MySQL and
`syrus_operational_postgresql` for PostgreSQL checks for circular waits
lasting 15 minutes, repeated failures within an hour, provider outages
over the last 30 days, two hours without landing progress, and paused
rebases holding approved or landing Jobs for an hour. It also reports
reconciler events from the last 24 hours that formal proofs say should
never occur. Each successful complete scan can resolve missing identities.

Provider outages count failures and successes from the agentic steps
currently available on the target. Enabling or disabling a plugin can
change which runs count across the full 30-day window.

Use a database with the current Syrus schema. Refresh the landing queue
snapshot before checking branch capacity. Retry checks need three hours
of failure history written by upgraded workers to cover the full lookback.

## Definitions

Choose the adapter explicitly. Use `syrus` for the local MySQL primary with the
instance reader described above. For `mysql` or `postgresql`, enter the numeric ID
of a saved connection. Keep passwords in Credential Store. Never put secrets in SQL or names.

Save a version before activating a draft. Each publication records the exact SQL, adapter,
typed parameters, output columns, consistency, pagination, cursor and limits.
Edits append a version. A stale edit must be retried from the latest version.
The inventory endpoints remain read-only.

### Query contract

Publication requires a working read-only adapter. MySQL and PostgreSQL support
validation, including the local MySQL reader.
Use a unique output alias for each declared column. Return exactly the declared
identity, evidence and cursor columns, including when no rows match.

- Choose one or more ordered identity columns. Use nonblank text or integers
  that identify the same violation across runs. Keep evidence separate from
  identity, discriminator and cursor columns. Checks save cursor values to
  resume reads, so both fixed and incremental cursors reject evidence columns.
  If one record can have several distinct violations, declare a separate
  `discriminator_column` such as `field_id`. Apply the same identity rules to
  that column and include it in the pagination key.
  Reset identity when changing the columns, their order, observed types,
  adapter, credential reference or resolved source (host, port, database or
  username). A source change during validation invalidates the sample.
  Versions retain a fingerprint of the source without storing login details.
- For SQL or parameter edits, explicitly confirm that the same keys still
  identify the same violations or reset identity. For example, replacing
  `account_id AS id` with `owner_id AS id` requires a reset even if both
  columns are integers. Confirmation cannot override a detected identity or
  source change. A reset starts a new generation and preserves earlier versions
  for audit. Versions without a source fingerprint require a reset on edit.
- Declare parameters in placeholder order with a unique name, type and value.
  Use JSON integers, booleans and text, decimal strings, ISO dates or ISO
  timestamps with a time zone. Values may be null. Never include secrets.
- For a fixed starting point, pair each ascending cursor column
  with a matching parameter. Start with all nulls or a complete lower bound.
  Every returned cursor must advance strictly beyond the previous one.
- Choose statement consistency or require a snapshot across pages. Validation
  always reads the same snapshot twice. Each pass must fit the statement
  timeout, row count and combined JSON byte budget. Duplicate, null or
  changing identities invalidate the sample. An empty result validates the
  aliases but cannot establish identity types. Validation retains no sample rows.

### Keyset pagination

Omit `pagination` for a single read. To page by one key, use
`{"columns":["id"],"page_size":50}`. For a composite identity, a rule such as
`SELECT tenant_id, id FROM accounts WHERE owner_id IS NULL` can use
`{"columns":["tenant_id","id"],"page_size":50}`. Include every identity column
exactly once. Choose immutable, non-null signed 64-bit integer columns whose
combined values are unique. The first columns may repeat. The complete tuple
must increase strictly. Null, duplicate and out-of-order keys fail the check.

Use a single SELECT with direct key columns, optionally qualified or aliased
with AS. Omit subqueries, set operations, window functions, ORDER BY, LIMIT
and OFFSET. Offset pagination is rejected. Republish offset-based rules with
keyset settings before running them. The engine orders the keys ascending
and binds the page boundary and size. Page size must be between one and
the rule's row limit. The engine looks one row ahead to detect ties across
pages. Only committed rows count toward progress.

Pagination does not require an incremental cursor. The checkpoint belongs to
one check. Fixed parameters stay the same on each new check. With statement
consistency, a database interruption or worker timeout after a committed
page can trigger one automatic retry from the last committed key. The retry
keeps the remaining row and byte budgets. Its new snapshot can include inserts
ahead of the key. Inserts at or behind the key wait for a new check. Choose
snapshot consistency to require one snapshot throughout. Losing that snapshot
ends the check with an unknown outcome. Cancellation and disablement prevent
automatic resumption.

### Incremental selection

Omit a cursor strategy to keep reading the full rule result or to use fixed
parameters. To opt in, set `cursor` on the rule version. Use a single SELECT
with direct cursor columns and the same query restrictions as keyset pagination.
Leave the interval predicates to the engine. Pagination remains optional and
continues to order by immutable identity, even when timestamps change.

- Use `{"strategy":"append_only","columns":["id"],"overlap":20}` for an
  immutable, increasing signed 64-bit integer key. Before scanning, the
  database computes the maximum key in the rule result. The next check
  includes keys from that maximum minus 20 through the new maximum.
  With zero overlap it starts strictly after the previous maximum.
- Use `{"strategy":"updated_at","columns":["updated_at","id"],"overlap":60}`
  for mutable rows. Use a UTC timestamp updated on every relevant change
  and a stable signed 64-bit integer that breaks ties. The upper bound
  includes every tie at the target database's current time. The next check
  includes all ties starting 60 seconds before that time.

Cursor values must be non-null. Overlap defaults to zero. Size it for delayed
commits, replica lag and timestamp rounding. Changes further behind the
cursor need a rewind or reset. Repeated observations of the same identity
share a fingerprint within the rule's identity generation.

Before scanning candidates, each incremental check rechecks up to 100 open
identities, oldest detection first, against the original rule without cursor
bounds. This separate read uses the rule's timeout and byte limit and never
requests more identities than the row limit. It includes waived and accepted
episodes. A fix that prevents new bad writes leaves existing bad rows open.
An empty interval cannot close an untested episode. Row and byte progress
describe the candidate scan. The violation count includes confirmed older
rows, counting an identity seen in both reads once.

To also scan the entire rule daily, add `"reconcile_interval_seconds":86400`
to the cursor object. Use a positive integer in seconds. Omit it to disable
scheduled full scans. The first full scan is due immediately. Subsequent
`reconciliation` checks have their own schedule and use the rule's pagination
and limits without reading or advancing the incremental watermark. They can
discover historical rows missed by the incremental window. A full scan must
finish in one attempt to close absent episodes.

A reset starts without a lower bound. Only a completed check advances
the cursor. A second request while that version is active is skipped. Check
details include the strategy, operation, overlap and source check IDs under
`observations.cursor`. Bounds, page keys and fingerprints stay private.

Send one of these JSON bodies to the manual check endpoint.

- `{"operation":"resume"}` starts at the latest successful cursor. This is
  also the default for manual and scheduled checks.
- `{"operation":"resume","from_check_id":42}` continues a failed or unavailable
  statement-consistent check with a committed page. It keeps the original
  bounds, page progress and remaining budgets. A newer completed check
  invalidates this request.
- `{"operation":"rewind","from_check_id":42}` starts from a completed check's
  upper bound with the configured overlap.
- `{"operation":"full_reset"}` scans from the beginning to a fresh upper bound.
  Use it after a database clock correction or when the maximum key falls.
  Only a successful reset can move the cursor backward or clear it when
  an append-only result is empty.

References must belong to the current rule version. A failed rewind or reset
leaves the previous completed cursor intact.

### Draft tests

Internal draft tests run plain EXPLAIN and read the query twice on one
snapshot. They leave saved versions, activation, cursors, violations and Jobs
untouched. The inventory endpoints do not accept queries.

Each statement gets at most five seconds. Each read accepts at most 100 rows
and 65,536 JSON bytes, with smaller rule limits taking precedence. The plan
has a separate 100-row, 65,536-byte cap. A truncated test is incomplete.
Counts describe accepted rows from the first read. Up to five samples use
temporary identity labels and mask non-null evidence. The report omits SQL,
binds, raw plans and database diagnostics.

Missing budgets fail validation before planning. The report distinguishes SQL
syntax errors and missing tables or columns from connection failures. Tests
check for cancellation before EXPLAIN, before each read and while processing
results. An in-flight statement may take until its timeout to stop.

For a scan warning, check filter selectivity and indexes on filter and sort
columns. A full scan alone cannot prove an index is missing. Use an outer
ORDER BY starting with the ascending cursor or unique identity columns.
Matching samples only establish the order observed during the test. For an
unsupported feature, check the target server version and SQL dialect.

### Settings

- Severity is `info`, `warning` (default), or `critical`.
- The interval defaults to 3,600 seconds. Execution limits default to
  5,000 milliseconds, 100 rows and 65,536 bytes. Positive limits are capped at 60,000 milliseconds,
  10,000 rows and 10 MiB per pass.
- Up to 32 named evidence columns are eligible for disclosure. The default empty
  list permits none. Wildcards and duplicate names are rejected.

### Job policy

Open a rule at `/data_invariants` and use **Job policy**. Policies start
disabled, including rules with older intent settings. Administrators and
operators with rule visibility and the target’s `manage_job_policy` grant
can configure them. You need write access to the current and proposed
repositories. Viewing, editing or running a check alone grants no authority
to set a policy.

**Manual** requires an active repository, an operator prompt (up to 4,096
bytes), a requested outcome, a violation limit (1–50) and an evidence budget
(128–16,384 JSON bytes). Choose `investigate`, `prevent_future_instances`,
`repair_existing_instances` or `prevent_and_repair`. Templates can use
`{{rule}}`, `{{version}}` and `{{requested_outcome}}`.

**Automatic** also requires a detection count (1–10,000), minimum age
(0–31,536,000 seconds), grouping by rule or violation, cooldown
(1–31,536,000 seconds) and maximum active Jobs (1–100). Eligibility
requires an enabled, valid rule and continuing authority for the operator
who saved the policy, including the target’s `file_job` grant and permission
to view the rule’s violations. Each retry checks these permissions again. Disabling
the policy clears its settings.

Each new link preserves the operator’s request, rendered prompt, rule
version, violation IDs and masked evidence. Linked Jobs show the requested
outcome. Only later observations can establish what changed.

On a rule or open violation under `/data_invariants`, choose **File Job**,
review the episode, destination, requested outcome and full instructions
for a new Job, then confirm. Reusing a Job keeps its original instructions.
You need the target’s `file_job` grant, access to the rule and violations,
and write access to the active destination repository. The rule view offers
the first eligible unlinked episode. Open a violation to select a specific one.
In chat, call `file_data_invariant_job` with `target_id`, `rule_id` and
`violation_id` for a preview. Show the operator the `rendered_prompt` as text
for review. After operator approval, repeat with the
returned `confirmation` and `confirm: true`. Changes to the policy, active
version or rendered prompt require a fresh preview. You can retry a failed submission.

Automatic filing counts completed checks of the active version and skips
episodes with a recorded disposition. A failed filing is retried on the
maintenance tick. Episodes in the same group share one active Job for the
same requested outcome. The prompt includes a bounded sample. Later links
preserve the original instructions. Automatic filing waits for the cooldown
after completion and respects the rule’s active Job limit. A continuing
episode alone never triggers another Job for that request.

Close the rule’s open Jobs before switching destination repositories.
Reopening a Job clears its displayed completion and recurrence. The next
closure starts a fresh cooldown. If a Job reopens in a former destination,
its group waits until that Job closes. Other groups can still file within
the active Job limit. If a reopened Job and its successor are both open,
both count toward the limit. New episodes still attach to the current
Job for their group even when the limit is reached.

Use `list_data_invariant_job_links` with an optional `rule_id` or
`violation_id`. Both the link grant and Job visibility are required.
Closing or merging a prevention Job can leave historical data open.
Each link shows whether an authoritative check confirmed resolution and
whether a new episode appeared in the group after completion. A repeated
sighting of the same open episode is not a recurrence. Absence of a new
episode does not prove prevention.

## External database access

Use a dedicated login with SELECT only on the tables or views needed by
the rule. Prefer a replica. Withhold administrative, file, temporary table,
routine execution and write privileges. Check inherited grants, including
PostgreSQL PUBLIC privileges. Only use trusted schemas, views, types and
functions. Read-only transactions cannot prevent every external side effect
of server extensions or stored code.

- For external MySQL, use DB Browser to configure a connection with a default
  database and a Credential Store password. Reference its saved connection ID. Use a server supporting `max_execution_time`. The browser's
  write option never enables writes for invariants. For chat, enable agent
  access on the connection and grant `data_invariants` on the credential for the host and chat surface.
- For a saved DB Browser PostgreSQL connection, use verified TLS and only
  the public schema. The credential must explicitly allow the connection host,
  the `data_invariants` tool and the intended surface if surfaces are restricted.
  Browser permissions alone do not grant access. Chat also requires agent access.
- For existing PostgreSQL targets, the upgrade binds a saved connection
  to the original `data_invariants.postgresql` credential. The profile must
  match the original endpoint and use only the public schema. Set
  safe metadata `host` and optionally `port` (default 5432). Restrict
  `allowed_hosts` to that host. Store a JSON object with string fields
  `database`, `username` and `password` in the encrypted payload.
  Use a database name containing letters, digits, underscores or hyphens.
  Allow the `data_invariants` tool for the surfaces you use, `admin`, `api` or `chat`. Configure a trusted libpq root certificate for full TLS hostname
  verification. Schema inspection uses the public schema.

Use MySQL 8 with server-side statement timeouts or PostgreSQL with verified
TLS. MariaDB and SQLite are outside the external target test matrix. For
PostgreSQL, allow CONNECT to the selected database and USAGE on `public`.
Grant SELECT only on the required objects. Keep CREATE and TEMPORARY out
of the reader's effective grants. The local Syrus registration stays separate
and takes no external connection ID.

Test each rule on representative rows before activation. Some MySQL client
libraries cannot stream variable-length results from prepared statements.
If a rule with text evidence reports an unavailable result, try a bounded
preview with integer IDs alone. An unavailable result cannot prove resolution.

The adapters accept one SELECT,
including SELECT-based CTEs, with positional `?` parameters. Use binds for
text, integers, decimals, dates, timestamps and booleans. Omit comments,
quoted identifiers and trailing semicolons. Only a limited set of built-in
functions is accepted. Each operation uses a fresh read-only transaction
with a statement timeout of 1–60,000 milliseconds (default 5,000).
Query audit log entries record target and user IDs, operation, outcome,
row count and elapsed time. They omit SQL, parameters, rows and driver errors.

For ascending cursors, use non-null finite numbers, dates or timestamps.
Each component of a composite key must keep the same type across rows.
Text keys are rejected because comparison depends on the database collation.
Text remains available in parameters and result columns.

## Disable and remove

Disable Data Invariants to withdraw its permissions and block the endpoints.
Disabling preserves targets, rules and version history. Inspect ownership with
`bin/rails 'plugin:data[data_invariants]'`. For permanent removal, follow the
host's plugin uninstall and purge procedure. Purging the plugin's tables
does not delete credentials from Credential Store.
