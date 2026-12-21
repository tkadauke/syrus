# Conformance: one oracle protocol, and a declared mode per model

Design for extending the conformance layer (INTEGRATION.md, layer 3) from
seven hand-written fixtures to every mirrored model, core and plugin. Status:
steps 1 to 7 built: the protocol, core `syrus_oracle`, the seven fixtures
ported to it, `conformance:` declarations with their architecture spec,
SignerPrefix, the local_backups oracle, the `formal-oracle-ci.yml` workflow,
and `none` for the five models that cannot have a check. Since then, every
planned `fixture` model is built: ApprovalEffectBacking, ClosedIntent,
WakeupChain and SupersededCiRepair (served from `SyrusModel.Oracle.Gates`).
The `sampled` row is built for LandingUnitCycle, LandingOrder and SlotCapacity's
rebase slots (served from `SyrusModel.Oracle.Sampled`). RetryTermination,
AttemptSupersession, WorkspaceLoss and StepReopen are `fixture` (served from
`SyrusModel.Oracle.BackfillE`; see the table). The `simulator` row is built for CascadeReplay,
ReopenedStepLiveness, ApprovedProgress, BranchBound and LockOrder (served from
`SyrusModel.Oracle.Simulated`): `spec/formal/simulator_conformance_spec.rb`
replays every work-engine simulation scenario once with every recorder in
`spec/support/formal_simulators.rb` installed, and asks the oracle once per
model per scenario (`answers`). Each model's `domain:` note says which of its
states the scenarios reach. `spec/formal/simulator_fuzz_conformance_spec.rb`
installs the same recorders under the work-engine fuzzer: each example is one
deterministic fuzz iteration (a seed scenario's baseline run, then the run
with injected perturbations and a quiet-time clock skip), 40 by default
(`FORMAL_FUZZ_ITERATIONS`, `FORMAL_FUZZ_SEED` widen or move the sample). It
adds orderings no scenario scripts; its `crash_after_reopen` perturbation (the
process dying between a retry's reopen and its Run) is what strands reopened
Steps, which the engine otherwise re-dispatches too reliably to reach.

## The problem

A proof is about the model. Conformance checks that the model is the code.
Before this design, that check existed in two disconnected forms:

- **Fixtures.** `formal/Fixtures.lean` (`syrus_fixtures`) prints the model's
  answer over every small input for seven pure decisions. A spec in
  `spec/formal/` runs the Ruby on the same inputs. Each fixture has its own
  JSON shape and its own printer. Two of the first six found a stale model.
- **The kernel oracle.** `formal/Oracle.lean` (`syrus_oracle`) answers one
  canonical world on stdin, and the simulator conformance and differential
  specs compare it with the Ruby reconciler. It knows only the kernel.

Three gaps follow:

1. **Most mirrored models have no conformance check, and nothing says
   whether they should.** `mirrors.yml` lists 28 core models (plus plugin
   packages). Seven have fixtures. For the rest, nothing records whether a
   check is owed, impossible, or forgotten.
2. **A fixture only reaches inputs the model can express.** `SignerPrefix`
   has no "no name" case. `Verifier#owns_name?` accepts any signer when
   `@name` is nil. An exhaustive fixture over the model can never produce that
   input. It cannot reach production either (`Validator` rejects names outside
   `/\A[a-z][a-z0-9_]*\z/` first), but nothing recorded that, so the gap was
   invisible.
3. **The live-oracle specs run nowhere.** `lean_oracle_conformance_spec.rb`
   and `lean_oracle_differential_spec.rb` are skipped unless
   `formal/.lake/build/bin/syrus_oracle` exists. No CI job builds it, so they
   only run when someone runs them by hand.

Plugin models add one constraint (PLUGINS.md): a plugin's models, fixtures
and specs leave with the plugin. Core never names a plugin.

## Part 1: a `conformance:` block per model in `mirrors.yml`

Every model entry in `formal/mirrors/*.yml` and in each
`plugins/<name>/formal/mirrors/*.yml` declares how its conformance is
checked:

```yaml
- model: SignerPrefix.lean
  conformance:
    mode: fixture
    oracle: signer_prefix
    spec: spec/formal/signer_prefix_conformance_spec.rb
    domain: >
      The model has no nil or blank name. Validator#validate_plugin rejects
      any manifest name outside /\A[a-z][a-z0-9_]*\z/ before Verifier runs,
      so neither reaches owns_name? from an install path.
  mirrors:
  - path: app/services/syrus/plugin_package/verifier.rb
    ...

- model: MergeExclusion.lean
  conformance:
    mode: none
    reason: concurrency
    note: >
      The property is about interleavings of try_acquire under MySQL row
      locks. The test database is SQLite and specs run one thread.
  mirrors: ...
```

### Modes

| Mode | For | What runs | Needs Lean in the Ruby suite? |
|---|---|---|---|
| `fixture` | Pure decision over a small finite input | The oracle's answer for every listed input, committed as JSON. A Ruby spec runs the real method on each case. | No |
| `sampled` | Pure decision over graphs or numbers, too big to enumerate | Seeded pseudo-random inputs plus explicit boundary cases, generated and answered by the oracle, committed as JSON. Same Ruby spec shape. | No |
| `simulator` | Decision over database state | A Ruby exporter turns real records into the model's input. The oracle answers live. A projection compares the result with the Ruby result. | Yes: the oracle job (Part 3) |
| `none` | No meaningful comparison exists | Nothing. `reason:` is required; `note:` explains. | No |
| `pending` | Not yet decided | Nothing. Listed on the coverage page as owed. | No |

`reason:` for `none` comes from a fixed list, so the coverage page can group
them:

- `concurrency`: the property is about interleavings.
- `external_service`: the behaviour is GitHub's, a provider's, or the
  network's. A stub would only encode the model's own assumption.
- `side_effect`: the mirrored method's result is a git, filesystem or
  process effect that a spec can't observe deterministically.
- `counterexample_only`: the model exists to exhibit a failure of the *old*
  code, and the fix's decision is covered by another model.

### `domain:` is required for `fixture` and `sampled`

This is the lesson from `owns_name?`. A fixture only enumerates what the
model can express. `domain:` lists every Ruby input outside the model and
why it can't reach the method. The usual reason is that an earlier guard
removes it: name the guard. If the answer is "it can reach", widen the model
first. The architecture spec checks that the field is present and non-empty.
Whether it is true is review's job, the same as for the model itself.

### Specs go through the caller where the bug would be

A conformance spec drives the narrowest *public* entry point that contains
the mirrored method, not the private predicate. `owns_name?` is driven
through `Verifier#call` with a real signature, because the bug it guards
against was in which key `call` passed to it. `spec:` names that spec.

### Enforcement

`Syrus::FormalMirrors` reads the block; a missing block reads as `pending`,
so packages added before a backfill stay green.
`spec/architecture/formal_conformance_spec.rb` checks, per package:

- `mode` is one of the five, and `none` has a listed `reason`;
- `fixture`/`sampled`: the committed fixture for `oracle:` exists in the
  package's `fixtures/`, and its own `model` and `mode` fields match the
  block; `spec:` exists, inside the package's owner (core `spec/`, or
  `plugins/<name>/spec/`), and references the fixture; `domain:` is
  non-empty;
