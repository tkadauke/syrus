# Conventions

Conventions are mandatory repository-wide implementation, review, migration,
testing, localization, documentation, and plugin-boundary practices. Repository
maintainers own the shared rules; subsystem maintainers own narrower additions.
Prefer executable enforcement when a rule can be checked reliably.

Read the guide that matches the work in front of you:

- [Rails and services](rails-and-services.md) — service boundaries, registries,
  APIs, credentials, and repository integrations.
- [Background jobs and queues](background-jobs-and-queues.md) — queue placement,
  scheduling, concurrency, and process supervision.
- [State machines](state-machines.md) — AASM transitions and lifecycle
  propagation.
- [Database and migrations](database-and-migrations.md) — persistence,
  ownership invariants, migration safety, and backfills.
- [Testing and workspace safety](testing.md) — the test quality catalog
  (rules T1–T12 and the review checklist), test seams, diffs, and workspace
  isolation.
- [Go to… keyboard verification](go-to-keyboard-verification.md) — native browser matrix and automated shortcut checks.
- [Runtime lifecycle acceptance](runtime-acceptance.md) — the deterministic
  Runtime provider fixture and the production slow-startup acceptance rerun.
- [Frontend](frontend.md) — React routing, interaction patterns, and visual
  consistency.
- [Handled frontend errors](handled_frontend_errors.md) — reporting taxonomy,
  expected-control-flow exclusions, and the migration ratchet.
- [Localization](localization.md) — frontend and backend user-visible copy.
- [Plugins](plugins.md) — lifecycle, registration, boundaries, plugin-owned
  coverage, and the [full authoring reference](plugins/authoring.md).
- [Prompts and agent tools](prompts-and-tools.md) — prompt composition, chat
  orientation, and invocation limits.
- [CLI and desktop](cli-and-desktop.md) — Go CLI and Electron application
  conventions.
- [Documentation policy](documentation-policy.md) — public, operator, plugin,
  and repository documentation ownership.
- [Deployment](deployment.md) — single-host Docker distribution and image
  lifecycle.
- [Design-system ESLint ratchet](design_system_eslint_ratchet.md) — enforced
  semantic UI rules and ratchet workflow.
- [Semantic UI](semantic_ui.md) — component semantics and accessibility
  conventions.
- [Style-debt report](style_debt_report.md) — report-only frontend debt
  measurement.
- [Server localization](server_localization.md) — Rails localization rules.
- [Process execution](process_execution.md) — subprocess execution and
  cancellation conventions.
- [Rollout compatibility](rollout_compatibility.md) — safe mixed-version
  deployment practices.
- [App-setting scope audit](app_setting_scope_audit.md) — setting ownership and
  scoping checks.

Executable workflow instructions remain in [`.claude/skills/`](../../../.claude/skills/),
and component-level contracts remain next to their implementations. The legacy
[conventions reference](../../../.claude/reference/conventions.md) is only a
compatibility pointer to this index.

Return to the [engineering documentation index](../README.md).
