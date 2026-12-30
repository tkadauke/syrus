# Syrus — agent guide

A multi-user, cross-repo issue→PR automation harness. Owns the
deterministic plumbing (clones, branches, PRs, cleanup) so the
agent can focus on writing code. See `README.md` for the human pitch
and `ROADMAP.md` for milestone planning.

## Repository hygiene

**Never name a private Syrus instance's records in prose.** `JOB-<id>`,
`EPIC-<id>`, `WF-<id>`, `RUN-<id>`, chat IDs, private instance hostnames, and
private repository incident labels must not appear in comments, spec
descriptions, commit-adjacent docs, or any file under `config/syrus_docs/` /
`website/` / a plugin's `docs/`. They mean nothing to anyone outside that one
instance, and they go stale the moment the record is archived.

The moment this bites is right after you debug a production incident, when
the natural thing to write is `# Regression for WF-29556:` or
`# this was JOB-409's root cause`. Write the *explanation* instead — the
identifier was only ever standing in for it:

```ruby
# Bad                                  # Good
# Regression for WF-29556: ...         # Regression: ...
# the WF-480 run storm                 # a production run storm
# matching JOB-5025's delete-only …    # matching the previous delete-only …
# WF-28163 ran 14 of them one at a …   # a production workflow ran 14 of them …
# Part of EPIC-27: groundwork for …    # Part of the access-control work: …
```

This is about prose, **not** about identifier-shaped strings:

- Test fixture values are fine as-is. `run_id: 149674`, `slug: "JOB-874"`,
  `EPIC-7` in a component test — leave them alone, don't renumber them.
- Format examples are fine: `syrus checkout JOB-<id>`, "accepts `JOB-123`,
  `job-123`, or `123`", `JOB-42` in a CLI doc.
- `docs/plans/**` is exempt — it is the designated home for
  instance-specific evidence, alongside the operator conversation.

`spec/architecture/no_private_instance_identifiers_spec.rb` enforces the
comment half of this mechanically; the docs half is on you.

## Stack

Rails 8.1.4 · Ruby 3.4.10 · SQLite (dev/test) / MySQL (prod) ·
Solid Queue + Solid Cache + Solid Cable · React + TypeScript via Vite ·
TanStack Query · Tailwind via `tailwindcss-rails` · Go CLI under `cli/` ·
Electron desktop under `desktop/` · Octokit for GitHub.

## Architecture in 60 seconds

External polling drives everything — no inbound GitHub callbacks. `PollAllRepositoriesJob`
fans out to one `PollRepositoryJob` per active repository, which lists
issues with the configured trigger label. Each new labeled issue creates
a `Job` (the *thread*), which auto-creates an initial `Workflow` (the
*attempt*), which auto-enqueues its first `Step`'s `Run`. `PollAllPullRequestsJob`
does the same for PR review feedback, creating follow-up `Workflow`s on
existing `Job`s; `PollAllExternalOpenPrsJob` ingests opt-in externally
filed PRs as reviewable `external_pr` Jobs.

The state machines (AASM):

```
Job (one per issue):       triaging/backlog/queued → running → implemented/approved/landing → closed
Workflow (one per attempt): queued → running → succeeded | failed | cancelled | blocked
Step (one per step):        queued → running → succeeded | failed | cancelled | skipped | blocked
Run (one per step):         queued → running → succeeded | failed | cancelled | skipped | blocked
```

`Job` carries the GitHub identifiers (issue + PR numbers, branch name) and
the credential mode captured at creation time (`app` or `pat`).
`Workflow` is the top-level unit for a single attempt; it owns a chain of
`Step`s and a shared workspace at `$SYRUS_DATA_ROOT/workflows/<workflow_id>/`.
Each `Step` dispatches to a `Steps::` handler and owns one `Run`. `Run`
carries per-attempt state — prompt, agent metadata, diff, PR copy.

Distributed grader Steps are the exception to that shared-workspace model.
They run from a recorded `WorkflowSourceSnapshot` in a detached immutable
checkout, and may reuse a worker-local prepared dependency layer keyed by the
repository's prepare plan and worker capabilities. Treat the snapshot as the
grader's source of truth; do not assume a grader reads the live mutable
workflow checkout. Commands run through `Execution::Router`: enabled
`:execution_backend` providers may claim a request, otherwise core uses
`Execution::Local` unless the workload policy is fail-closed. Keep alternate
execution and confinement in that provider contract rather than branching in
grader or chat call sites.

