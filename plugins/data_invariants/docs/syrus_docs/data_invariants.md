# Data Invariants

Data Invariants stores rules for finding inconsistent records. Each row returned
by a rule's read-only SQL represents one violation. This release stores
definitions and exposes a read-only inventory. It does not validate SQL for
execution, connect to targets, schedule checks, or create Jobs.

## Enable and inspect

Turn on instance beta mode, then enable Credential Store and Data Invariants
in **Admin → Plugins**. Both plugins are experimental and off by default.
Use an administrator bearer token with these GET endpoints.

- `/api/v1/admin/data_invariants/targets` lists IDs, names and adapters.
- `/api/v1/admin/data_invariants/rules` lists rule settings and target IDs.

The responses omit SQL, evaluation settings and credential handles. Agent
permissions for observation and management ask for each invocation. Enabling
the plugin does not add chat tools.

## Definitions

Choose the adapter explicitly. Use `syrus` for the local database without a
credential. For `mysql` or `postgresql`, reference an active Credential Store
record by numeric ID. Keep connection strings, usernames and passwords in
Credential Store. Never put secrets in SQL or names.

Rules start disabled. Save a version before enabling a rule. The highest
version number is current. To change SQL or the list of result columns that
identify a violation (`identity_columns`), add a version. Changing the following
settings leaves existing versions intact.

- Severity is `info`, `warning` (default), or `critical`.
- The interval defaults to 3,600 seconds. Execution limits default to
  5,000 milliseconds, 100 rows and 65,536 bytes. Each must be positive.
- Only named evidence columns are eligible for disclosure. The default empty
  list permits none. Wildcards and duplicate names are rejected.
- Leave Job policy unset for no filing. Use `root_cause` for preventing new
  violations or `remediation` for correcting existing data.

## Disable and remove

Disable Data Invariants to withdraw its permissions and block both endpoints.
Disabling preserves targets, rules and version history. Inspect ownership with
`bin/rails 'plugin:data[data_invariants]'`. For permanent removal, follow the
host's plugin uninstall and purge procedure. Purging the plugin's tables
does not delete credentials from Credential Store.
