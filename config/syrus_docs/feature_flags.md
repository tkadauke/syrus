# Feature Flags

Syrus uses feature flags to gate experimental and operational behaviors. Flags are declared in `config/features.yml`, parsed through `FeatureRegistry`, and toggled in the admin UI under the Features tab (or via Rails console: `Feature.find_by(slug: 'slug').update(enabled: true)`).

## Coworker connected accounts

`coworker_connected_accounts` is off by default and must be enabled before a coworker can be bound to or use a connected account. Enable it only after coworker sandboxing, confirmation for edits to standing instruction files, and unified permission enforcement for coworkers are in place. Connected-account credential access checks the flag at use time.

## Coworker custom environments

`coworker_custom_environments` is off by default and gates every coworker environment behavior: seeding `environment/Dockerfile`, `environment/environment.yml`, and `environment/smoke-test` in a coworker's persistent workspace, validating that source, capturing immutable source snapshots for builds, and selecting a published custom image for a new turn. At admission, each turn records one immutable image digest and runtime ABI and keeps that binding for the turn; later publication cannot switch it. With the flag off, new turns use the active standard Syrus base while custom revisions remain preserved. The seeded Dockerfile installs the smoke test on the image's executable path so candidate verification can run it while the production workspace mount is in place. Edits to those files use the ordinary coworker workspace file tools.

Enablement fails closed until the admin Features readiness report confirms the required plugins, role-scoped registry credentials and standard-base namespace, confined isolated builder, build-egress rules, current scanner evidence, compatible promoted standard bases, a live confined worker with passing provider/ABI/cache/termination probes, live build/control/cleanup queue consumers, and bounded runtime-image retention. Disabling the flag is never readiness-gated: subsequent coworker turns immediately select the standard base, while the generic Runtime Image Service (including repository devcontainer namespaces) continues operating.

When enabled, coworkers use `inspect_coworker_environment`, `request_coworker_environment_build`, `request_coworker_environment_publication`, and `request_coworker_environment_rollback` for audited lifecycle transitions. Build, publication, and rollback remain permission-governed. Inspection and lifecycle results expose safe summaries rather than restricted build logs or scanner evidence, and durable chat events report build, verification, approval, publication, rollback, incompatibility, and revocation outcomes.

Administrators can inspect restricted verification evidence and run reason-required publication, rollback, revocation, reset, rebuild, re-verification, termination, and reconciliation actions from a coworker's Environment tab. Actions re-check the live revision and image state when they execute. Reset, revocation, termination, and reconciliation remain available while the feature flag is disabled so operators can repair preserved state safely.

All flags are typed booleans. A declaration can also set `experimental: true`
to mark a beta/experimental capability. Those flags stay visible in Admin →
Features and carry a Beta/Experimental badge, but admins cannot enable them
until the instance has enabled beta mode (`AppSetting.beta_mode_enabled`).
Beta mode is a broad instance-level capability gate: it does not enable any
feature or plugin by itself, it only allows admins to explicitly turn on
beta/experimental capabilities. Most flags default to `false` (disabled);
`epicless_job_bundling`, `coding_mode`, and `persistent_mcp_sidecar` default to
`true` (enabled) — all are code-complete, well-tested, and gated by
product/security choice rather than incompleteness. `local_mode` defaults to
`false`: it opens an exec bridge onto the operator's own machine, which is too
consequential for a Labs-default-on toggle on a fresh install. `visual_review`
no longer has an instance-wide Feature flag at all (see its own section below)
— it is unconditionally on by default, controllable only per repository via
`.syrus.yml`. An instance that explicitly turned a still-flagged feature on or
off keeps that choice: `Features::SyncFromYaml` only seeds `enabled` from
`default` for a brand-new `Feature` row, never overwriting an existing operator
override when the YAML default changes. Keep the YAML declaration,
`FeatureRegistry` metadata, and this reference aligned when adding or changing
a flag.

## chat_speech_to_text

**Category:** Labs · **Beta/experimental**

