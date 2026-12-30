# Bundled Data Invariants rules

## Verify shared readers locally

Use an isolated runner with the project bundle, Rails test database, MySQL 8
server, PostgreSQL server tools, native client libraries and OpenSSL. Run as
an unprivileged user from the repository root. Set `MYSQL_BASE` to the MySQL
prefix containing `sbin/mysqld` and `PG_BIN` to the directory containing
`initdb` if they differ from `/usr` and `pg_config --bindir`.

```sh
RAILS_ENV=test bin/rails db:test:prepare
plugins/mysql_db_browser/spec/native-smoke plugins/data_invariants/spec/native_connections.rb
bin/test-e2e --project=data_invariants
```

The first test command is the database CI step. It starts temporary loopback
servers on ports 33316 and 55439 and removes their data on exit. Keep those
ports free. The temporary MySQL root account has an empty password. Never
supply existing server credentials. The fixture owner creates and repairs
rows. Each invariant reader has SELECT on its fixture tables. The Job sink
returns a test record without starting a Workflow.

The browser test uses a separate seeded app and a reserved `.invalid` host.
Its scoped user can submit a draft for validation. The native request tests
exercise successful reads with the same grant. The ordinary RSpec shards
check the bridge default, release manifests, schema coverage and removal of
pack providers. To repeat those checks locally, run
`bundle exec rspec spec/architecture/invariant_coverage_spec.rb plugins/data_invariants/spec/{release_coverage,plugin_packs,monitor_bridge}_spec.rb`.

## Upgrade external targets

Run the schema migrations and retire workers using the previous code before
binding targets. With Credential Store and Data Invariants enabled, use
`bin/rails console` as an administrator authorized for the original credentials.
The dedicated Syrus reader is excluded. No rule is activated by the upgrade.

```ruby
migration = DataInvariants::ProfileMigration.new(user: Syrus::Host::Users.find(ADMIN_ID))
migration.call                         # Dry run
migration.call(apply: true)            # Bind unique matches
mapping = { TARGET_ID => [CONNECTION_ID] }
migration.call(mappings: mapping)      # Preview one explicit selection
migration.call(mappings: mapping, apply: true)
```

Keep the returned IDs for rollback. For a replica, supply both IDs in primary,
replica order. Each pair commits together. Repeating the command checks existing
bindings without retargeting them. Dry runs can produce credential access audit
events but change no targets or profiles. A preview reads targets in batches.
Applying the migration rechecks access and candidates under lock for each target.

- For `ambiguous`, compare the saved profiles for that credential and supply
  an explicit mapping. For `missing` or `unavailable`, restore the matching
  connection or use an administrator already in scope. Never broaden a grant
  to run the migration.
- For an eligible PostgreSQL login with no saved profile, `create` means
  the migration will save only connection metadata and the original credential
  reference. It uses verified TLS and the public schema, with writes and agent
  access off. The browser's own tool permissions remain separate.
  To approve creation explicitly, use `{ TARGET_ID => ["create"] }` or mix
  a selected ID with creation, as in `{ TARGET_ID => [PRIMARY_ID, "create"] }`.
  Creation fails if a matching profile already exists. Use the returned numeric
  IDs for subsequent checks and rollback.
- For `reset_required`, review the changed source before explicitly selecting
  its connection. Publish a new version with identity reset and activate with
  a full cursor reset. No historical version or violation is rewritten.

To undo a binding, preview `migration.call(mappings: mapping, rollback: true)`,
then add `apply: true`. Rollback checks the exact IDs, clears only the bindings
and leaves shared profiles intact for reuse. Unbound targets cannot execute
on this release. For a code rollback, stop the new workers first. The previous
credential references remain available even after reverting the schema migration.

## Operator walkthrough