Required review gates are evidence about one exact implementation HEAD. If a
repair advances HEAD, the old evidence is superseded and every required review
must approve the new commit before downstream work may run. Missing review
steps are rematerialized, while dispatch and reconciliation fail closed by
cancelling unsafe queued downstream work. Optional reviews do not participate
in this immutable-HEAD barrier.

`Job#kind` is registered through `Job::Kind`: built-ins include `issue`
(labeled work item), `cron` (scheduled fire), `direct` (operator prompt),
`main_grader` and `deploy` (infrastructure), and `external_pr` (an ingested
outside PR). Investigation-only Jobs are a flag on investigable kinds, not a
separate kind. Plugins may contribute additional kinds through
`:workflow_kinds` (for example, Coworkers contributes its background task
kind); do not hard-code kind lists.

**WorkUnit / WorkIntent / WorkDefinition** (`app/models/work_unit.rb`,
`app/models/work_intent.rb`, `app/services/work_definitions/`) is the
ownership/scheduling layer above the AASM machines, not a replacement for
them: `WorkUnits::Launcher.start!` still always
falls through to `StepDispatcher.start_workflow`, which remains the actual
execution engine. `WorkIntent` is the durable "we want this work done"
record; `WorkUnit` is one runtime attempt at it, holding `WorkUnitLock`s
(mutex per job/epic/repo/landing-slot) and `WorkUnitMember`s.
`WorkDefinitions::Base` subclasses (built-ins plus plugin contributions —
`Initial`, `Rebase`, `AutoMerge`, `MergeTrain`, `JobBundle`, etc., registered
by kind) centralize retry/lock/landing policy that used to be scattered across
`StepDispatcher` and landing-queue services. `WorkUnits::PathOwnership` maps
each concrete path
(retry/resume/pause, auto_merge/merge_train/stack_rebase, reconciler repairs)
to WorkUnit ownership directly. The old shadow-mode and ownership-cutover
feature flags have been removed; compatibility now lives in
presentation/diagnostic fallbacks, not in the launch funnel.
`WorkEngine::Reconciler` targets repairs at `WorkUnit`/`WorkIntent` records
first. Admin surface: `/admin/work_units`, with normal Job-page WorkUnit
internals gated by `AppSetting.show_work_unit_debug?`.

Jobs and Workflows carry a `PlannedExecutionRequirement` for the mutable
primary implementation workspace. Its placement contract is explicitly
declared (currently by OS, defaulting to Linux), never inferred from proposal
prose. Immutable distributed grader targets have a separate capability
contract from `.syrus.yml`; target requirements may additionally constrain
architecture, toolchain, and runtime. Workers advertise capabilities via
`SYRUS_WORKER_CAPABILITIES` plus local probes, and `RunQueueResolver` routes or
blocks starts (`no_capable_worker`) when no live worker satisfies the applicable
contract. See the placement architecture rather than treating the two
contracts as interchangeable.

**Repository content** (`app/services/repository_content.rb`) is how Syrus
reads a repository without cloning it: the pre-workflow `.syrus.yml` read,
preview projects, skills, the Job source browser and diff viewer, `read_pr`.
`RepositoryContent.for(repository).resolve(ref)` gives an immutable revision;
`tree`/`read`/`changes` read at it and are cached. Answers come from
`repository_content_provider` plugins, replicas before upstreams:
`git_mirror` (a local mirror service run through `plugin_runtime`) first,
`github_host` (the GitHub API) after. `NotFound` is a final answer;
`Unavailable`/`Unsupported`/`UnknownRevision` fall through to the next
provider, and `Truncated` carries a partial answer only display code may use.
Never read content through `GithubClient` directly --
`spec/architecture/repository_content_reads_spec.rb` enforces it -- and never
treat `Unavailable` as "the file does not exist". Core specs read through a
fake provider by default (`spec/support/repository_content.rb`,
`stub_repository_content`).

## Progressive disclosure

`AGENTS.md` is a symlink to this file. Keep the root guide slim enough for
Muse-backed agents to load at startup, and put deep detail behind explicit
references instead of expanding this file in place.

Read the reference file that matches the work in front of you:

- [Engineering documentation](docs/engineering/README.md) — agent-neutral
  routing, ownership, and precedence for current engineering knowledge.
