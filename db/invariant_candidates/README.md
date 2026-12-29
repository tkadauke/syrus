# Reviewing schema coverage

Run `bin/generate-schema-coverage` from a prepared checkout and commit the
four JSON files together. Use `bin/generate-schema-coverage --check` to
compare bytes without rewriting them. The command boots Rails in test mode
with an in-memory SQLite database, loads the checked-in primary schema,
and prepares every SQLite query with EXPLAIN. It reads plugin migration
source without running the migrations.

These files are review inputs. They have no release version, checksum,
installation step, target or schedule. Each query returns only the offending
row's ID. Promoting a candidate requires separate review of the target schema,
plugin set, legitimate lifecycle exceptions and query cost. The generator
never publishes or activates checks.

## Reading the manifest

Each table in `coverage.json` lists its Active Record models, relevant plugin
migration paths and classification. Models inherit the table's classification.
Abstract bases and records in the separate search database appear under
`other_models`. Structural coverage requires at least one candidate. Follow its
ID to the SQL in `mysql.json` or `sqlite.json`. The manifest preserves the
full key and evidence even when a long ID needs a digest suffix.

Use `script/schema_coverage/classifications.yml` for semantic coverage,
framework internals, external data or explicit exclusions. Supply an owner
and reason for each entry. For semantic coverage, identify the reviewed
rule in the reason using `pack/vN/rule — rationale`. A semantic table keeps
its generated structural candidates and unresolved identifiers. The rule
reference identifies the separately versioned SQL that checks relationships
or lifecycle conditions the generator cannot infer. Unknown tables, missing
classifications and incomplete exceptions stop generation.

## Limits of inference

- Rails reflections supply reference targets and declared counter caches.
  A count-shaped column alone does not establish what to count. An inverse
  polymorphic association supplies a type-specific target without closing the
  set of permitted types. Inspect `unresolved_ids` for possible missing
  associations and external identifiers.
- Literal forward migration declarations provide provenance and reference
  hints. The scanner handles literal renames and the repository's
  `RENAMES.each` convention. It cannot interpret arbitrary Ruby or raw DDL.
  Historical foreign keys do not imply database enforcement.
- Domains use stored enum values, AASM states, unconditional static string
  inclusion lists and the built-in and bundled workflow kind declarations.
  Instance-specific extensions and historical values need review.
- The SQLite dump supplies required columns, checks and unique indexes.
  Partial indexes apply only to SQLite. MySQL candidates use binary string
  domain comparisons. Verify production columns, checks, collations and
  index definitions against MySQL migrations before promotion.

## CI review

The architecture spec runs the isolated rebuild with `--check`. Review
`inventory.json` for changes to individual schema definitions and plugin
migration files, including migrations that only transform data. Compare the
candidate predicates with the changed model, association or state registry.
For nullable attributes without a generated predicate, unresolved IDs,
inverse associations and unlinked migrations, add coverage or list the exact
reported item in `script/schema_coverage/exclusions.yml` with its owner and
reason. Group only items with the same rationale. Remove exceptions when
a concept disappears or gains structural coverage. Generation never writes
those decisions.

The Data Invariants release spec checks semantic references, supplementary
pack source tables in `config/rule_packs/coverage.json` within that plugin,
and each contributor's `config/invariant_packs/coverage.json` against
the released files and checksums. Keep SQL sources and conformance fixtures
in sync. Structural candidates remain review inputs even when CI passes.

Run the focused checks from the repository root with
`bundle exec rspec spec/architecture/invariant_coverage_spec.rb plugins/data_invariants/spec/{release_coverage,plugin_packs}_spec.rb`.
