---
title: Tests and Graders
description: Configure fast review, unland, landing, and CI repair checks, coverage, and test insights.
---

# Tests and Graders

Graders are repository-owned commands that Syrus runs to decide whether agent
work is good enough to continue. Custom `run:` graders execute exactly as
configured. Framework plugins can also provide typed graders that own the
normal command shape, JSON/JUnit output, and base-revision retry metadata for
common test frameworks.

When `.syrus.yml` is absent or has no `grade:` block, grading is a no-op.
When a `grade:` block exists but is malformed, Syrus fails the grading step
before running checks so a typo cannot silently disable validation.

## Phases

Each grader can declare the phases where it should run:

- `review`: cheap checks before a human reviews the PR.
- `unland`: a dedicated fast smoke gate for validating a proposed revert tree.
- `landing`: checks that must pass immediately before merge.
- `ci`: checks used when Syrus is repairing CI failures.

The `unland` phase is explicit opt-in and should finish in a few minutes. Use
structural checks, boot smokes, and focused typed graders; keep full suites,
coverage, browser tests, fresh-database preparation, and image builds in their
normal phases. Typed RSpec, Minitest, and Vitest entries use focused mode for
`unland`. At least one required grader must remain selected after changed-file
filtering, so configure an unconditional required smoke check rather than
allowing an unrelated revert to run zero validation.

During a CI-failure repair, Syrus maps each originally failing GitHub check to
its covering `ci` grader by `ci_checks` metadata, target label, or matching
name. This mapping is coverage metadata on an otherwise all-green required
grader gate; it does not excuse another red required grader. A repair advances
only when the branch contains a committed fix and every required grader passed,
was carried forward, was deduplicated from a succeeded equivalent grader, was
skipped by target-health evidence, was exactly overridden, or was dismissed by
an authorized adjudicator. Any other red required grader keeps the repair in
the grading loop.

Example:

```yaml
grade:
  - type: rspec
    failures: allow_inherited
    tags:
      ci:
        include: [ci_only]
```

Minitest projects can use the Ruby plugin's Minitest typed grader:

```yaml
grade:
  - type: minitest
```

By default it uses `bin/rails test` in Rails apps, `bundle exec rake test`
when a Rakefile is present, and `bundle exec ruby -Itest test` otherwise.
Use `command`, `focused_command`, `ci_command`, or `paths` when a repository
needs a custom Minitest wrapper.

Java/JVM and Kotlin/JVM projects can use the Java plugin's Gradle and Maven typed graders:

```yaml
grade:
  - type: gradle
    tasks: [test]
```

```yaml
grade:
  - type: maven
    goals: [verify]
```

Both prefer project wrappers (`./gradlew`, `./mvnw`) and aggregate standard
JUnit XML report directories into one Syrus `junit_output` artifact when
reports are present. Use `report_paths:` for custom report directories or
`junit_output: false` when a project does not emit JUnit XML.
The Kotlin plugin detects Kotlin/JVM projects and Gradle Kotlin DSL files, then
reuses the same Gradle/JUnit machinery instead of defining a separate Kotlin
grader type.

Go modules can use the Go plugin's typed grader:

```yaml
grade:
  - type: go-test
    path: cli
```

It runs `go test ./...` in the module and is selected when the module's Go
files, `go.mod`, or `go.sum` change. When the module's `go.mod` replaces
another module with a local path (`replace example.com/lib => ../lib`), or
the module belongs to a `go.work` with such a replacement, the replaced
module's Go files, `go.mod`, and `go.sum` select the grader too: a
dependency bump there can leave this module's `go.mod` untidy even though
none of its own files changed.

For mixed-language monorepos, put the typed grader in the JVM project's nested
`.syrus.yml` and scope it to that project:

```yaml
project:
  id: api
  label: API service
  kind: service

grade:
  - type: gradle
    name: api-tests
    tasks: [test]
    when_files_changed:
      - "src/main/java/**/*"
      - "src/main/kotlin/**/*"
      - "src/test/java/**/*"
      - "src/test/kotlin/**/*"
      - "build.gradle.kts"
      - "gradle/**/*"
      - "gradlew"
```

The practical pattern is to keep review checks fast enough that iteration
feels interactive, then run heavier checks at landing or during CI repair.
Typed graders can generate those variants from one declaration; custom graders
use `phases` directly.

## Required and Optional Checks

Graders are required by default. Optional graders still run and appear in the
UI, but they do not fail the workflow by themselves.