Enables microphone dictation in Syrus Chat. `ChatSpeechToText::Capability` combines the flag with a configured backend provider to expose up to three modes: `backend_streaming` (an ActionCable channel, `ChatDictationChannel`, which rejects the subscription unless the flag is enabled), `backend_batch` (`POST /api/v1/app/chats/:chat_id/speech_to_text`, gated by a `require_speech_to_text_feature` `before_action`), and a client-side Web Speech API `browser` fallback that needs no backend.

Backend providers are supplied by enabled `speech_to_text_provider` plugins; core registers none by default. `SYRUS_STT_PROVIDER` optionally pins a plugin provider by `provider_key`, otherwise Syrus uses the first available plugin provider. When no backend provider is available, backend modes report `unavailable_reason: "provider_unset"` and the UI falls back to browser speech recognition when possible. Audio is capped at 10 MB / 120s per request.

## coding_mode

**Category:** Labs · **On by default**

Enables Coding Mode for Syrus Chat. When active, the chat workspace gets a writable full clone so the agent can implement code directly during a chat session instead of just planning. New chat-authored work starts on the repository default branch; accepted `submit_coding_changes` captures the committed stack from its submit base to the current HEAD, publishes that HEAD to an immutable `syrus/chat-<chat_id>-handoff-<pending_action_id>` branch, dispatches a `coding_handoff` workflow, and leaves the chat checkout at the submitted HEAD. Follow-up submits from the same continuous checkout use the prior submitted HEAD as their diff base and create a `JobDependency` on the prior handoff Job when that prior HEAD is the direct stack base. Existing Job work can still use that Job's branch and hand off with `complete_implement_step`. Handoff paths require operator confirmation before dispatching automation unless an active coding/local Chat Goal has `auto_submit_jobs` enabled; in that case `submit_coding_changes` records the pending action and auto-enqueues its confirmation. Once dispatched, the workflow owns grader repair with fresh workflow-agent turns; the original chat is only notified passively.

Coding Mode chats also expose `reset_workspace` as the explicit fresh-main escape hatch. With no confirmation it is a status-only no-op that reports the checkout path, current branch/ref, default branch ref, dirty state, committed-ahead count, linked coding Job if any, valid next handoff lanes, and prep status. If the checkout has uncommitted changes or commits ahead of the default branch, the tool refuses to reset unless called with `confirm_discard: true`. A confirmed reset discards local work, moves the checkout back to the repository default branch tip, clears dirty checkout state, records the submit lineage as fresh-main, and queues `ChatWorkspacePrepareJob`; the next `submit_coding_changes` starts a new independent handoff stack and will not depend on the prior handoff Job. This is separate from `cancel_coding_checkout`, which uses the existing Coding Mode takeover-cancel flow to release the active checkout/takeover state and does not preserve code changes.

**Workspace reclamation.** A Coding-Mode checkout (writable full clone + installed dependencies) is commonly 1–2 GB, so Syrus reclaims that disk aggressively while never losing work:

- **After accepted `submit_coding_changes`** — once capture publishes the immutable handoff branch and the `coding_handoff` workflow starts, Syrus keeps the chat checkout at the submitted HEAD so the operator and agent can continue iterating from that exact state. Disk is not reclaimed on submit; use `reset_workspace` to intentionally abandon that stack and start fresh from the default branch.
- **After successful handoff workflow** — once graders pass and the PR is open, the checkout is already reproducible from remote state, so `ChatCodingWorkspaceReclaimJob` (on the `chat` queue) may free its disk.
- **When idle** — `WorkflowWorkspacePruneJob` reclaims checkouts inactive longer than `ChatWorkspace::RECLAIM_IDLE_CODING_AFTER` (48 h).
- **Under disk pressure** — when retained checkouts exceed `AppSetting.chat_coding_workspace_budget_mb` (10 GB on fresh installations; `0` = unlimited), the least-recently-active are LRU-evicted.