- `simulator`: `spec:` exists and is tagged `:lean_oracle`;
- no committed fixture goes unclaimed: every fixture file belongs to some
  `conformance:` block;
- a package that defines an oracle exe (`syrus_oracle`, or `<dir>_oracle` in
  a plugin's lakefile) has a `mirrors.yml`. `FormalConformance` finds
  fixtures through the manifests, while `regenerate-fixtures` finds them
  through the lakefiles, so without this a package could have fixtures that
  no spec can see.

The architecture suite runs without Lean, so it checks only committed
files. Formal CI, which has the binaries, adds the other direction: every
model a package's oracle `list`s has a committed fixture (for
`fixture`/`sampled`) or a `simulator` block naming it.

`bin/formal-mirrors --update` must keep the block. It does today:
`update_manifest!` rewrites only each mirror's `sha` in the loaded hash, so
every other key survives in order. Multi-line `domain:`/`note:` text comes
back re-wrapped by `to_yaml`, with the same content.
`spec/architecture/formal_conformance_spec.rb` pins this: updating a manifest
with a `conformance:` block leaves the parsed block unchanged.

`pending` is allowed by the spec. A ratchet (a count of `pending` models that
may only go down) is a later choice, once the backfill is done.

## Part 2: the oracle protocol

### Lean