```yaml
grade:
  - name: lint-docs
    run: bin/lint-docs
    required: false
```

Use optional checks for early warning signals, not for correctness gates that
must protect the branch.

## Fail-Fast Graders

Every grader of a grading round starts at once, and the round waits for all of
them before it passes or goes to repair. Mark a quick required grader whose
failure is common and decisive with `fail_fast`, and a genuine test failure in
it ends the round at once: the round's other unfinished graders are stopped,
and the repair starts minutes earlier instead of after the slowest grader.

```yaml
grade:
  - type: rspec
    name: rspec-consistency
    fixed_full_path: true
    paths: [spec/architecture/, spec/docs/]
    fail_fast: [landing]
  - type: rspec
    exclude_paths: [spec/architecture/, spec/docs/]
```

`fail_fast: true` applies in every phase the grader runs in; a list names the
phases. A fail-fast grader is started ahead of the others. Timeouts, lost
workers, and failures the grader's own base-revision retry or known-flake
record accepts stop nothing, and the stopped graders run again in the next
round. A round that fails fast reports only this grader's failures, so another
failure elsewhere shows up a round later: fail fast at `landing`, and let
review and CI rounds wait for every grader. `exclude_paths` keeps the RSpec
suite from running the same files a second time. See
[Configuration](/docs/configuration) for the full `.syrus.yml` reference.

## Inherited Failures

Some projects allow a Job to pass when a grader failure is already present on
the base revision and the Job did not introduce it. Set
`failures: allow_inherited` for graders where Syrus can compare the branch
result against known base results or structured test cases.

Acceptance requires per-test results showing that every candidate failure also
fails on the base. A binary or full-command check can show that the base is red
for repair routing, but its candidate failure is not accepted as inherited.
Known-flaky acceptance instead requires evidence that each failing test flipped
on the same commit.

Repositories that explicitly opt into known-flaky or isolated-reproduction
dismissals still retain regression guards: Syrus will not dismiss a failure
when the candidate changed the failing test file. Known-flaky evidence must
also match a historical failure-message signature, and isolated reproduction
commands are derived from trusted grader/test metadata and run by Syrus so
their recorded result is observed rather than agent-asserted. Dismissal also
requires complete structured results whose aggregate counts and failed cases
account for the grader's normal test exit; partial test output fails closed.
Test identities prefer the source file and example name over formatter-specific
suite labels; existing suite-based histories are merged into that canonical
identity during upgrade. A completed base retry is authoritative for the current
failure: if it finds an introduced test, historical flakiness cannot dismiss it.
Recent consecutive failures are treated as a persistent regression rather than
an intermittent flake.

Landing repair loops additionally require the equivalent full grader rerun to
pass on the landing tree. A successful isolated example is useful evidence, but
cannot by itself dismiss an order-dependent suite failure. Clean-tree repair
turns are regraded without consuming the committed-repair budget and are
bounded by a separate two-turn no-progress cap; transient failures have one
separate rerun allowance. Workflow events and failure summaries show these
counters and the outcome recorded for each repair turn.

A grader that hits its time limit is rerun once on the same commit, because a
busy worker can push a single attempt over the limit. If it times out again
on the same commit with the same test selection, Syrus treats the timeout as a
real failure of that commit: the repair step gets the turn, with the timeout
as the problem to fix (a slow test, an over-broad selection, a timeout that is
too short for the work). If the repaired commit still times out, the grade
loop stops as a measured failure instead of rerunning until its budget is
gone. A timed-out grader never counts as passing.

## JUnit and Test Insights

When a grader writes JUnit output, Syrus ingests individual test cases. The
repository Tests page groups repeated executions into durable test identities,
so operators can find:

- recently failing tests,
- slow tests,
- tests with changing outcomes,
- test history with links back to specific runs.

The Tests tab on a Job shows the complete aggregate totals for each grader and
a paginated browser for the individual cases from the latest Workflow with
test data. Each page contains at most 50 cases, grouped by suite, and states
both the visible range and the total number matching the current filters.
Suite groups disclose when only part of a matching suite is present on the
current page. Search matches test names, suite names, and file paths; status
and suite filters can narrow the results. The page, search, and filters stay in
the URL, so a filtered result can be linked directly and browser Back and
Forward navigation restore it.

Prefer stable test names and suites. If a test runner changes names on every
run, Syrus cannot build a useful history.

## Coverage