- [Architecture](docs/engineering/architecture/README.md) — domain model,
  workflow execution, repository content, chat, plugins, and frontend.
- [Formal models](docs/engineering/architecture/formal-models.md) — the Lean
  models in `formal/`; read before changing code a `mirrors.yml` lists. When
  the mirror spec flags a model, update the model rather than only the hash
  (`bin/formal-mirrors --update` runs its conformance spec first), and run
  `bin/check-formal` after changing anything under `formal/`.
- [Conventions](docs/engineering/conventions/README.md) — focused implementation,
  frontend, plugin, migration, deployment, and testing guides.
- [Operations](docs/engineering/operations/README.md) — deployment, production
  debugging, and workflow recovery.
- [Maps](docs/engineering/maps/README.md) and
  [pitfalls](docs/engineering/pitfalls/README.md) — subsystem navigation and
  recurring failure modes.
- [.claude/skills/implement/SKILL.md](.claude/skills/implement/SKILL.md) —
  live implement-step prompt instructions.
- [.claude/skills/rebase/SKILL.md](.claude/skills/rebase/SKILL.md) — live
  rebase and stack-rebase prompt instructions.
- [.claude/skills/syrus-debug/SKILL.md](.claude/skills/syrus-debug/SKILL.md) —
  live operational debugging instructions.

## Conventions summary

Public docs, operator docs, prompt source, plugin boundaries, localization,
CLI/API behavior, desktop behavior, workflow registries, credentials, queues,
migrations, and tests all have detailed rules in
[engineering conventions](docs/engineering/conventions/README.md). Before
editing any of those surfaces, read the relevant focused guide and follow the
local convention instead of inventing a parallel pattern.

High-frequency reminders:

- **Public website/docs stay current.** Product-facing behavior changes must
  update `website/` in the same PR.
- **Keep searchable harness docs audience-safe.** `config/syrus_docs/` is
  searchable by chat and implementation agents working on any project. Put
  only behavior and functionality needed to use Syrus there: `.syrus.yml`
  keys, operator settings and feature flags, workflow steps and trigger kinds,
  review/grader/landing/merge behavior, MCP tool semantics, permission behavior
  as it affects agents, and user-visible features. Internal-only changes such
  as response compression, payload shapes, caching, or polling do not require
  a `config/syrus_docs/` page.
- Keep contributor conventions in `docs/engineering/conventions/`; internal
  architecture, data models, and telemetry in `docs/engineering/architecture/`
  (with maps in `docs/engineering/maps/`); runbooks for running, deploying,
  scaling, and upgrading Syrus in `docs/engineering/operations/`; plugin-
  authoring guidance in `docs/engineering/conventions/plugins.md`; durable
  choices in `docs/engineering/decisions/`; and recurring failure modes in
  `docs/engineering/pitfalls/`. Do not put internal code/class/file/database
  details, telemetry or audit tables, internal data APIs, incident post-mortems,
  or historical “we used to” material in `config/syrus_docs/`.
- Preserve `AGENTS.md -> CLAUDE.md`; edit the shared guidance through this file.
- Add new Job, Workflow, or Step metadata in `Job::Kind`,
  `Workflow::TriggerKind`, or `Step::Kind` rather than scattering constants;
  plugin-owned workflow kinds belong behind the `:workflow_kinds` provider.
- Do not add core references that make bundled plugins undeletable; plugin-owned
  tools, docs, routes, and specs belong with the plugin.
- Plugins may only use core through the declared `Syrus::Host` API. Before
  finishing any change under `plugins/`, run `bin/check-plugin-boundaries`
  (seconds) and fix what it reports; it is a required grader, and a plugin
  reaching into a core internal is the most common avoidable grading failure.
- Localize user-visible SPA copy with i18next and server/API copy with Rails
  I18n; add matching English, German, and Latin keys, and keep machine-readable
  API error codes separate from translated messages.
- New chat-facing MCP tools need an explicit rendering decision: add a tool card
  under `app/frontend/routes/chat/tool_cards/` or
  `plugins/<name>/app/frontend/tool_cards/`, or register an explicit
  `generic`/`hidden`/`deferred` status in
  `Admin::McpToolCardCoverage::EXPLICIT_CARD_STATUSES`.