Reclamation is safe and transparent: before deleting, standalone default-branch chat work is backed up to a `syrus-wip/chat-<id>` tag ref, so Syrus never pushes local chat commits directly to `refs/heads/<default>`. If the checkout is on a non-default Job/user branch, Syrus pushes that branch and snapshots any uncommitted work to the same WIP tag. The session keeps `coding_checkout_branch` as the restore/source ref, so the next chat turn re-clones the ref and consumes the WIP snapshot before the agent runs — the agent cannot tell the workspace was ever removed. If a backup push fails, the on-disk checkout is preserved rather than deleted. See `AppSetting.chat_coding_workspace_budget_mb`.

**Multi-pod (Kubernetes) setup.** The four coding sidebar endpoints (`coding_files`, `coding_commits`, `coding_file`, `coding_diff`) proxy to a lightweight HTTP relay running on the `chat` queue worker. The relay address is recorded per-session in `chat_sessions.coding_relay_address`. For web pods to reach the worker relay, set `SYRUS_TERMINAL_HOST` to the worker pod IP via the Downward API field `status.podIP` on worker pods — the same setting used by the terminal feature. In single-host and Docker Compose deployments the relay binds to `127.0.0.1` and both web and worker share the same host, so no additional configuration is needed.

**`coding_files`/`coding_file` are not gated by this flag.** Those two read-only endpoints (file tree and file content) work for any chat with an attached repository regardless of mode, so a planning-mode chat gets a read-only Files workspace tab even when `coding_mode` is disabled instance-wide. `coding_commits` and `coding_diff` still require this flag — see [Chat](chat.md#repository-files-and-coding-mode-workspaces).

## local_mode

**Category:** Labs · **Beta/experimental** · **Off by default**

Enables the Local chat mode and the `syrus local` daemon command. The agent connects to a daemon running on the user's local machine via a reverse WebSocket tunnel to read/write files and run commands locally, without requiring a server-side clone. Pairing the CLI to a chat requires a `--chat`/`--token` command copied from the chat UI's Local Mode banner — see the Local Mode documentation for the full pairing flow. Off by default for fresh installs: it opens an exec bridge onto the operator's own machine, which is reasonable for a trusted operator who opts in but too consequential to ship on by default.

## landing_validation_prefetch

**Category:** Operations

Enables speculative landing validation for the next eligible same-repository
landing unit in the landing queue. After the current `auto_merge` or
`merge_train` workflow's landing graders pass, Syrus may dispatch an
infrastructure validation workflow for the next unit:

- `landing_validation` for the next ordinary owned-branch PR.
- `merge_train_validation` for the next Epic merge-train unit.

The validation workflow rebases or builds the next unit onto the predicted
post-merge tree, runs the same fast landing graders, and records a reusable
landing-validation artifact.

Actual publication remains serialized: speculative validation never pushes,
never runs `landing_fix`, never calls the GitHub merge API, and never moves the
Job into `landing`. If the previous Job fails to land, or if the later real base
tree/grader configuration/changed-file selection differs, Syrus discards the
speculative result and the normal `auto_merge` or `merge_train` workflow reruns
graders. The flag defaults to off because it spends grader capacity ahead of the
queue and may produce wasted work when the front unit fails.

## distributed_workflow_dag

**Category:** Operations

Enables the instance-wide side of the distributed workflow DAG execution
foundation. The flag is disabled by default and must be paired with a
repository opt-in (`repositories.distributed_workflow_dag_enabled`) before
newly materialized Steps can use non-legacy placement metadata. With either
side disabled, Syrus records every new Step as
`pinned_workflow_workspace`, preserving the existing serial, single-workspace
execution behavior. The repository opt-in is the repository-level kill switch
for distributed metadata.

When both gates are enabled, Step rows may record one of the explicit placement
policies documented in `workflow_steps.md`: `pinned_workflow_workspace`,
`immutable_source_checkout`, `control_plane`, or `external_context`. Parallel
grader rollout uses these distributed placement gates plus RunHostAdmission for
host pressure. Turning off the repository opt-in is the per-repository kill
switch back to serial in-workflow grading:
newly materialized graders stay pinned to the workflow workspace and do not
publish or fetch immutable source snapshots. The feature flag alone does not
enable distributed execution for a repository until that repository opts in.

## early_epic_dependency_execution

**Category:** Labs · **Experimental:** yes · **Default:** disabled

Allows an in-progress linear Epic to begin implementation before its upstream
Epic lands when both Epics use the linear policy, belong to the same
repository, and every upstream work Job has a branch and captured head SHA.
Syrus anchors the downstream Epic's unique root Job to the upstream Epic's
unique tail Job with the normal `parent_job` and `JobDependency` topology. The
initial Workflow records the selected parent branch, Job ID, and head SHA so
the fork boundary remains inspectable if the upstream stack later moves.

This relaxes execution readiness and approval timing. Downstream Jobs may be
approved while the upstream Epic is unfinished, but `Epic#dependencies_done?`
and merge-train dispatch and assembly remain strict, so landing still waits for
the upstream Epic to finish successfully. Missing branch/head identity,
cross-repository dependencies, multiple unfinished upstream Epics, and
ambiguous or nonlinear Job graphs remain blocked. Disabling the flag restores
strict admission.

Stack rebases and Epic restacks treat these anchored Epics as one continuous
stack. Starting at an upstream root traverses dependent Epics in order, while
starting at a downstream root preserves the current upstream tail as its base.
The workflow locks every participating Job and Epic for the duration of the
rebase. Disabling the flag restores single-Epic planning and locking.

## epicless_job_bundling

**Category:** Labs

Landing multiple approved epicless Jobs together as one atomic bundle, the
same way an Epic's children already land together via the merge train
(`MergeTrain`/`MergeTrainMember`) — Epic merge-trains and epicless Job
bundling are two scopes of one generalized atomic-landing-unit concept
(Epic-scoped or priority-tier-scoped), sharing the same underlying machinery
rather than a parallel implementation. `MergeTrain.epic_id` is
nullable and a `priority` column exists so a train row can be either
epic-backed (`epic_id` present, `priority` nil) or bundle-backed (`epic_id`
nil, `priority` present), enforced by a model validation. `LandingBundleAssembler`'s
priority-tier scope (candidate selection: same repository, epicless, approved, own-PR, grouped
into same-priority tiers, then by owner and by declared execution capabilities such as
`os` — a macOS Job is never bundled with Linux Jobs — minimum 2 members, dependency-ordered using both
`parent_job` and resolved `JobDependency` rows, capped at
`AppSetting.merge_train_max_size`) coalesces a dependency-connected set that
crosses the current cap when the connected set still fits under the cap; if it
would exceed the cap, the assembler keeps the safe split behavior and never
includes a dependent while excluding its prerequisite. `JobBundleDispatcher` (transactional
`MergeTrain`/`MergeTrainMember` creation, member locking, and dispatch of the
existing `merge_train` Workflow chain — mirrors `MergeTrainDispatcher`) are
wired into `LandingQueueProcessor`: `blockage_for` routes a Job off the
per-Job `auto_merge` path with a `waiting_epicless_bundle` blocked reason once
its repository has at least two same-tier epicless own-PR candidates, and
`try_land!`/`#call` dispatch `JobBundleDispatcher` for those Jobs the same way
they already dispatch `MergeTrainDispatcher` for Epic children. Landing units
are priority-homogeneous and never mix tiers — the existing urgent-preemption
check (`unrelated_urgent_job_active_for_repository?`) is unit-aware, so an
active urgent bundle still blocks non-urgent Jobs from landing exactly like a
lone active urgent Job always has. External-PR-tracked Jobs (`kind:
"external_pr"`, landed via `Workflows::ExternalPrMerge`) are never bundle
candidates and keep landing individually. Existing Epic merge trains are
unaffected either way. On by default; flip it off if a repository should keep
landing several small approved same-priority Jobs one at a time instead of as
a bundle.

A Job the assembler has already dropped does **not** block the bundle. The
assembler's default scope excludes any Job holding an active work unit, and
`JobBundleDispatcher` gates only on the members that will actually land. This
matters because `blocked` counts as active (`WorkUnits::Ownership::ACTIVE_STATES`
is `queued`/`blocked`/`running`), so work that can never finish — a `ci_failure`
repair blocked on `ci_repair_safety` against a base SHA that will not be graded
again — would otherwise veto every bundle in the repository indefinitely, with
the queue showing only `waiting_epicless_bundle` and no recorded failure. The
wider candidate set is still consulted, but only to *explain* a bundle that
cannot form (naming the workflow that removed a candidate instead of just
"fewer than 2 same-tier Jobs"), never to prevent one that can. Regression
coverage: `spec/fixtures/work_engine_simulations/blocked_ci_repair_does_not_block_job_bundle.yml`.

## persistent_mcp_sidecar

**Category:** Labs · **On by default**

Enables a worker-local persistent MCP sidecar daemon (`PersistentMcpDaemon`, built on `Puma::Server`) that boots once per worker, holds in-memory `MCP::Server` instances, and serves `/healthz` plus stateless HTTP transports bound to loopback only (`SYRUS_PERSISTENT_MCP_HOST`, default `127.0.0.1`; `SYRUS_PERSISTENT_MCP_PORT`, default `4805`). The chat transport lives at `/mcp`; workflow transports live at `/mcp/workflow/<role-token>` with one static server per workflow role so `tools/list` is role-scoped instead of a daemon-wide workflow superset. The goal is to avoid re-spawning a fresh stdio MCP sidecar process for every chat turn or workflow Run.

`ChatMcpTransportSelector` and `WorkflowMcpTransportSelector` each independently decide whether to route to the daemon (`:persistent`) or return a non-persistent `:stdio` decision; routing to the daemon requires the flag enabled, a passing daemon health check, and the daemon advertising the relevant capability. Claude can use HTTP MCP directly; stdio-only workflow and chat agent CLIs use `bin/syrus-mcp-proxy`, which forwards to the selected daemon with a short-lived invocation token instead of booting Rails with worker secrets in the agent process. Workflow proxy traffic goes to the role-specific daemon URL so `tools/list` is scoped to that workflow agent role. Workflow agents can still fall back to the direct per-run stdio sidecar when non-persistent. Chat stdio fallback stays supported without exposing secrets: when persistent chat transport is not selected, `ChatTurnJob` starts a worker-owned loopback compatibility daemon and points the stable chat server names at `bin/syrus-mcp-proxy`; if that fallback cannot start, the explicit unavailable responder reports the MCP failure. The resulting transport decision and reason are recorded on workflow step details or the chat's `artifacts["mcp_transport"]` for diagnostics, with chat stdio fallback marked as proxy-backed. No `AppSetting`/DB column controls this flag; when disabled, workflow agents keep their default stdio sidecar behavior and chat turns use the proxy-backed stdio compatibility path. On by default.

## emergency_land

**Category:** Labs

Enables the emergency-land escape hatch for Coding Mode: landing a Coding Mode chat's already-pushed branch immediately, bypassing Syrus's grader, adversarial-review, and visual-review pipeline. A second, explicit opt-in layered on top of `coding_mode` itself — `Feature.emergency_land_enabled?` also forces off in simple mode, same as `coding_mode_enabled?`/`local_mode_enabled?` — since this is materially higher risk than a normal Coding Mode handoff and should require a conscious instance-level decision, not just having Coding Mode on. Off by default.

`EmergencyLand::Permission.granted?(user:, repository:)` repository-scopes the action to `RepositoryPolicy#admin?` — an admin-tier `RepositoryMembership` (the FK repository owner is auto-seeded with one, see `Repository#seed_owner_membership`) or a global admin. No new role is introduced for this.

`EmergencyLand::Lander.land(job:, user:, client: nil)` is the backend capability: it opens the PR the normal way (`PullRequestOpener`) if one doesn't exist yet for the Job's already-pushed coding-mode branch, then merges it through GitHub's merge API the same way `Steps::AutoMerge` does. It never pushes directly to the default branch and never runs a grader or review step — it only skips Syrus's own gates, not GitHub's, so a real merge conflict still refuses. Because GitHub computes mergeability asynchronously for a newly opened PR, an unknown value is polled for up to about 30 seconds. A reported conflict refuses immediately; a value that remains unknown returns a distinct retryable refusal. On success it records a durable, queryable audit trail distinguishable from a normal graded landing: `closure_reason: "emergency_landed"` (added to `Job::SUCCESSFUL_CLOSURE_REASONS`), plus `emergency_landed_at`, `emergency_landed_by_user_id`, and `emergency_landed_by_membership_tier` (`"global_admin"` for a global admin with no repository membership, otherwise the confirming user's `RepositoryPolicy`-checked repository role at confirmation time).

