# Formal models for plugins

Plan for extending the Lean models from the core engine to the bundled
plugins. The core models (`formal/SyrusModel/`) cover the work engine and the
plugin host contract. With one exception (`local_backups`, below) they say
nothing about what plugins do with that contract. Two of the three fixes from
the 2026-12-04 production sweep were in plugins (F214 in `scheduled_tasks`'
Job creation path, F215 in `coworkers`), so that gap is where the next bugs
are.

## Rule: a plugin's models leave with the plugin

Deleting `plugins/<name>/` must leave every core check green, the Lean build
included. Core code already obeys this (`bin/check-plugin-boundaries`,
`PluginDeletion.lean`). The formal layer does not yet. `formal/mirrors.yml`
points at three `local_backups` methods, and `AbandonedReplication.lean` and
`RecoveryPreflight.lean` are about that plugin. Delete the plugin and
`bin/formal-mirrors` reports three mirrors "not found".

So each plugin gets its own `formal/` directory, with the same parts as the
core one:

```
plugins/<name>/formal/
  lakefile.toml        a Lake package that requires the core package by path
  lean-toolchain       the same pin as formal/lean-toolchain
  <Name>Model.lean     the package root, importing its modules
  <Name>Model/*.lean   the models
  mirrors.yml          the Ruby methods those models mirror
  coverage.json        this plugin's area on the coverage page
  fixtures/            conformance fixtures, if the plugin has any
```

What makes this deletable:

- **Dependencies point one way.** A plugin package may `import SyrusModel.*`
  (the core models are its host API). Core never imports a plugin model. The
  core lakefile names no plugin, so deleting a plugin's package leaves
  nothing pointing at it. A plugin model may import another plugin's models
  only if the plugin declares that dependency in its manifest (`depends_on`),
  as with its Ruby.
- **Every tool finds plugin parts by globbing, never by a list.** The formal
  CI job, `bin/formal-mirrors`, the drift spec and the coverage page builder
  read `formal/` plus `plugins/*/formal/`. A deleted plugin is simply not
  found.
- **Mirror paths stay inside the owner.** A plugin's `mirrors.yml` lists
  paths relative to the plugin root and may not leave it. Core
  `formal/mirrors.yml` may not name anything under `plugins/`. A plugin model
  that depends on a core method states the assumption in prose and relies on
  the core model that mirrors it.
- **An architecture spec enforces all of this.** No `plugins/` path in core
  `formal/` (Lean imports, `mirrors.yml`, `coverage.json`). No plugin mirror
  leaving its plugin. No import of another plugin's model without a declared
  dependency. Each plugin's `lean-toolchain` matches the core pin.
- **The deletion check covers it.** Deleting a plugin in a scratch copy of
  the tree and running the formal checks there must pass. This goes in the
  plugin deletion plants spec as one more coupling kind.

Per-plugin packages cost one Lake build per plugin with models, but each
build reuses the core package's compiled output, and the formal CI job only
builds the packages whose files changed (plus all of them when `formal/`
changes).

## Steps

0. **Pilot: `local_backups`.** Build the package layout, the globbing in the
   tools and the architecture spec. Move `AbandonedReplication.lean`,
   `RecoveryPreflight.lean`, their three mirrors and the backups coverage area
   into `plugins/local_backups/formal/`. Prove deletability by deleting the
   plugin in a scratch copy and running `lake build`, `bin/formal-mirrors`,
   the drift spec and the coverage build.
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
| 10 | `local_backups` | Already modelled (abandoned replication, recovery preflight). Moves first, as the pilot. |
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
| 28 | `cognition_memory` | Memory writes. |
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

## Open

- Whether plugin models may mirror core methods at all, or only rely on core
  models. The proposal above says: rely on core models only, so a core
  refactor never makes a plugin's mirrors stale.
- Whether third-party (non-bundled) plugins get the same layout. The tools
  would pick them up from `plugins/*/formal/` either way.
