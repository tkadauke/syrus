# Test impact analysis for landing rounds

Plan only; nothing here is implemented. A landing round runs the whole RSpec
suite on every candidate tree, eight shards plus a serial grader, although most
merge-train members touch a few dozen files. This plan records which source
files each spec file exercises, selects the spec files a change can affect, and
runs only those in landing rounds. It falls back to the full suite whenever the
selection cannot be trusted, and is proven in shadow mode before it decides
anything.

## Where the time goes

Measured from production workflows on this repository in the 72 hours to
December 30, 2026 (times Eastern):

| Measure | p50 | p90 |
| --- | --- | --- |
| Landing grading round, fanout start to collect finish | 90 min | 303 min |
| RSpec shard command time in a landing round (`rspec-ci-N-of-8`) | 21 min | 39 min |
| `rspec-ci-serial` command time in a landing round | 16 min | 25 min |
| Shard command minutes per landing round (about 9 shard graders) | 259 min | 835 min |
| Queue wait of a whole-host shard (`cpu: all`, `cpu_min: 6`) | 7.7 min | 43.5 min |
| `landing_fix` repair, for comparison | 3.1 min | |

Each shard books at least six cores, so a landing round spends roughly 1,500
core-minutes on RSpec, and the shards' queue wait is the largest single delay
in a round after their own run time. The suite is 2,471 core spec files and
1,041 plugin spec files against about 3,000 core and 1,700 plugin Ruby source
files.

The repository-wide consistency specs (architecture, docs, i18n, plugins,
website, frontend, assets: 133 files) already run in a grader of their own,
`rspec-consistency`, which fails a landing round fast. They read the whole tree
rather than exercising code, so test impact analysis never applies to them. It
applies to the files the sharded suite still runs.

## What exists

- **Focused selection** (`Ruby::RspecGraderType`, review phase): maps changed
  files to spec files by naming convention, by constants a spec references,
  and through `focused_always_include` / `focused_exclude`. It guesses from
  names, so it is fine for a quick review signal and not for landing.
- **`:affected_test_analyzer`** (`Ruby::AffectedTestAnalyzer`): adds specs
  reached through `require_relative` edges and the `app/` to `spec/` path
  convention, so the fanout can widen `when_files_changed` matching. It is
  additive only and never narrows a run.
- **Test insights** (`plugins/test_insights`): per-test history from JUnit
  (`TestIdentity`, `TestRun`, `RuntimeSummary`), the runtime profile that
  `GraderRuntimeProfileProvider` materializes into the workspace, and
  `ShardRuntimeSnapshot`, which captures one profile per round so every shard
  computes the same split. JUnit names the top-level spec file of each example,
  including examples from shared groups.
- **Coverage** (`plugins/syrus_coverage`, `Ruby::SimpleCovAnalyzer`): collects
  line coverage of a whole review-phase run for the PR comment. It records
  which lines ran, not which spec ran them.
- **Grader input materialization** (`GraderInputMaterialization`): the
  extension point that writes the runtime profile before a grader starts, and
  the natural place to write a coverage map.

## Design

### 1. Recording coverage maps

A coverage map says, for each spec file, which repository files ran while its
examples ran.