A core library module, `SyrusModel/Oracle/Protocol.lean`, imported by every
package's oracle:

```lean
namespace SyrusModel.Oracle

inductive Mode | fixture | sampled | simulator

structure Model where
  name   : String
  mode   : Mode
  /-- The model's answer for one input. -/
  answer : Json → Except String Json
  /-- `fixture`: every input. `sampled`: the boundary cases. -/
  cases  : List Json := []
  /-- `sampled`: `count` further inputs from `seed`. -/
  sample : (seed count : Nat) → List Json := fun _ _ => []
  /-- `sampled`: the seed and count the committed fixture uses. -/
  committed : Nat × Nat := (0, 0)

/-- Build a model from a typed function. -/
def Model.ofFn [FromJson α] [ToJson β] (name : String) (mode : Mode)
    (f : α → β) (cases : List α := []) : Model := ...

/-- The shared command line for every package's oracle executable. -/
def run (models : List Model) (args : List String) : IO UInt32
```

`run` handles every executable's command line the same way:

| Command | Output |
|---|---|
| `list` | `{"models": [{"name": ..., "mode": ...}]}` |
| `answer <name>` | Reads one JSON input on stdin, prints `{"output": ...}`. Malformed input exits 2 with `{"error": ...}`. |
| `answers <name>` | Reads a JSON array of inputs, prints `{"outputs": [...]}` in the same order. A malformed input exits 2, naming its index. A simulator spec exports every input first and asks once: starting the process is the oracle's largest cost. |
| `fixture <name>` | `{"model": ..., "mode": ..., "cases": [{"input": ..., "output": ...}]}`: the listed cases, plus for `sampled` the committed sample. Deterministic. |
| `sample <name> <seed> <count>` | The same shape for a different sample, for widening a run locally. |

Sampling uses a small deterministic PRNG (SplitMix64) in the protocol module,
so it needs no Lean dependency and the committed output is the same on every
machine. Each `sampled` model writes its own generator from that PRNG.
Generators are model code and get reviewed like the model.

### Every case has the same shape

Every fixture is `{"input": ..., "output": ...}` per case. One Ruby helper
then serves every conformance spec:

```ruby
FormalConformance.cases("signer_prefix") do |input, output|
  # run the Ruby on input, expect output
end
```

The helper finds the fixture through the package (`FormalMirrors.manifests`),
never through a path glob, as `spec/architecture/plugin_roots_spec.rb`
requires. A spec also asserts the case count, so an empty or truncated fixture
fails.

The seven existing fixtures move to this shape in one mechanical commit; each
spec changes only in how it reads its cases.

### One executable per package

- **No package has a bare `Oracle` root module.** A plugin package requires
  `syrus_model`, so a plugin `Oracle.lean` next to core's `formal/Oracle.lean`
  would put two `Oracle` modules in one workspace. Each exe's root module is
  inside its own library's namespace, and no library root imports it (it
  defines `main`).
- **Core:** `formal/lakefile.toml` keeps one exe, `syrus_oracle`, with
  `root = "SyrusModel.Oracle.Main"` (`formal/SyrusModel/Oracle/Main.lean`,
  replacing `formal/Oracle.lean`), whose `main` is
  `Oracle.run Core.models`. The kernel becomes a `simulator` model
  named `kernel.reconcile`. Its answer is today's report: validity, issues,
  next state, issues left. `spec/support/lean_oracle.rb` calls
  `answer kernel.reconcile`. `syrus_fixtures` is removed once the seven
  fixtures are ported; `fixture <name>` replaces it.