Coverage belongs in the repository's grader command. Syrus can read configured
coverage artifacts, summarize deltas, and post a PR comment when requested,
but the command itself should decide when coverage is collected.

Coverage analysis is provided by the Coverage plugin, which is on by default. It
adds its analysis step once, after the review and grade loops, only for
repositories that configure `coverage:` in `.syrus.yml`, and its PR comment once
the pull request exists. An operator can disable the plugin: new workflows then
omit the steps and the `coverage:` block is ignored without an error, while
recorded coverage history is kept.

Coverage is analyzed in the `review` phase, so that is the phase typed
framework graders instrument. A typed grader declaring `coverage: true` runs
uninstrumented in `landing` and `ci`, where nothing reads the result and the
extra wall clock counts against the grader's timeout. Custom `run:` graders
decide their own instrumentation.

Because `review` runs the focused variant of a typed grader, its coverage
covers the tests related to the changed files. `threshold.pr_lines` is the
threshold that reads correctly from that sample.

When a workflow has PR diff annotations, the Job Review tab can also show a
`PR coverage` metric gutter for the selected diff version. Covered added lines
render as passing, uncovered added lines render as attention-needed, and
non-executable lines stay visually quiet.

Repository pages also use stored coverage snapshots as one input to the
dedicated Cognitive Debt tab. That workspace ranks files for human review by combining
coverage, review/approval engagement evidence, recent churn, and health
signals. Its "cognitive coverage" percentage is deliberately labeled as a
proxy for human engagement, not proof that a person fully understands the code.
When line-specific review evidence comes from a different revision and cannot
be projected on the repository page, Syrus links it as review context but does
not count it as covered.

For large suites with custom `run:` graders, a common setup is:

- coverage on the review grader, where Syrus analyzes it,
- no coverage on landing graders, which are racing a merge deadline,
- CI-only checks for expensive policies that do not need a coverage artifact.

### C/C++ coverage with shared compiler caches

Syrus workers include `sccache` for C/C++ compiles, but coverage builds need
extra care. GCC `--coverage` / `-fprofile-arcs -ftest-coverage` writes `.gcno`
notes next to object files, and those notes can contain the absolute source path
from the compile workspace. sccache caches and restores `.gcno` files
byte-for-byte, so a cache hit from another Syrus workflow can point coverage
tools at a stale workspace if paths were normalized too broadly.

Do not enable generic `SCCACHE_BASEDIRS` path normalization for coverage unless
the project has proved its coverage notes are path-stable or path-remapped.
Without `SCCACHE_BASEDIRS`, coverage builds are conservative: they can still hit
within the same workflow workspace, but they will not reuse `.gcno` files across
different workflow paths.

Repository members can inspect the repository-wide build-cache safety setting;
changing it requires repository admin access. This keeps the high-impact opt-in
visible to collaborators without allowing read or write members to alter it.

The safe pattern, validated on the `tkadauke/raytracer` CMake/GCC coverage
build, is to remap the repository checkout before opting into
`SCCACHE_BASEDIRS`:

```cmake
add_compile_options(
  $<$<CONFIG:Coverage>:-O0>
  $<$<CONFIG:Coverage>:-g>
  $<$<CONFIG:Coverage>:--coverage>
  $<$<CONFIG:Coverage>:-fprofile-abs-path>
  $<$<CONFIG:Coverage>:-fprofile-prefix-map=${CMAKE_SOURCE_DIR}=.>
  $<$<CONFIG:Coverage>:-ffile-prefix-map=${CMAKE_SOURCE_DIR}=.>
  $<$<CONFIG:Coverage>:-fdebug-prefix-map=${CMAKE_SOURCE_DIR}=.>
)
add_link_options("$<$<CONFIG:Coverage>:--coverage>")
```

Then export `SCCACHE_BASEDIRS` only from the coverage wrapper, scoped to the
current checkout:

```bash
repo_root="$(pwd)"
export SCCACHE_BASEDIRS="$repo_root"
cmake -S . -B build/coverage -DCMAKE_BUILD_TYPE=Coverage
cmake --build build/coverage
ctest --test-dir build/coverage --output-on-failure
gcovr --root . --object-directory build/coverage --lcov coverage/lcov.info
```

Before shipping that wrapper, validate it from two different absolute checkout
paths. Prime sccache from checkout A, build/report from checkout B, and inspect
the `.gcno` files restored into checkout B:

```bash
gcno_count="$(find build/coverage -name '*.gcno' -type f -print | wc -l)"
test "$gcno_count" -gt 0 || {
  echo "no .gcno files inspected under build/coverage" >&2
  exit 1
}

gcno_strings="$(mktemp)"
find build/coverage -name '*.gcno' -type f -exec strings -- {} + > "$gcno_strings"
! grep -F "$checkout_a" "$gcno_strings"
! grep -F "$checkout_b" "$gcno_strings"
```

Adjust the build directory for your layout. The important checks are that at
least one `.gcno` file was inspected, restored coverage notes do not mention
either ephemeral checkout path, and the generated lcov or Cobertura report
resolves sources under the checkout that produced the report. Repeat in the
opposite direction when practical.

## File-Sensitive Graders

Use `when_files_changed` for expensive checks that only matter for certain
paths:

```yaml
grade:
  - name: website-build
    run: npm run build
    phases: [landing]
    when_files_changed:
      - "website/**/*"
      - "package.json"
      - "package-lock.json"
```

This keeps agents from burning time on unrelated checks while preserving the
gate when relevant files change.

On a repeated landing repair, Syrus reruns failed or inconclusive graders and
any target whose source scope or dependency closure intersects the repair.
Successful unrelated targets are carried forward while their command,
configuration, environment, and declared dependencies remain unchanged. A
repo-wide grader with no source scope follows the same rule instead of rerunning
solely because a narrow repair changed code. For a check that must execute after
every code-changing landing repair, set `metadata.always_rerun: true` on that
grader.

## Grader Resources

A test runner has to choose its own parallelism before it starts, so declare
what the grader can productively use and let Syrus resolve it against the
worker:

```yaml
grade:
  - name: rspec
    run: bin/rspec
    resources:
      cpu: all        # scales with whatever it is granted
      cpu_min: 2      # below this, parallelism buys nothing
      memory: 6GB     # working set at full width
  - name: rubocop
    run: bin/rubocop
    # no resources → assumed serial, claims one core
```

`cpu` is a core count or `all`. At spawn time Syrus subtracts what concurrent
graders claim and passes the result to the command as
`SYRUS_PROCESS_PARALLELISM`, with a declared `memory` as
`SYRUS_MEMORY_LIMIT_BYTES`. A grader that declares nothing is charged a single
core, so an `all` grader gets the rest of the worker rather than a fixed
fraction of it. Concurrent `all` graders share what is left but each gets at
least half the worker, bounded by free memory, so a grader that starts on a busy
worker never runs serially.

Declared cores also decide where a grader starts. A worker that cannot give a
grader the cores it declared passes it to one that can: an `all` grader needs at
least half the worker (or its `cpu_min`), and a grader that declared a fixed
`cpu` above one needs that many, waiting at most ten minutes for a worker before
it starts where it is. Declare what a grader keeps busy at once; a browser
suite running an app server, a browser and a test runner side by side needs
several cores, and starved of them its timeouts fire mid-flow.

Read those variables instead of calling `nproc`: inside a container without a
CPU quota, `nproc` reports the whole node and the grader will oversubscribe.
Framework grader types set a sensible default — `type: rspec` asks for `all`
wherever `parallel_rspec` is enabled, and `type: vitest` asks for `all` in every
mode and sizes its workers from the grant — so most repositories
need no `resources` block at all.

Retuning a resource request never invalidates a passing grade. The request
changes how fast a grader runs, not what it asserts, so it stays out of the
grader fingerprint.

## Silent and Stalled Graders

A grader that prints nothing for half its `timeout_minutes` — capped at 20
minutes, never under 10 — is stopped as a silent timeout. Before that, Syrus
writes a stall report into the grader log: a snapshot of the grader's
processes (state, CPU, what each is waiting on) and, from languages that
support it, every thread's stack. Ruby graders get this automatically: the
report names the RSpec example that is running and the line it is stuck on.

To fail one hung RSpec example quickly instead, set
`SYRUS_RSPEC_EXAMPLE_TIMEOUT_SECONDS` in the grader command's environment. An
example that outlives it fails with its stuck line as the backtrace, and the
rest of the suite carries on.

## Good Wrapper Scripts

Good grader commands are deterministic, reasonably quiet, and produce
machine-readable output in a known location. For common test suites, prefer
typed graders such as `type: rspec` or `type: vitest`; use custom wrapper
scripts only when the framework plugin cannot express a repository-specific
requirement yet.