- **Recorder.** An RSpec support file shipped by the Ruby plugin and loaded by
  the grader command when recording is on (an environment variable read by
  `bin/rspec-worker`; the repository's own spec helper is untouched). It starts
  `Coverage` in `oneshot_lines` mode before the application boots. At the end
  of each top-level example group it takes `Coverage.result(stop: false, clear:
  true)` and adds the files with any executed line to that group's
  `rerun_file_path`. Snapshotting per top-level group rather than per file
  keeps the attribution right under random ordering, which interleaves groups
  from different files.
- **Boot coverage.** Lines that run during boot, before the first example, are
  recorded as a separate `boot` set. The test environment eager-loads under CI,
  so class bodies, constants and DSL calls of most application files run only
  at boot and appear in no spec's set. That is what the fallback rules below
  key on.
- **File reads.** Coverage sees code, not data. The recorder also prepends a
  small hook to `File.open`, `File.read`, `YAML.load_file` and `Dir.glob` and
  records repository paths each group reads. Phase 1 can ship without it, as
  long as every non-Ruby change falls back to the full suite.
- **Granularity.** Spec file to source file. Method-level maps are smaller per
  change but need a parser for every diff and break on renames; start with
  files and measure whether the selection is too coarse first.
- **Only from passing runs.** A spec file's entry is recorded only when every
  one of its examples passed in that run. An exception can end a spec before
  it reaches the code it would have exercised, so a failing file keeps its
  previous entry.
- **Which runs record.** Main-branch grading already runs the full suite on
  every main commit, in the same shards. It records, and each shard uploads the
  map of its own files with its results. The union of one round's shards is
  the map for that commit. If the overhead matters, recording every few main
  commits is enough: maps change slowly.
- **Union over runs.** Shared state across spec files hides dependencies: a
  memoized value or warmed cache built by one file is only recorded for that
  file. The selector uses the union of the last few recordings, taken under
  different file distributions and random seeds, so such code is attributed to
  every spec that has ever built it.

### 2. Storing and materializing maps

- A test insights table keyed by repository, suite key (the shards'
  `shard_runtime_profile_key`), recorded commit, and recording time, holding
  the map as a compressed blob. About 3,500 spec files over about 4,700 source
  files is a few megabytes as a bitmap before compression.
- An environment digest stored with each map: a hash of `Gemfile.lock`,
  `db/schema.rb`, `spec/support/**`, `spec/*_helper.rb`, `.rspec` and
  `config/**`. A map is only usable against a base with the same digest.
- The selection is computed once per round and stored as a round artifact, in
  the same way as `ShardRuntimeSnapshot`, so every shard of a round runs from
  the same selection, and a retried shard runs the same files it would have.

### 3. Selecting spec files for a change

Inputs: the round's changed files (the candidate tree against its landing base,
the union of all members for a merge train) and the newest usable map.

A spec file is selected when any of these holds:

1. it changed, or is new (no map entry);
2. its recorded set contains a changed Ruby source file;
3. its recorded read set contains a changed data file (phase 2);
4. it is marked dynamic: it read a whole directory through `Dir.glob`, or its
   map entry is missing from enough recent recordings that it looks unstable.

The shard file computation (`shard_files_command`) then intersects its file
list with the selection, and the runtime profile splits the selected files as
it splits the suite today. A selection that needs fewer shards should not
start the others: the fanout needs a way to skip a grader with a recorded
reason, as it already does for `when_files_changed`, so an empty shard costs
no checkout and no six-core queue wait.

### 4. Falling back to the full suite

The selection is a shortcut; any doubt means the full suite. Fall back when:

- **Dependencies or toolchain changed:** `Gemfile`, `Gemfile.lock`,
  `*.gemspec`, `.ruby-version`, `.rspec`, `bin/rspec`, `bin/rspec-worker`.
- **Schema changed:** `db/schema.rb`, `db/migrate/**`, `plugins/*/db/**`.
- **Configuration changed:** anything under `config/` (initializers,
  environments, routes, locales, `database.yml`), and `.syrus.yml`, which
  config specs read.
- **Spec support changed:** `spec/support/**`, `spec/rails_helper.rb`,
  `spec/spec_helper.rb`, `spec/fixtures/**` (until read tracking maps
  fixtures).
- **Boot-time code changed:** a changed file that appears only in the `boot`
  set, or a hunk outside any method body (class body, constant, DSL call) in a
  file under eager loading. Plugin `lib/` and `config/` Ruby, which registers
  extensions at boot, always counts as boot-time.
- **The change is unmapped:** a changed Ruby file that is in no spec's set and
  not in the boot set, or (in phase 1) any changed non-Ruby file the RSpec
  grader is selected for.
- **The map is stale:** no map recorded within the last day or the last N main
  commits, or the map's environment digest differs from the base's.