Coding Mode chat agents can request this path with the `emergency_land` MCP tool when the flag is enabled. The tool is available only on the Coding Mode chat surface, and its description intentionally tells agents to call it only when the operator explicitly asks for an emergency or urgent land in the current turn, never as a proactive shortcut because graders are slow, tests are failing, or urgency was inferred. The tool validates the feature flag, Coding Mode chat state, linked coding Job state, pushed branch name, and repository-admin permission before it creates a pending action; validation failures return explicit MCP errors rather than silently no-oping.

Calling `emergency_land` does not land anything immediately. It creates a `ChatPendingAction` with `action: "emergency_land"` carrying the chat/session id, target Job id, and branch name for the operator to confirm; no Job, Workflow, or WorkUnit is created and no work enters admission control or a worker queue. The target must be the `coding` Job linked to that active Coding Mode chat, not an arbitrary captured branch. An optional `branch_name` is interpreted only as an already-pushed branch to record on that same Job after confirmation; omitting it uses the Job's recorded branch. `PendingActions::EmergencyLand` re-checks the feature flag, Coding Mode state, Job linkage, branch validity, and `EmergencyLand::Permission` at confirmation time before it calls `EmergencyLand::Lander.land(job:, user:)`, because permission and state can drift between the agent request and the operator's confirmation. The confirming user is the user passed into `EmergencyLand::Lander`, so the backend audit trail records the operator who confirmed the emergency landing.