- **Plugins:** each package with conformance adds
  `[[lean_exe]] name = "<plugin>_oracle"` with
  `root = "<Plugin>Model.Oracle"`
  (`plugins/<name>/formal/<Plugin>Model/Oracle.lean`), whose `main` is
  `SyrusModel.Oracle.run <Plugin>Model.models`. It imports only
  `SyrusModel.*` and its own library, which `plugin_formal_packages_spec.rb`
  already allows. The exe name is
  `<plugin dir>_oracle`, so Ruby derives it and core never lists it. Fixtures
  live in `plugins/<name>/formal/fixtures/`, specs in
  `plugins/<name>/spec/formal/`.
- **Discovery (Ruby):** `Syrus::FormalMirrors.manifests` already yields each
  package (core plus built-in plugins through `Syrus::PluginRoots`). Each
  manifest gains `oracle_binary` (`<package>/.lake/build/bin/<exe>`) and
  `fixtures_dir`. Deleting a plugin removes its package, fixtures, specs and
  exe at once.

## Part 3: where it runs

- **Proofs and fixture freshness (formal CI, exists).** The fixture step
  becomes a loop over packages: build the oracle, `list`, regenerate each
  `fixture`/`sampled` model's file, `git diff --exit-code` over every package's
  `fixtures/`.
- **Fixture and sampled specs (main suite).** They read committed JSON, so they
  run everywhere the Ruby suite runs, Lean or not, as `spec/formal/` does today.
- **Simulator specs (`.github/workflows/formal-oracle-ci.yml`).** A separate
  workflow, so a Ruby-only change runs it without re-checking every proof. It
  builds every package's oracle, sets up Ruby and the test database, and runs
  only the specs tagged `:lean_oracle`, failing if none ran. Its path filter
  covers the Ruby the simulator specs compare with. This fixes gap 3: today those specs
  run only by hand. It costs one Ruby setup per formal change. Once Lean runs
  inside Syrus (INTEGRATION.md, layer 7), the same specs become a Syrus
  grader.

## Initial mode per model

A first assignment, to be confirmed model by model as each is reviewed:

| Mode | Core models |
|---|---|
| `fixture` (exists) | AutoApproval, TrainEvidence, EpicTurn, QueueExecution (orphaned queue job), ReviewBarrier, ReadySet, PluginDeletion |
| `fixture` (built since) | SignerPrefix, ApprovalEffectBacking, ClosedIntent, WakeupChain, SupersededCiRepair (`moot_block?`, which `superseded_ci_repair_start_block?` and the queued path read) |
| `sampled` (built since) | LandingUnitCycle (`no_landing_unit_cycle`), LandingOrder (`dependency_order` and `ordered_landing_units`), SlotCapacity (rebase slots; the landing lanes are still unchecked) |
| `fixture` (reassessed) | RetryTermination (`landing_deferral`): one automatic step of the landing loop, the decision behind the model's landing counterexample and its ranking function, driven through the landing Workflow's create and failure and `LandingFailureHandler`. The ladder, identical-failure budget and outage window are proved over counts and constants; a fixture of `outageAdmitted` would re-check two constants, and a `simulator` check of the retry ladder is still the useful next one. |
| `simulator` | the kernel (Reconciler and its repairs; `spec/services/work_engine/lean_oracle_conformance_spec.rb`) |
| `simulator` (built since) | CascadeReplay (`fail!`'s branch), ReopenedStepLiveness (the two queued-Step checks), ApprovedProgress (`blockage_for`'s naming, without lanes), BranchBound (`try_node_for`), LockOrder (`Syrus::LockOrder::Checker` over every transaction's locks) |
| `fixture` (converted from `none`) | StackConflictRecovery (`after`, `validationAfter`): the conflict or clean replay is built in real git, the agent's answer and the grade loop's verdict are inputs, and the real Try around pr_open is played through StepDispatcher (`BackfillL`); MergeExclusion (every interleaving of three writers' real entry points, replayed in Fibers, `BackfillH`); CacheLease (every sequence of acquire, expire and release, `BackfillI`); BuildAdmission (every schedule of two `Orchestrator#claim`s in Fibers, `BackfillJ`) |
| `none` | none left in core |
| `pending` | everything else until reviewed |

Plugin packages, from the lean-bug-hunter session:

- `local_backups`: `AbandonedReplication.released` and
  `RecoveryPreflight.ready` are `fixture`. This is the pilot for the
  per-package oracle. Both take Bools that Ruby derives from records, so the
  `domain:` note names each derivation and how a nil or failing input maps
  to it. From `AbandonedReplicationSweep#call`:
  - `leaseExpired`: `lease_expires_at IS NULL OR lease_expires_at <= now`.
    A missing lease counts as **expired**, so it does not collapse to false.
    The release re-check under the lock agrees (`present? && > now` skips).
  - `claimedByConfigured`: the replication's `destination_identity` is in
    the set of identities owned by enabled destinations that are
    configured. A destination that lacks `configured?`, or whose
    `configured?` raises, counts as configured and keeps its uploads.
    `destination_identity` is never nil (`null: false`, presence-validated),
    so every replication can be claimed.
  - `allDestinationsIdentified`: no enabled destination has a blank
    identity. One blank identity releases nothing.
  - Only `uploading` replications are inputs at all.

  So nothing in Ruby falls outside the model. The spec still drives each
  mapping (nil lease, raising `configured?`, blank identity) to the
  matching model case, on top of the 8 model cases.

  From `Recovery::Preflight`:
  - The model's five `Unknown`s are exactly `UNKNOWN_CODES`. An
    unrecognised `--allow-unknown-<code>` raises in the constructor, so the
    accepted set can't grow past the model.
  - `ready` covers only the unknowns. A known mismatch (destination,
    versions, plugins, encryption, in-flight work) blocks independently, so
    the spec sets every known check to pass and varies only which facts are
    missing and which codes are accepted: 32 × 32 = 1,024 cases.
- `coworkers`: `BackgroundRunPersistence` was first planned as `none`
  (`side_effect`: `finalize_background!` is a git push and merge). Built as
  `fixture` instead: that push's outcome is the model's input, not what it
  decides, so the spec stubs it per case and runs each operation (`persist`,
  both posts) from every recorded merge state, comparing the record, whether
  it finalized, and what it posted. `at_most_one_message` still covers the
  interleavings.
- `scheduled_tasks`: fire-window and occurrence decisions are likely
  `fixture` or `sampled`. To be decided when that package lands.

## Steps

Each step is one commit with its specs, in order:

1. `SyrusModel.Oracle.Protocol` (with the PRNG) and core `syrus_oracle` on it,
   rooted at `SyrusModel.Oracle.Main`. The kernel is the first model; `spec/support/lean_oracle.rb` switches to
   `answer kernel.reconcile`.
2. Port the seven fixtures to the protocol and the shared case shape; add
   `FormalConformance`. Remove `syrus_fixtures`; formal CI loops over
   packages.
3. `conformance:` in `FormalMirrors` (missing reads as `pending`) and
   `spec/architecture/formal_conformance_spec.rb`. Backfill the seven
   existing fixtures.
4. SignerPrefix: the first new fixture, with its `domain:` note.
5. local_backups: the first plugin oracle (`local_backups_oracle`), two
   fixtures, specs under `plugins/local_backups/spec/formal/`.
6. The `oracle-conformance` CI job (`formal-oracle-ci.yml`).
7. Backfill `mode:` for the remaining core models from the table above. Plugin
   packages are backfilled by their owner's pass. Built as the five `none`
   declarations; a `fixture`, `sampled` or `simulator` declaration needs its
   fixture or spec to exist (the architecture spec enforces it), so each of
   those lands with its model's own step.

## Open

- **The `oracle-conformance` job.** Is one more Ruby setup per formal change
  acceptable, or should simulator specs wait for layer 7 and run as a Syrus
  grader instead? Decided: built
  as its own workflow, since without it those specs never run.
- **A ratchet on `pending`.** After the backfill, should the architecture spec
  forbid new `pending` entries, or only cap their count? Proposed: cap the
  count. New plugin packages land before their conformance is decided.