Follow [local registration](docs/syrus_docs/data_invariants.md#register-the-local-database-after-deployment)
first. Registration is independent of pack loading. Run the following in
`bin/rails console` on the deployed release, substituting the registering
administrator's ID and the target ID shown in the target URL. The bundled
`syrus_smoke` example reads only `jobs.id` and reports negative IDs. Use a
development MySQL database for this exercise.

```ruby
pack = DataInvariants::RulePack.load("syrus_smoke", version: 1)
pack.checksum
operator = Syrus::Host::Users.find(ADMIN_ID)
context = Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: operator)
target = DataInvariants::Target.find(TARGET_ID)
pack.install!(target: target, context: context).map { |v| [v.rule.name, v.number] }
```

Loading alone needs no target. Installation requires test and edit access
and uses the operator's credential permissions. It samples real data. Review
the versions in **Data Invariants → Rules**. Activation is a separate decision.
Fix a rejected reader or restore damaged release files before retrying. If an
operator has independently published a version, reconcile that change before
choosing a new namespace. Never change a released file in place.

## Plugin contributions

Declare `provides "data_invariants:rule_pack" => "MyPlugin"` inside the
owning plugin's manifest and set `MyPlugin::INVARIANT_PACK_ROOT` to the
absolute path of its `config/invariant_packs` directory. The hosted point
is optional. The contributor needs no dependency on Data Invariants.
The registry supplies the owner name and filters out unavailable plugins.

Put a format 1 MySQL release under `plugin_<owner>/v1.json` with its checksum.
Use the table name as the rule ID. Map each table to `pack/v1/rule` in
`coverage.json` and provide clean and corrupt rows in
`spec/fixtures/invariant_packs.json`. Fixtures use ID 101 for the control
and 1 for the corrupt row. The optional `related` map seeds referenced rows.
The SQL projects only the row ID, keeping credentials and query text out of
evidence. Run `bundle exec rspec plugins/data_invariants/spec/plugin_packs_spec.rb`
to check release integrity, ownership, availability and fixture results.

For SQLite FTS tables, use a separate `search_<owner>` release with adapter
`sqlite`. Load it with `RulePack.load` and inspect `search_rules` for offline
verification. The loader refuses installation on live targets.

## Format 1

Ship `config/rule_packs/<id>/v<version>.json` inside this plugin with a
sibling `.json.sha256` containing the lowercase SHA-256 of the exact JSON
bytes. For example, from the plugin directory run

```sh
file=config/rule_packs/syrus_smoke/v1.json
sha256sum "$file" | cut -d' ' -f1 > "$file.sha256"
```

The checksum detects drift. Trust comes from reviewing and deploying the
source containing both files. The [sample manifest](config/rule_packs/syrus_smoke/v1.json)
shows every required field. Use integer `format` 1, a positive integer
`version`, an `id` matching the directory, one SQL dialect (`mysql` or
`postgresql`) and a nonempty `rules` array. Pack and rule IDs start with a
lowercase ASCII letter and contain up to 50 lowercase letters, digits,
underscores or hyphens. Each rule requires a unique `id`, `sql` and
`identity_columns`. Optional fields follow the [query contract](docs/syrus_docs/data_invariants.md#query-contract)
for `discriminator_column`, `parameters`, `consistency`, `pagination`,
`cursor` and `settings` (evidence columns and execution limits).

Publish a higher version for changes. Keep all prior IDs. Each release
appends one immutable version per rule. Set `confirm_same_identity` to true
only after verifying that changed SQL or parameters preserve the meaning
of each key. A detected identity or source change still blocks the upgrade.
The [test upgrade](spec/fixtures/rule_packs/syrus_smoke/v2.json) demonstrates
an added rule and a changed predicate. Run
`bundle exec rspec plugins/data_invariants/spec/rule_pack_spec.rb` from the
repository root to exercise both releases with a stubbed MySQL driver.

## Syrus relational checks

Load `syrus_relational` version 1 with the walkthrough above on a Syrus MySQL
database. The [SQL source](config/rule_packs/syrus_relational/v1.rb) emits
the [release manifest](config/rule_packs/syrus_relational/v1.json). To verify
the two agree, run the following from this directory.

```sh
ruby config/rule_packs/syrus_relational/v1.rb | cmp - config/rule_packs/syrus_relational/v1.json
```

Each rule reports current state. Empty parameters mean immediate detection.
Other rules use inclusive age thresholds in seconds against the UTC database
clock. Each incremental check replays the longest grace period plus one hour
using the subject's update time and ID (the lock row for lock checks).
Changing a related row can leave that timestamp untouched. The scheduler
therefore requests a full reconciliation every hour for every rule.

The plugin generates targeted resolution SQL by filtering the unbounded
base query on all identity columns, independently of the cursor. Integer
identities use 250-row keyset pages. The two per-lock checks identify an
episode by WorkUnit and lock key, even if a lock is reacquired. They stream
within the same 5,000-row and 2 MiB limits because keysets require integers.

Run `bundle exec rspec plugins/data_invariants/spec/syrus_relational_spec.rb`
from the repository root. The fixtures use the Rails test database and supply
MySQL clock and scalar functions on SQLite. Review the release's lists of
landing kinds, validation children, publication steps, blocking reasons and
successful closures when changing those policies.

## Syrus operational checks

Use `syrus_operational` v1 for MySQL 8 or `syrus_operational_postgresql` v1
for a PostgreSQL copy of the Syrus schema with UTC timestamp columns.
Both are opt-in. They run complete snapshot queries with a five-second,
5,000-row and 2 MiB budget. Changing a related record or aging out of a
window can remove an identity without updating any timestamp on the
subject. A successful complete check reconciles all open identities.

| Rule | Episode identity | Condition |
| --- | --- | --- |
| Wait cycles | Sorted WorkUnit IDs | Every member blocked for at least 15 minutes |
| Retry storms | Job, step kind, failure fingerprint | Over five attempts in one hour, counting the busiest shard per Workflow. Outage-only groups also need over 30 attempts or a matching failure two to three hours ago |
| Provider outages | Provider | In 30 days since the most recent agentic success, five failures spanning at least an hour from first failure to now, or two startup failures. Usage and rate limits are excluded |
| Landing progress | Job | No progress or named hold for two hours |
| Paused rebase holds | WorkUnit | A manual pause holding an approved or landing stack member for at least one hour |
| Proved unreachable | Coverage item and issue kind | At least one matching event in the last 24 hours |

Include `agentic_step_kinds` in replicated data. Syrus refreshes version 1
from the resolved step registry at application boot and after plugin or
beta mode changes. Both failures and successes use the current set across
the whole window, including runs recorded before a change.

All time bounds are inclusive. The landing snapshot records the branch's
first lane key. Later scans count live locks across all lanes, even after
a concurrency reduction. Refresh snapshots after upgrading. An uncached
key uses the repository default branch. Diagnostic and classification
writes independently store normalized fingerprints so diagnostic pruning
exposes the classification fallback. Rows predating the projection are
excluded when their required fingerprint is absent. Allow three hours
after upgrading all writers for that history to age out.

From the repository root, run
`ruby plugins/data_invariants/config/rule_packs/syrus_operational/v1.rb`
to reproduce both manifests and their checksums. Run
`bundle exec rspec plugins/data_invariants/spec/syrus_operational_spec.rb`
to check identities, resolution and policy lookups. The fixtures adapt
clock and JSON functions to SQLite. Publish a new version when the
static landing or outage lists, coverage expectations or fingerprint algorithm changes.