The emergency-land pending action is mutually exclusive with the normal Coding Mode handoff confirmation for the same Job. `emergency_land` refuses when a `complete_implement_step` confirmation is already active, `complete_implement_step` refuses when an `emergency_land` confirmation is active, and the app handoff endpoint also refuses to create a normal handoff while emergency land is pending. Repeated `emergency_land` calls reuse only an identical action that is still queued, pending, or confirming. Terminal actions are never returned for a retry; failed, rejected, cancelled, and confirmed requests create a fresh confirmation. The chat surface has a dedicated `emergency_land` tool card so the confirmation request renders as a first-class pending action rather than raw JSON.

## unlanding

Experimental, off by default. Gates the creation of *new* unland operations (compensating rollback Jobs) for landed Jobs and Epics. It is a rollout safety control while the unlanding implementation accumulates real-world validation; it requires beta mode like other experimental flags.

Enforcement is server-side and converges on `Unlanding::Eligibility`, which `Unlanding::Create.plan!` and `.call!` consult before resolving any commit or creating a rollback Job or Workflow. When the flag is off: the App API preflight (`GET .../unland`) and mutation (`POST .../unland`) for Jobs and Epics return `unland_disabled`; Job and Epic detail payloads report `unland.available: false`, set `can_unland: false`, and omit `app_unland_path`; the `unland_job` and `unland_epic` Syrus Chat MCP tools are not advertised or callable; and pending-action confirmation rechecks the flag, so an action drafted while the flag was on fails after it is turned off.

Disabling the flag blocks only new unland operations. An existing rollback Job or unland Workflow stays visible, can be retried, and can finish; historical `unlanded_by` / `rollback_of` presentation is unaffected. The fast `unland` grader policy is unchanged.

Engineering-only rollout and instrumentation flags are documented in the [feature-flag architecture reference](../../docs/engineering/architecture/feature-flags.md).

## landing_lanes

**Category:** Labs · **Off by default**

Enables the landing-lanes observability experience: the compact dashboard strip, the full `/landing_lanes` page, and `GET /api/v1/app/landing_lanes`. When disabled, the strip is not rendered or fetched, direct page navigation shows the standard unavailable page, and the API returns a not-found `feature_disabled` response. The existing landing queue summary, repository landing concurrency, and all landing execution behavior remain available and unchanged.
