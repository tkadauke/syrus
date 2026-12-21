# Formal models for plugins

Plan for extending the Lean models from the core engine to the bundled
plugins. The core models (`formal/SyrusModel/`) cover the work engine and the
plugin host contract. They say nothing about what plugins do with that
contract, except `local_backups`, whose two models were the pilot for the
layout below. Two of the three fixes from
the 2026-12-04 production sweep were in plugins (F214 in `scheduled_tasks`'
Job creation path, F215 in `coworkers`), so that gap is where the next bugs
are.

## Rule: a plugin's models leave with the plugin

Deleting `plugins/<name>/` must leave every core check green, the Lean build
included. Core code already obeys this (`bin/check-plugin-boundaries`,
`PluginDeletion.lean`). The formal layer did not: `formal/mirrors.yml`
pointed at three `local_backups` methods, and two core models were about that
plugin, so deleting the plugin broke `bin/formal-mirrors`. The pilot fixed
that.

So each plugin gets its own `formal/` directory, with the same parts as the
core one:

```
plugins/<name>/formal/
  lakefile.toml        a Lake package that requires the core package by path
  lean-toolchain       the same pin as formal/lean-toolchain
  <Name>Model.lean     the package root, importing its modules
  <Name>Model/*.lean   the models
  mirrors/*.yml        one manifest per model for the code it mirrors
  coverage/            split inventory: areas.json, needs_you.json and one items/*.json per claim
  coverage.json        legacy inventory, with new claims optionally in coverage/items/*.json
  fixtures/            conformance fixtures, if the plugin has any
```

New and changed coverage records use the split `coverage/` layout. Packages
that have not otherwise changed may still carry their consolidated
`coverage.json`; the page builder reads both layouts while each package is
migrated independently.

What makes this deletable:

- **Dependencies follow the plugin graph.** A plugin package may
  `import SyrusModel.*` (the core models are its host API). Core never imports
  a plugin model, and the core lakefile names no plugin. A plugin's models may
  also import another plugin's models when the plugin hard-depends on it
  (`depends_on` in its manifest), with a `[[require]]` of that plugin's
  package in its lakefile, just as its Ruby may use that plugin. Deleting a
  plugin already deletes the plugins that hard-depend on it, so nothing is
  left pointing at a removed model. An optional dependency
  (`optionally_depends_on`) is not enough: its plugin can be deleted while
  the dependent stays.
- **Every tool finds plugin parts by globbing, never by a list.** The formal
  CI job, `bin/formal-mirrors`, the drift spec and the coverage page builder
  read `formal/` plus `plugins/*/formal/`. A deleted plugin is simply not
  found.
- **New coverage items are independent.** Existing items remain in
  `coverage.json` until migrated, but additions use
  `coverage/items/<item-id>.json`, matching the core registry layout.
- **Mirror paths stay inside the owner.** A plugin's `mirrors/*.yml` files list
  paths relative to the plugin root and may not leave it. A plugin model may
  mirror a core decision it consumes with an explicit `scope: core`; the
  manifest and model still disappear with the plugin. Core
  core `formal/mirrors/*.yml` may not name anything under `plugins/`. A plugin model
  that depends on a core method states the assumption in prose and relies on
  the core model that mirrors it.
- **An architecture spec enforces all of this**
  (`spec/architecture/plugin_formal_packages_spec.rb`). It checks four things:
  - core `formal/` names no plugin (Lean imports, `mirrors.yml` paths, plugin
    code paths in its coverage inventory);
  - no plugin mirror or model leaves its plugin;
  - no plugin model imports a plugin it does not hard-depend on;
  - each package uses the core toolchain pin, requires the core package and
    ignores its `.lake/`.
- **Deleting a plugin was tried for real.** For the pilot, a copy of the tree
  without `plugins/local_backups` passed `lake build`, `bin/formal-mirrors`
  and the coverage page build.

Per-plugin packages cost one Lake build per plugin with models, but each
build reuses the core package's compiled output, and the formal CI job only
builds the packages whose files changed (plus all of them when `formal/`
changes).

## Steps

0. **Pilot: `local_backups` (done).** `AbandonedReplication.lean` and
   `RecoveryPreflight.lean`, their three mirrors and the Backups coverage area
   (with NY21 and NY22) moved to `plugins/local_backups/formal/`, in the
   `LocalBackupsModel` namespace. The mirror checker, the coverage page builder
   and formal CI glob `plugins/*/formal/`. The deletion test is above.
1. Then the plugins below, in order. Each starts with a production sweep
   scoped to that plugin (reconciler activity, backend exceptions, failed
   runs), so the first invariants are ones production has already broken or
   strained. Then models, mirrors, conformance fixtures where a pure decision
   exists, and a coverage area with items marked open, partial or done.

## Priority

Ranked by how much state the plugin owns (locks, state machines,
uniqueness), whether it sits on the path of every workflow, and production
evidence. Tiers 1 and 2 have concrete first invariants. For later tiers the
invariants are to be derived from each plugin's sweep, and are listed only
where the code makes them obvious.

### Tier 1: stateful, with production failures

