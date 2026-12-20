# Formal models (Lean 4)

An experiment in proving properties of the workflow engine and reconciler.
It is **independent of the Rails app**: nothing here is loaded by Rails or run by a
grader. `spec/architecture/formal_mirrors_spec.rb` ties it to the Ruby it mirrors.

## Running

```sh
brew install elan-init     # once; installs the toolchain pinned in lean-toolchain
cd formal
lake build                 # checks every proof and every counterexample
```

Plugins keep their own models in `plugins/<name>/formal/`, a Lake package that
requires this one by path ([PLUGINS.md](PLUGINS.md)). Build one with
`cd plugins/<name>/formal && lake build`. CI runs the core build and every
plugin package's build on every change to `formal/` or `plugins/*/formal/`
(`.github/workflows/formal-ci.yml`). How the models will stay in sync with the
Ruby and plug into Syrus is planned in [INTEGRATION.md](INTEGRATION.md).

A green build means every theorem is proved and every `example ... := by decide`
counterexample was evaluated and holds. There are no `sorry`s; the headline
theorems depend only on Lean's standard axioms (`#print axioms`).

## Keeping a model in sync with the Ruby

Each model mirrors specific Ruby methods, and its `formal/mirrors/<Model>.yml`
records which ones, with a hash of each method's source. A plugin uses the same
per-model layout under its own `formal/mirrors/`, with paths relative to the plugin root;
`bin/formal-mirrors` checks and updates every manifest. `spec/architecture/formal_mirrors_spec.rb`
fails with "`<Model>.lean` may be stale" when a mirrored method changes:

1. Read the changed method next to the model it names.
2. If the behaviour the model describes changed, update the model and
   `lake build`.
3. Run `bin/formal-mirrors --update` to record the new hashes, and commit the
   model, its mirror file and the Ruby change together.

`bin/formal-mirrors` (no flag) lists the stale mirrors without changing
anything. A method is named by its file, the innermost class or module that
defines it, and its name (`self.` for a singleton method). When you add a model
that mirrors code, add a new per-model manifest. Go and TypeScript functions
use `function:` entries. Run `bin/generate-formal-imports --write` after adding
a Lean file; `bin/check-formal` verifies the generated package root.

Coverage items likewise live independently in `coverage/items/<item-id>.json`;
areas and open questions live in `coverage/areas.json` and
`coverage/needs_you.json`. New findings go in `findings/<finding-id>.md`; the
historical consolidated log remains in [FINDINGS.md](FINDINGS.md).

## Checking a model against the code

For a pure decision function, the package's oracle writes the model's answer
over every small input to `fixtures/<name>.json`, one `{"input", "output"}`
case per line, and a spec under `spec/formal/` runs the real Ruby on the same
inputs and compares. That is the check a proof cannot make: that the model is
the code. [ORACLE.md](ORACLE.md) has the protocol and the plan for the
remaining models.

```sh
lake build syrus_oracle
.lake/build/bin/syrus_oracle list                    # every model and its mode
.lake/build/bin/syrus_oracle fixture auto_approval   # one fixture
./regenerate-fixtures                                # every package's fixtures
```

Formal CI runs `regenerate-fixtures` and fails if a committed fixture differs,
is missing or is no longer listed, so a model change regenerates its fixture in
the same change. To add one: in `SyrusModel/Oracle/Decisions.lean`, give the
model typed input and output records (their field names are the keys the spec
reads) and a `Model.ofFn` or `Model.ofPartial` with every small input as
`cases`; add it to `decisionModels`; run `./regenerate-fixtures`; and write the
spec with `FormalConformance.cases("<name>")`.

## What is modelled

The ownership layer: `WorkIntent`, `WorkUnit`, `WorkUnitLock`,
`WorkIntents::TerminalUnitSync`, and the reconciler's classifiers and repairs for
those records (`classify_*work_unit*` / `classify_*work_intent*` and their
`RepairExecutor::Policies`). Each Lean definition mirrors one Ruby method as
written, including the guards it does *not* have. The modelling simplifications
are listed at the top of `SyrusModel/WorkUnits.lean`.

