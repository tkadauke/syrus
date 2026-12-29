# Bundled Data Invariants rules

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