| # | Plugin | First invariants |
|---|---|---|
| 1 | `coworkers` | A background run's output is finalized (merged into the chat workspace) at most once per attempt. A recorded failure belongs to its attempt, so an automatic retry can succeed (F215). One live runtime session per chat, repository, provider and workspace. Review memory is persisted or the review fails, never a silent skip. |
| 2 | `scheduled_tasks` | Exactly one Job per occurrence. A failed occurrence is retried, never lost. The fire window reclaim loop terminates. Catch-up dates stay inside the catch-up window and are each journaled once. Pile-up policies never close a PR the task did not open. |
| 3 | `design_docs` | Not yet read. Collaborative Markdown documents with 36 files that lock or change state, so likely concurrent-edit and revision invariants. Its sweep comes first. |

### Tier 2: on the path of every workflow

| # | Plugin | First invariants |
|---|---|---|
| 4 | `git_mirror` | A replica that is unavailable or behind never answers `NotFound` as final; it falls through to the upstream provider. A resolved revision is immutable. |
| 5 | `github_host` | Same contract as the upstream provider: `NotFound` only for a revision GitHub resolved. `Truncated` answers are never used for decisions. |
| 6 | `github_source` | One Job per labeled issue and one ingestion per external PR, across concurrent polls. PR feedback creates one follow-up per review event. |
| 7 | `container_execution` | A command is claimed by exactly one execution backend. A fail-closed workload policy never falls back to local execution. |
| 8 | `plugin_runtime` | A plugin service process is owned by one worker at a time. A stopped or disabled plugin has no running process. |
| 9 | `credential_store` | A lease stays inside its scope and purpose, expires, and is never handed to another Run. Revocation ends outstanding leases. |
| 10 | `local_backups` | Abandoned replication and recovery preflight are modelled, in the plugin since the pilot. Retention and replication leases remain. |
| 11 | `s3_backup_destination` | An uploaded backup is complete before it is recorded as present. |

### Tier 3: stateful operational plugins

| # | Plugin | Notes |
|---|---|---|
| 12 | `build_cache` | Cache entries keyed by prepare plan and worker capabilities; a stale layer is never reused. |
| 13 | `main_branch_health` | Health records and settings; one verdict per main commit. |
| 14 | `browser` | Visual review runtime sessions; a review never approves without evidence. |
| 15 | `review_planning` | Optional self-review pass after the PR opens. |
| 16 | `review_workspace` | Review checkouts. |
| 17 | `cognitive_review` | Agent-authored review notes. |
| 18 | `sdlc_pipeline` | Pipeline definitions over core Steps. |
| 19 | `agent_insights` | 16 files that lock or change state; sweep first. |
| 20 | `operator_briefing` | Per-repository briefing surface. |
| 21 | `connected_accounts` | External account links and refresh; refresh failures must not lose a working link. |
| 22 | `alertmanager_investigations` | One investigation per alert group. |
| 23 | `linear_source` | One Job per Linear issue, as `github_source`. |
| 24 | `telegram` | Chat delivery channel: at-most-once delivery per message, account linking. |
| 25 | `discord` | Chat delivery channel, as `telegram`. |
| 26 | `mail` | Delivery channel. |
| 27 | `agent_memory` | Memory writes. |
| 28 | `cognitum_memory` | Memory writes. |
| 29 | `whiteboard` | Shared canvas in chat workspaces. |
| 30 | `mockups` | Planning-mode scratch previews. |
| 31 | `achievements` | Awards granted once. |
| 32 | `k8s_cluster` | Registered clusters with encrypted credentials. |
| 33 | `mysql_db_browser` | Registered external connections; read-only queries stay read-only. |
| 34 | `tailscale` | Node registration and lifecycle. |

### Tier 4: agent provider adapters

| # | Plugin | Notes |
|---|---|---|
| 35 | `claude_agent` | Session resume and transcript capture; a resumed session belongs to the same Run lineage. |
| 36 | `codex_agent` | As `claude_agent`. |
| 37 | `muse_agent` | As `claude_agent`. |
| 38 | `agy_agent` | As `claude_agent`. |

### Tier 5: read-only, analytics and presentation

Little owned state. Ordinary specs cover them well. Modelled only if a sweep
finds something.

| # | Plugin |
|---|---|
| 39 | `test_insights` |
| 40 | `throughput` |
| 41 | `spending_insights` |
| 42 | `agent_activity` |
| 43 | `worker_timeline` |
| 44 | `metrics_dashboard` |
| 45 | `attention_report` |
| 46 | `global_search` |
| 47 | `git_history` |
| 48 | `team_directory` |
| 49 | `syrus_coverage` |
| 50 | `syrus_dev` |
| 51 | `admin_mysql` |
| 52 | `video_walkthroughs` |
| 53 | `whisper_stt` |
| 54 | `theming_tools` |
| 55 | `runtime_terminal` |
| 56 | `terminal` |
| 57 | `calendar` |
| 58 | `personal_calendar` |
| 59 | `google_workspace` |

### Tier 6: language and framework knowledge

Stateless contributions (graders, prepare plans, skills). The Lean layer adds
little; their conformance is their specs.

| # | Plugin |
|---|---|
| 60 | `ruby` |
| 61 | `rails` |
| 62 | `python` |
| 63 | `django` |
| 64 | `go` |
| 65 | `java` |
| 66 | `kotlin` |
| 67 | `javascript` |
| 68 | `ios` |

## Decided

- NY53 (A, 2026-12-05): plugin models rely on core models and never mirror
  core methods. A plugin's `mirrors.yml` names only paths inside the plugin,
  so a core refactor never makes a plugin's mirrors stale. If a plugin proof
  needs core behaviour no core model covers, the core model is what is
  missing.
- NY54 (C, 2026-12-05): third-party plugins are decided later. The tools
  read only the built-in plugin root for now.