| File | Contents |
|---|---|
| `SyrusModel/WorkUnits.lean` | States, world, lifecycle operations, invariants |
| `SyrusModel/Reconciler.lean` | Classifiers and repairs |
| `SyrusModel/Proofs.lean` | Invariant preservation, repair soundness and idempotence |
| `SyrusModel/LockSafety.lean` | Lock mutual exclusion for running units |
| `SyrusModel/Counterexamples.lean` | Concrete worlds where a property fails |

## Results so far

Proved, for worlds of any size:

- Every lifecycle operation (`block!`, `unblock!`, `mark_running!`,
  `mark_terminal!`, `preempt!`) and every modelled repair preserves:
  only active units hold locks, and an active unit's intent is open.
- `preempt!` never rewrites a `succeeded`/`failed` outcome.
- Repairs clear the issue they target and are idempotent.
- `classify_terminal_work_units_with_active_locks` cannot fire on a state the
  lifecycle methods produce; it only catches corruption from elsewhere.
- **Lock safety:** if each Workflow has at most one WorkUnit, any sequence of
  lifecycle steps keeps every running, conflict-enforcing unit holding its own
  locks, so two such units never need the same key at once.

Counterexamples (leads to check against the Ruby, not automatically bugs):

1. Finished units are re-entrant: the lifecycle methods have no state guard.
   This is by design, since retries reuse the unit.
2. The one-unit-per-Workflow assumption is load-bearing. With two units on one
   Workflow, the "same runtime owner" skip in `ensure_active_locks!` lets a key
   escape to an unrelated unit while the first is still running. The schema
   does not enforce uniqueness on `work_units.workflow_id`.
3. An intent with one succeeded and one failed unit is satisfied or failed
   depending on repair order. Ruby's classifier order makes success win
   regardless of which attempt is newer.
4. After `cancel_active_work_unit_without_workflow`, the intent stays
   `requested` with no active unit, and an unscoped reconcile considers the
   world clean. The classifiers that relaunch such an intent only run when the
   reconcile is scoped to a `work_intent_id`, and no production caller passes
   one.

## DOC-44 Phase 1 kernel (`SyrusModel/Kernel/`)

The focused models above were each built around one finding, over a fixed
`Fin n` universe. The kernel is the shared core DOC-44 Phase 1 asks for:
WorkIntent → WorkUnit → Workflow → Step → Run plus locks, as id-keyed lists,
so the same definitions run in the executable oracle on JSON input and are
reasoned about in proofs.

- `Kernel/Basic.lean`: states, the world, and `Valid` (unique ids, referential
  integrity, one active holder per lock key).
- `Kernel/Reconcile.lean`: the terminal-cleanup family (`diagnose`,
  `reconcile`) with `reconcile_idem` (reconciling twice is reconciling once)
  and `diagnose_reconcile` (no own issue survives), over arbitrary worlds.
- `Kernel/Examples.lean`: small worlds checked by `decide`; the first oracle
  and conformance fixtures.

- `Kernel/Preservation.lean`: `reconcile_valid` (a valid world stays valid) and
  repair scoping (a record changes only under its own finished Workflow).

- `Kernel/Dependencies.lean`: the four satisfaction modes, with `never_both`
  (never satisfied and terminally failed at once) and `closed_decided` (a closed
  upstream Job always decides its dependency); found F48.

- `Kernel/Json.lean`: the canonical JSON schema (schema version 1) and
  `validB`, the executable validity check, with `validB_sound` (it never calls
  an invalid world valid).
- `Oracle/Kernel.lean`: the `kernel.reconcile` oracle model. For one world it
  answers validity, issues, the reconciled next state, and the issues left in
  it (always none, by `diagnose_reconcile`, and printed so consumers can
  check). `syrus_oracle` (`Oracle/Main.lean`) serves it over the shared oracle
  command line (`Oracle/Protocol.lean`, [ORACLE.md](ORACLE.md)). Malformed
  input exits 2 with an `error` object.

