# Formal models

`formal/` holds Lean 4 models of the workflow engine, the reconciler and a
growing set of decision functions around them. Each model mirrors specific Ruby
methods as written, including the guards they do not have, and its theorems
either prove a property of that code or exhibit a concrete state where the
property fails. This page says what is modelled and what keeps the models true
as the Ruby changes. How to build and extend them is in
[formal/README.md](../../../formal/README.md); the integration plan is
[formal/INTEGRATION.md](../../../formal/INTEGRATION.md), and the plan for
plugin models, each kept in its plugin so it leaves when the plugin is
deleted, is [formal/PLUGINS.md](../../../formal/PLUGINS.md).

## What is modelled

- **The ownership layer:** `WorkIntent`, `WorkUnit`, `WorkUnitLock`, their
  lifecycle operations, and the reconciler's classifiers and repairs for them
  (`formal/SyrusModel/WorkUnits.lean`, `Reconciler.lean`, `Proofs.lean`,
  `LockSafety.lean`).
- **The reconciler kernel** (`formal/SyrusModel/Kernel/`), which the Lean oracle
  compares with the Ruby reconciler on every simulation scenario
  (`spec/services/work_engine/lean_oracle_conformance_spec.rb`).
- **One file per property** for most of `formal/SyrusModel/`: a decision
  function or a protocol (the ready set, the Epic turn, review barriers,
  merge-train evidence, row-lock order, landing slots, stacked-Job conflict
  recovery, plugin trust, backup retention, and more). Each file's header says
  which Ruby it mirrors and what it proves.
- **Capacity, progress and retry termination:** who may occupy a rebase slot
  or landing lane (`SlotCapacity.lean`), that an approved Job lands or carries
  a named blocker under stated fairness assumptions (`ApprovedProgress.lean`),
  and that automatic retries under a fixed failure classification stop, with a
  ranking function (`RetryTermination.lean`).
- **The coverage inventory**, `formal/coverage/items/*.json`: every reconciler
  issue kind and engine property, with whether it is proved, partly proved, or
  by design.

## What keeps the models true

| Check | Where | Fails when |
|---|---|---|
| The proofs build | `bin/check-formal`, run by formal CI (`.github/workflows/formal-ci.yml`) and by the `formal` grader in `.syrus.yml` on any change under `formal/` or `plugins/*/formal/` | a proof or counterexample no longer holds, a proof uses `sorry` or `admit`, or a committed fixture is no longer what its model answers |
| Drift detection | `spec/architecture/formal_mirrors_spec.rb`, `formal/mirrors/*.yml` and each plugin's equivalent directory | a method, constant, or Go/TypeScript function a model mirrors changed |
| Inventory of models | `spec/architecture/formal_model_inventory_spec.rb` | a Lean file has no per-model manifest (or infrastructure declaration), a model mirrors nothing, or more models are `pending` than before |
| Conformance | `spec/formal/`, `formal/fixtures/`, `spec/services/work_engine/lean_oracle_conformance_spec.rb` | the Ruby and the model answer differently on the same input |
| Inventory completeness | `spec/architecture/formal_coverage_completeness_spec.rb` | the reconciler emits an issue kind the coverage inventory lacks, or the inventory names one it no longer emits |
| Row-lock order | `spec/support/lock_order.rb`, `lib/syrus/lock_order.rb` | a transaction takes row locks out of `Syrus::LockOrder::MODELS` |
| Production alarms | `Invariants::ProvedUnreachable` in the invariant monitor (every 15 minutes), `bin/rails formal:alarms` | an issue kind marked `"expected": "never"` in its coverage item occurred in production |

A mirror names Ruby by file, innermost class or module (a `Name = Data.define
do` block counts as `Name`), and method (`self.` for singleton methods) or
`constant:`; Go and TypeScript code is named by file and `function:`. Mirror
what the model's definitions read, not only the entry point: the helpers,
predicates and lookup tables the decision depends on.

Every model declares its conformance in its `conformance:` block: `fixture`,
`sampled` or `simulator` when a spec compares it with the code; `interleaving`
when a `:ci_only` spec uses `run_concurrent_writers` to force concurrent Ruby
callers through a named barrier; `none` with a reason when no such check can
exist; and `pending` (with a note on what the check would compare) until one is
built. An `interleaving` entry must name an existing spec that uses the shared
helper. The number of pending models may only go down.

## When a check fails

- **A model may be stale** (drift detection): the failure names each model and
  its conformance spec. Read the changed code beside the model. If the
  behaviour the model describes changed, update the model (and its fixture),
  then run `bin/formal-mirrors --update`: it runs those conformance specs and
  records the new hashes only if they pass. A model without a conformance
  check can only be reviewed by hand, and the command says so. When the
  model changed, run `bin/check-formal` (on a Linux worker the image has
  seeded the Lean toolchain into the worker home; elsewhere the script
  installs it on first use) so the proofs and fixtures are checked before CI.
- **A conformance case disagrees:** either the model is out of date (fix the
  model and regenerate its fixture with `formal/regenerate-fixtures`) or the
  code changed a decision the model relied on (fix the code, or decide the new
  behaviour is intended and update the model).
- **A Lean file is not in the inventory:** add it to its package's
  `mirrors/<Model>.yml` with what it mirrors and a conformance block, or under
  `infrastructure:` with a note if it mirrors no code.
- **An issue kind has no inventory entry:** add an item naming it, and ask
  whether the state can be made unreachable instead of repaired.
- **A proved-unreachable state occurred:** the invariant monitor opens a
  `proved_unreachable` episode. A proof's assumption is wrong or a model has
  drifted somewhere the checks above cannot see; find which, and record it in
  a new file under `formal/findings/`.

Shell scripts (the desktop uninstaller, parts of the channel isolation) and
ActiveRecord macros (validations, AASM declarations, callbacks given as
blocks) cannot be mirrored; their models say so in their notes.