- **The selection is large:** if it estimates at more than about half of the
  suite's runtime, the full suite costs little more and proves more.
- **Anything failed:** a recorder, storage, materialization or parse error.
  "No map" never means "no tests".
- **An audit round:** one landing round in N runs the full suite regardless,
  so misses keep being measured after enforcement.

Main-branch grading and CI repair always run the full suite. They record the
maps, and main grading is the net that catches whatever a selection misses.

## Validating in shadow mode

Before the selection decides anything, landing rounds keep running the full
suite and the fanout records, per round, what it would have selected:

- map commit and age, environment digest match, changed files;
- selected spec files and their estimated runtime;
- the fallback reason, if any;
- the actual result of every spec file, from test insights.

A **miss** is a spec file that failed in the full run, was not selected, and
whose failure the collect did not dismiss as inherited or known flaky: a
failure the selection would have let through. Each miss is investigated and
either produces a new fallback rule or recorder fix, or is shown to be a flake.

The first enforcement step can be taken when shadow mode has covered at least
two weeks of landing rounds with these results:

- no unexplained miss, and every explained miss covered by a rule added since;
- the median selected runtime below about 40% of the suite, after fallbacks;
- fallbacks counted by reason, so the rules that cost the most can be refined.

Enforcement ships behind a repository setting, off by default, announced as
such.

## Measuring the gain on landing rounds

The question is whether trains land sooner without main breaking more often.

- **Primary:** landing grading round wall time, fanout start to collect finish,
  p50 and p90; and approval-to-landed time per train. Baseline: 90 min and
  303 min per round.
- **Cost:** shard command minutes per landing round (baseline p50 259 min),
  shard graders started per round (baseline 9), and shard queue wait
  (baseline p50 7.7 min).
- **Coverage of the change:** share of landing rounds that used a selection,
  selected share of the suite's runtime, and fallbacks by reason.
- **Safety:** escaped failures, meaning main-grading failures in spec files
  that the landing round of the responsible commit did not run, and the time
  main stayed red because of them. Target zero; every one is a miss to fix.

Method:

1. Shadow mode yields the projected gain per round: actual shard time against
   the estimated runtime of the selection, from the runtime profile, plus
   setup per shard that would still start.
2. With enforcement on, compare rounds with and without it within the same
   weeks, alternating trains, so fleet load and queue depth affect both sides
   alike. A plain before/after comparison mixes the gain with load changes.
3. All of it comes from existing records (Step, Run and SpawnedProcess times,
   test insights results) plus the per-round selection artifact; no new
   telemetry is needed beyond that artifact.

## Risks and open questions

- **Load-time code under eager loading.** File-level maps miss specs that only
  read a constant another spec loaded. The boot set and the method-body rule
  are the answer; shadow mode measures whether they suffice.
- **Shared state across spec files.** Unioning recordings narrows the gap, and
  shadow mode measures what remains.
- **Dynamic dispatch** (`send`, `constantize`, plugin registries filled at
  boot): covered when the dispatch happens during the spec, and otherwise by
  the boot-time rule.
- **Recording overhead.** `oneshot_lines` coverage is cheap, but it is reset
  after every group, which re-arms each line hook. Measure it on main grading
  before recording on every commit.
- **Merge trains.** A train's selection is the union of its members' changes,
  so larger trains fall back more often. Report the gain by train size.
- **Repair rounds.** After a landing fix, the next round could run the
  previously failing specs plus the fix's selection. That belongs with
  `grade.rerun_only_failed` and is left out of this plan.

## Rollout

1. Recorder in the Ruby plugin, recording on main grading; overhead measured.
2. Map storage and materialization in test insights; selection computed in the
   fanout and stored as a shadow artifact; the comparison report.
3. Two or more weeks of shadow mode; fallback rules refined from misses.
4. Enforcement for landing rounds behind a repository setting, with audit
   rounds, and shards the selection does not need left unstarted.
5. Read tracking for data files, to cut the non-Ruby fallbacks.