- Bump the top-level JSON API `v` only for breaking payload changes. Syrus
  supports one current version with no compatibility shims, so update the web,
  ActionCable, inline bootstrap, desktop, and CLI consumers in the same change.
- **Collapsed tool-card headers are operator design-locked.** Every collapsed
  generic, core, plugin, pending, completed, failed, grouped, and single-call
  tool card is exactly one visual line at every width, ordered disclosure
  marker, non-wrapping title, outcome pill, optional metadata/count pills, then
  a clipped or ellipsized details preview using only the remaining width.
  Preview whitespace is normalized; pills never wrap, stack, reorder, or
  disappear; and the row never creates horizontal overflow. Full details remain
  available after expansion. Tool-specific cards may provide labels and
  summaries but may not alter this shared geometry. The shared implementation
  and its component, browser-geometry, and architecture assertions/fixtures
  must not be removed, weakened, or updated to permit wrapping without explicit
  written approval from Thomas Kadauke.
- Searchable/filterable product surfaces use the shared Filters AST and
  `FilterBar`; deliberately decide whether the surface also needs
  `SmartFolder` persistence. SmartFolder-backed endpoints must return and
  apply the same effective filter and include the shared contract examples in
  `spec/support/shared_examples/smart_folder_filter_bar_contract.rb`.
- When drafting work for chat, keep proposals finishable inside one bounded
  implementation attempt. Do not ask a Job to dogfood, burn in, monitor
  production, or wait for future operator action; avoid brand-new Epics with
  only one child Job.
- Generate migrations with `bin/rails generate migration`, make them idempotent,
  and avoid JSON column database defaults on MySQL.
- Use `git diff <base>...HEAD` for three-dot diffs.

## Tests are not optional

**Every PR must include tests for the behavior it changes. PRs without
tests will not be merged.** This applies to every kind of change —
new features, bug fixes, refactors, plumbing, "trivial" tweaks. If
the change is too small to justify a test, the change is too small
to need a PR; fold it into something testable.

What "with tests" means here:

- **New behavior** → a spec that fails without your change and passes
  with it. If you can't write one, the behavior isn't well-defined yet.
- **Bug fix** → a regression spec that reproduces the bug. The fix
  without the spec is half a fix; nothing stops it from regressing.
- **Refactor** → existing specs must still pass, AND if the refactor
  touches an under-tested area, add the missing coverage as part of
  the same PR. "I didn't change behavior" is not a free pass.
- **Anything touching the agent loop, RunJob, AgentInvocation, MCP,
  or the polling jobs** → exercise it with the existing test seams
  (`RunJob.agent_runner`, `PrSummarizer.runner`, WebMock for Octokit,
  stubbed AgentInvocation Result). These seams exist precisely so
  every code path can be tested without shelling out to real claude
  or hitting real GitHub.

If the test would require infrastructure that doesn't exist in the
test environment (e.g. SolidQueue tables aren't loaded in test —
test runs single-database), stub the boundary and say so in a
comment. Don't skip the test.

**Tests pin behavior, not implementation.** A good test fails when the
behavior it protects breaks, and stays green through a correct refactor or an
unrelated change landing beside it. Most merge-train grade failures are tests
that broke this way. Before writing or reviewing specs, read the test quality
catalog in [testing conventions](docs/engineering/conventions/testing.md); in
short:

- T1 Assert outcomes, not interactions.
- T2 Mock only boundaries you do not own, and let unrelated calls through.
- T3 Never pin an incidental count.
- T4 Check a property of every member, not the list or its size.
- T5 Match structured values, not message text.
- T6 Test through the public interface (no `send`, no `instance_variable_get`).
- T7 Build state through factories and real code paths.
- T8 A test owns its world; shared stubs are permissive by default.
- T9 Synchronize on events, never on wall-clock time.
- T10 Budgets assert scaling, or a ceiling with stated headroom.
- T11 Prove the test fails without the change, with a message naming the breakage.
- T12 Frontend tests find what a user sees and wait for state.

Reviewers run the catalog's checklist on every changed spec and report
findings by rule number. When a test fails only in combination with another
change, fix the test's coupling instead of updating its expected value.

The suite is large. During implementation, run the narrowest useful local
validation: the exact failing example, the smallest affected spec file, or the
focused frontend test file. Syrus runs typed framework graders from
`.syrus.yml` after agentic steps for broader feedback.