```
lake build syrus_oracle
.lake/build/bin/syrus_oracle list
.lake/build/bin/syrus_oracle answer kernel.reconcile < contracts/work_engine_traces/lost_cleanup.json
```

`contracts/work_engine_traces/` holds the first canonical fixtures (DOC-44,
"Shared contract corpora").

Phase 1 is complete in this scope.

## DOC-44 Phase 2: Ruby simulator conformance

- `WorkEngine::CanonicalWorld` (Ruby) exports a database world in this schema.
  Its spec mirrors `Valid`, so an export the oracle would reject is caught
  without Lean.
- `spec/services/work_engine/lean_oracle_conformance_spec.rb` loads every
  simulation scenario in `spec/fixtures/work_engine_simulations/`, exports it,
  and runs both the Ruby reconciler and `syrus_oracle`. It projects both
  diagnoses onto the targets the kernel models and requires them to agree. It
  runs only where the oracle is built, so the regular suite does not need Lean.

The first pass agreed on 96 of 99 scenarios. Two differences came from the
projection: Ruby releases a unit's locks inside its outcome repair, so it does
not report them separately. The third was a kernel bug. The kernel cancelled a
failed Workflow's queued tail, which retry-from-failed-step continues through
(decision NY4). `World.stepStale` now encodes that, and every proof still
holds. All 99 scenarios agree now; the case is a fixture
(`failed_with_queued_tail.json`, `Examples.failedWithQueuedTail`).

The comparison also runs at the start of every simulation tick (a
`tick_observer:` seam on the simulator), so the intermediate worlds the engine
passes through are covered: all 99 scenarios agree at every tick.

`spec/services/work_engine/lean_oracle_differential_spec.rb` generates random
worlds from real records: two launched Workflows plus a seeded list of
Workflow, Step, unit and extra-Run mutations, with hour-old timestamps so no
grace period applies. It diagnoses each world with both engines and shrinks any
disagreement to a minimal mutation list (`SYRUS_LEAN_DIFF_SEED` and
`SYRUS_LEAN_DIFF_WORLDS` replay or widen a run). The comparison it shares with
the conformance spec lives in `spec/support/lean_oracle.rb`.

The first 200 worlds shrank to two disagreements, both kept as permanent
examples in that spec:

- **Kernel gap.** The kernel left an active Run on a finished Step of a live
  Workflow alone. Ruby skips it as obsolete (`active_run_on_terminal_step`).
  The kernel now does too: `fixRun` cancels a Run under a finished Workflow and
  skips an active Run on a finished Step (`runStale`, `runTarget`, issue
  `activeRunOnTerminalStep`). `reconcile_idem`, `diagnose_reconcile` and
  `reconcile_valid` still hold, and the scoping theorem now reads "a Run is
  changed only if its Workflow or Step has finished, and only to an inactive
  state". Fixture: `active_run_on_finished_step.json`,
  `Examples.activeRunOnFinishedStep`. The oracle reports `kernel-0.3`.
- **Ordering exception.** The kernel gives a unit its Workflow's outcome in the
  same pass that cleans up the Workflow's Runs; Ruby waits for the Runs to go
  (`next if workflow.runs.active.exists?`) and reports the outcome on the next
  pass. The projection drops the kernel's outcome issue while the Workflow
  still has active Runs. (That the two orders end in the same state is
  observed, not proved.)

After the fix, 1,000 generated worlds across three seeds agree, and all 99
scenarios agree at every tick.

Phase 2 is complete in this scope.

## Next steps

- Model unit creation (`Launcher#instantiate`) so retries and new attempts are
  part of the reachable state space, not just operations on existing units.
- Workflow / Step / Run state machines and the terminal-descendant repairs.
- Conformance: export model traces and replay them through
  `spec/fixtures/work_engine_simulations` so the model cannot silently drift
  from the Ruby.
