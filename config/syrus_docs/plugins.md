# Plugins

Plugins add optional capabilities to Syrus without making every installation
pay their runtime cost. A plugin can contribute agent and chat providers, MCP
tools, input and source-control integrations, previews, graders and review
helpers, repository content, execution backends, workspace tabs, admin or
repository pages, search sources, scheduled work, and other focused product
features.

The complete installed inventory is available under **Admin → Plugins**. Plugin
authors should use the engineering plugin-authoring reference (`docs/engineering/conventions/plugins/authoring.md` in the Syrus repository); this page describes behavior that operators and agents need when using plugins.

Enabled, healthy plugins may also declare server-backed CLI commands. The CLI
catalog exposes nested command paths, summaries, positional arguments, and
flags in stable order. Execution uses the authenticated API user, so command
handlers must apply the same authorization policies as other requests. These
commands are non-interactive and non-streaming and return table, text, or JSON
results. Disabling a plugin immediately removes its commands from the catalog
and prevents execution.

The CLI fetches this catalog only while resolving a command that is not already
built in. It caches catalogs per instance with ETag revalidation and can use a
stale cached catalog while offline. Built-in commands take precedence over
catalog declarations. If neither matches, the CLI searches `PATH` from the
longest command path to the first word for a trusted `syrus-<path>` executable,
passes it the unmatched arguments, and exposes the configured instance and
token as `SYRUS_URL` and `SYRUS_TOKEN`.

`syrus plugin validate [DIR]` and `syrus plugin test [DIR]` run the plugin in an
isolated SQLite test host using the release-matched plugin-test container;
`test` continues through the plugin's RSpec suite. `--syrus-version` selects a
release, `--json` emits the stable final summary, and `--checkout PATH` uses a
contributor checkout. The container never receives instance credentials.

`syrus plugin pack [DIR]` validates the plugin and writes a deterministic
`.syrus-plugin.tar.gz` package. When a frontend source exists but its bundle is
missing, `--checkout PATH` uses that checkout's standard frontend builder.
Packages contain `package.json`, `CHECKSUMS.sha256`, and the complete plugin
tree under `plugin/`. The manifest records format version 1, plugin identity
and compatibility, declared capabilities and assets, public host APIs, and a
SHA-256 digest for every plugin file. Entries are sorted, timestamps are fixed,
and permissions are normalized, so identical inputs produce identical bytes.
`public_host_apis` inventories named `Syrus::Host::*` facades, not plugin interfaces.
Tar with gzip is used because it is streamable and supported by standard Unix,
Ruby, and Go tooling.
Packages may contain only regular files and directories. Absolute paths,
traversal components, links, duplicate entries, unlisted files, digest changes,
non-public host APIs, and third-party Ruby gem dependencies are rejected. The
validator also applies bounded file-count, individual-file, and total-size
limits. Package consumers and registry automation run
`bin/plugin-package-validate [--json] ARCHIVE`; a nonzero exit status means the
archive must not be accepted. Installer and registry integrations must consume
this same validation boundary instead of implementing parallel package checks.

Publishers create an Ed25519 key once with `syrus plugin keygen`, keep the
generated private-key file offline, and never commit or upload it. `syrus
plugin sign PACKAGE --key KEY` writes a detached signature over the package
SHA-256 digest. `syrus plugin verify PACKAGE --signature PACKAGE.sig
--trust-store TRUST.json` verifies provenance and prints `official`,
`verified`, or `community`; only an explicitly local package may be
`unsigned_local`.

The registry trust store lists each publisher's name prefix, publisher-key
SHA-256 fingerprint, and trust label, plus revoked keys and releases. A key may
sign releases only for its assigned prefix; installation checks the actual
signer, and holds signed local uploads to a declared prefix. Revocation always wins: a revoked
package is refused and an installed release is fleet-quarantined for removal.
A signature proves which private key signed the exact bytes. It does not
sandbox the plugin, review its code, or authorize its tools.

`syrus plugin registry list|add|remove|enable|disable` manages the connected
instance's sources and requires an administrator. Adding a registry requires
confirmation (or `--yes`) because publisher trust is scoped to that registry
and plugin capabilities are disclosure rather than enforcement. Search uses
all enabled connected registries and accepts `--registry NAME`; without a
reachable instance it falls back to `SYRUS_PLUGIN_REGISTRY_URL` or canonical.

`syrus plugin publish DIR --key KEY --repository OWNER/REPO` validates, packs,
signs, and uploads a GitHub release, then prints its registry entry. Passing
`--submit` uses the canonical registry's GitHub repository by default;
`--registry NAME` selects another configured GitHub registry and
`--index-repository OWNER/INDEX` overrides the selection. Submission explicitly
consents to opening the index pull request from the authenticated author's fork
and listing the release in `index.json`. Authentication is read from
`GITHUB_TOKEN` and is not printed or stored. The description and license default
to gemspec metadata; use `--description`, `--license`, or `--category` to
override registry metadata.

`syrus plugin new NAME` creates a complete external plugin project in `./NAME`
or the empty directory selected by `--path`. It rejects invalid Ruby namespace
names and names that collide with installed or CLI-bundled plugins. The
baseline includes a provider, three matching locales, host-contract specs, and
CI that runs `syrus plugin test`. `--frontend`, `--model`, and `--cli` add the
corresponding examples; `--syrus-version` overrides the generated
`requires_syrus` requirement.

`syrus plugin dev [DIR]` runs one plugin in a throwaway, release-matched Syrus
container backed by SQLite. It prints the local URL and the seeded sign-in
(`demo@syrus.local` / `password`), enables the mounted plugin, and reports its
health. Frontend source changes are rebuilt inside the container; reload the
browser to fetch the new content-hashed bundle. Ruby, manifest, and locale
changes restart Syrus and print the resulting health, including load failures.
Ctrl-C removes the container and its data volume unless `--keep-data` is used,
which retains the stopped container and prints its name for later inspection.

## Administrator actions for plugins and infrastructure

In **Actions**, search for a plugin or infrastructure command. Only administrators
can use these commands. If a selection expires, reopen Actions and select the
current target. A registry added again at the same URL needs a fresh selection.

- **Admin → Plugins** lets you configure enabled plugins, clear eligible local
  quarantines, and manage registries. **Edit registry** enables or disables a
  source. Environment-managed sources are read-only. You can disable the
  canonical registry but cannot remove it.
- Stage an installation, stored release, or removal, then review the capability
  changes. **Confirm staged changes** opens one pending change for approval.
  Discard a pending change to leave the installed version in place.
  **Delete release** requires a separate confirmation for an unused release.
  If the selection expires, choose **Close** and select the item again.
  Importing a lockfile stages changes and can replace pending work.
  Export a lockfile to preserve the current selection. Publish the desired
  revision before applying it. Applying the revision requests a fleet restart.
- **Environment operations** lets you audit or reconcile runtime images and
  cancel live builds. Review the platform and digest before promoting a
  coworker base or rolling back to a retired release. Changing the support
  deadline affects existing environments. Revocation blocks new launches and
  severe revocation can also stop running turns.
- **Publish macOS worker release** accepts a signed archive and its SHA-256
  digest for a new Git revision. Publication leaves the active release unchanged.
  **Activate release** starts an immediate rollout to all macOS workers.
  For a manual rollout, drain a worker to stop new assignments and advance
  the rollout as existing work finishes. Clearing a drain allows new work.
  Force termination can interrupt running work and requires confirmation for
  the current drain and active revision. A new drain needs fresh approval.

## Per-origin Job visibility

Repository membership remains the outer visibility boundary for Jobs. A plugin
may further restrict only Jobs created by that plugin's own origin. Core lists,
searches, counts, detail pages, and related Workflow or Run lookups honor that
restriction. Jobs from origins without a restriction keep normal repository
visibility, and global admins bypass origin restrictions.

Disabling or uninstalling the plugin removes its restriction. A plugin that
stores sensitive output must therefore clean up its Jobs or retain another
protection before it is disabled.

## Inventory, installation, and enablement

**Admin → Plugins** shows each installed plugin's name, version, enabled state,
category, description, dependency health, registered capabilities, usage
blockers, documentation, configuration, metrics, and operator links. The
inventory can be filtered by enabled state, author, extension point,
experimental status, category, or text. It intentionally has no saved
SmartFolders.

Installation and enablement are separate:

- **Installed** means the plugin gem is in the application bundle and the
  application has restarted. Its code, routes, frontend modules, translations,
  and migrations are present.
- **Enabled** means its runtime capabilities and product surfaces are available.
  Disableable plugins can be toggled from their inventory card or detail page.
- **Experimental** plugins also require instance beta mode. Beta mode only
  permits enablement; it never enables a plugin automatically.

New installations leave agent-provider plugins, Build Cache, Design Docs,
Spending Insights, Team Directory, Credential Store, and Git History disabled.
Credential Store and Git History are also experimental. Existing installations
keep their explicit enablement choices when defaults change.

### What a disabled plugin costs

Disabled plugin code is not eagerly loaded, although it remains available for
on-demand loading so enablement does not require a restart. Plugin migrations
always run during deployment regardless of enabled state; runtime toggles never
run migrations.

| Plugin state | Enabled-only effects | Cleanup effects | Eager loaded |
| --- | --- | --- | --- |
| Enabled | yes | yes | yes |
| Disabled, previously enabled here | no | yes | no |
| Never enabled here | no | no | no |

Cleanup effects remain active after disablement so records already created by a
plugin are not orphaned. A plugin that has never been enabled has no such data.

### Telling an admin a plugin exists

A disabled plugin may recommend itself when Syrus has concrete local evidence
that it would help, such as detected repository technology, configured database
adapters, worker hosts, recent agent activity, repository count, or Syrus
repositories. Recommendations are informational only, never gate work, and are
suppressed when there is no evidence or the plugin is already enabled.

## Installing an external plugin

External plugins run with Syrus’s database, filesystem, network and credential access.
Install only trusted, reviewed code. Plugins can use Rails and Syrus APIs but cannot add Ruby gems.
Declared capabilities do not restrict code. Normal tool permissions still apply.

In **Admin → Plugins → External**, upload a package or **Install** a saved release. **Delete** permanently removes an unused copy.
Syrus validates packages and signatures and rejects revoked releases. **Unsigned local** means no publisher signature.
**Uninstall** stages removal. Review capability changes, then confirm or **Discard**. Only confirmation changes desired state.

Syrus retries failed manifest writes automatically. For failed publication or a missing or invalid signature, choose **Retry publishing**.
If the revision stays at zero or the manifest stays stale, restore storage access and run `bin/rails plugin_desired_state:publish`.
It prints the revision, leaving it unchanged for a current signed manifest. **Apply changes** then restarts all processes, including busy workers.
Check **Convergence** for progress. Fix failed restart requests and retry. For degraded plugins check load errors, dependencies and quarantine.

Stage with `syrus plugin install PATH` or `syrus plugin remove NAME`. Scripts confirm with `--yes`.
`syrus plugin list` shows versions, trust, sources and health. Lockfiles preserve names, versions, digests, sources and registry provenance.
Imports require confirmation. The database remains authoritative.

`syrus plugin install NAME[@VERSION]` tries stored releases for rollback, then the registry (highest indexed semantic version by default).
`$SYRUS_DATA_ROOT/plugin-registry/index/NAME/VERSION.json` specifies `name`, `version`, HTTPS `artifact_url` and `signature_url`.
Downloads require a detached signature and follow the same validation, trust, storage and confirmation steps as uploads.

The built-in canonical registry is enabled by default and administrators can
disable it or add additional HTTPS or git+https registries. The legacy
SYRUS_PLUGIN_REGISTRY_URL setting adds a read-only source. Registry catalogs
show every source; bare installs prefer a canonical collision and require an
explicit registry for ambiguity among non-canonical sources. Trust and
revocations are isolated by registry, and non-canonical registries can grant
at most the `verified` label. Registry URLs are administrator-confirmed input.

Use `syrus plugin install NAME[@VERSION] --registry REGISTRY` to resolve an
ambiguous collision by registry name or ID.

Search returns only releases compatible with the running or connected Syrus
version and omits revoked releases. Registry errors are non-fatal, and a valid
cached index remains available when refresh fails.

For legacy hand placement, use the following stopped-process procedure.

Set `SYRUS_PLUGIN_PATH` to a root whose immediate children are complete plugin
directories. Mount identical contents read-only at that path in every web,
worker, setup, preview, and other container that boots Rails. Stage a complete
directory, stop the Syrus processes, swap the directory into the shared root,
run the normal deployment migrations, and restart every Syrus container.
Plugin migration directories are discovered automatically and run even when a
plugin is disabled. Installing, replacing, or removing a plugin always requires
a full restart; enabling or disabling an already installed healthy plugin does
not.

After restart, open **Admin → Plugins** to check the plugin's version, health,
dependencies, routes, and load failures before enabling it. `incompatible`
means its `requires_syrus` range excludes the running release. `failed` means
discovery or loading raised an error, and `skipped_dependency` means a required
plugin did not load. Syrus isolates those plugins and withholds their routes
and providers so other plugins and core can continue booting.

To remove a plugin, disable it and resolve any in-use blockers, stop every
container, move its directory out of the shared root, and restart all
containers. Uninstalling retains plugin data and migrations for rollback;
purging data is a separate destructive operation.

A plugin's full documentation lives under its own
`plugins/<name>/docs/syrus_docs/` directory. Removing the plugin therefore
removes its documentation too.

`search_syrus_docs` builds its corpus from core searchable documentation, every
enabled plugin's documentation, and a short generated teaser for each installed
but disabled plugin. The teaser explains that the capability is disabled and
how to enable it. Searching for the plugin by name boosts that teaser.

## Plugin categories

| Category | Purpose |
| --- | --- |
| Language & framework intelligence | Repository setup, review, tests, and ecosystem tools |
| Agent provider | Workflow and chat agent backends |
| Agent capability | Tools that expand what agents can do |
| Input source | Sources that create or update work |
| Platform delivery | External delivery channels |
| Connectivity | Network and hosting integrations |
| Observability | Operational and engineering insight surfaces |
| Collaboration | Shared search, documents, directories, and planning |
| Tooling | Optional operator and execution tools |

A category describes what a plugin is for, not which extension points it uses.

## Plugin dependencies and health

Plugins may declare hard dependencies, optional dependencies, and conflicts.

| Relationship | Behavior |
| --- | --- |
| `depends_on` | The dependency must be installed and enabled; enabling cascades to it. |
| `optionally_depends_on` | Extra behavior is available when the dependency is enabled. |
| `conflicts_with` | The two plugins cannot be enabled together. |

An enabled plugin is `degraded` when a hard dependency is missing or disabled,
or when an enabled conflict exists. A dependency cycle reports `cycle` for all
participants. Degraded and cyclic plugins keep their data and settings but
withhold their runtime capabilities; they do not prevent Syrus from booting.

An external plugin is `incompatible` when its `requires_syrus` requirement is
not satisfied by the running release. Syrus does not load the plugin or expose
its providers, and plugin health reports both the requirement and the running
release. When the running release is unknown, Syrus loads the plugin and notes
in plugin health that the compatibility check was skipped. Bundled plugins are
not checked because they ship with Syrus itself.

At discovery, Syrus statically scans an external plugin's Ruby files without
executing them. Registered `Syrus::Host` APIs are supported. Legacy APIs,
unsupported core references, literal dynamic core names, scan errors, and a
`requires_syrus` floor below the minimum derived from host APIs appear in
plugin health; direct unsupported references make the standalone scanner exit
non-zero. Literal names passed to `class_name`, `constantize`,
`safe_constantize`, or `const_get` are warnings because computed dynamic names
cannot be detected statically. The admin plugin detail page lists each finding
with its source file and line. Results are cached by Ruby content, so unchanged
plugins are not rescanned on every boot.

External plugin discovery, entry loading, engine construction, and provider
registration are isolated per plugin. A load error, syntax error, or other
exception marks that plugin `failed`; plugins with a hard dependency on it are
`skipped_dependency`. Duplicate external names are reported as
`duplicate_name`. None of these plugins contributes providers or routes, and
its engine declaration is made inert; the remaining plugins continue to load.

Bundled plugins remain
strict in development and test so defects are immediately visible; production
isolates and reports their failures in the same way as external plugins.

Enablement can cascade through hard dependencies. Disabling a dependency can
cascade through its enabled dependents, but the admin must confirm the complete
set first. Disablement is rejected with a `plugin_in_use` HTTP 409 response when
active records or another runtime blocker still use the plugin.

## Plugin lifecycle

| Operation | Runtime behavior | Data |
| --- | --- | --- |
| Disable | Capabilities withheld, UI hidden, work skipped, routes report `plugin_disabled` | retained |
| Uninstall | Gem removed and no longer registered after restart | retained |
| Purge | Plugin-owned tables, declared shared-table fields and rows, and contributed external resources removed | destroyed |

Installation and uninstallation are manual: update the bundle, run migrations,
rebuild frontend assets when needed, and restart application processes. Purge is
an explicit, destructive operation performed only after uninstalling:

```sh
bin/rails 'plugin:data[build_cache]'    # preview what purge removes
bin/rails 'plugin:purge[build_cache]'   # confirm and destroy plugin data
```

The preview includes plugin-owned rows and fields stored inline on shared core
tables when the plugin ownership manifest explicitly declares how to remove
them. Purge deletes those rows and fields before dropping plugin tables, so it
does not leave dangling plugin references in retained core records.

## Repository workflow behavior contributed by plugins

### Post-implementation review and adjudication

Post-implementation review is best-effort. A provider failure does not discard
the implementation; the step can be retried or skipped. When a grader failure
needs adjudication, Syrus asks enabled adjudicators in order. Repositories may
opt into known-flaky dismissal with
`known_flaky_failure_dismissal_enabled` and isolated-reproduction dismissal
with `isolated_repro_dismissal_enabled`.

### Grader types and retries

A grader may set `grader_type` to `type: rspec` to receive structured RSpec handling. Its
`fixed_full_path` identifies an exact test command, while `paths` and `phases`
describe selectable files and phases. A `base_retry` strategy controls how a
focused retry is formed:

- `plugin` delegates retry construction to the supporting plugin;
- `files_as_args` appends selected files to the base command;
- `full_command` runs the configured retry command unchanged.

### Prepare detection

When `.syrus.yml` has no explicit `prepare:`, enabled Ecosystem providers with
the `detect_prepare` capability inspect the repository and contribute setup commands. Typical
detections include Ruby
Bundler, JavaScript package managers, Python uv/Poetry/pip, Go modules, and JVM
Gradle or Maven wrappers. Commands run in priority order and identical commands
are deduplicated. Detected version files may cause the matching toolchain to be
installed through mise before setup. `prepare: []` or `prepare: false` opts out.

### Autofix, audits, affected tests, and review criteria

The Ecosystem family's `autofix` capability contributes formatters or safe autofixes.
Setting `formatters: []` opts into all applicable plugin defaults; an autofix
failure is reported but does not fail implementation. `dependency_audit`
adds ecosystem vulnerability checks. `affected_tests` expands changed
files into likely affected tests. `review_criteria` seeds relevant
repository review criteria without overriding repository configuration.

### Build-system imports

An Ecosystem provider implementing `target_graph` may import targets into `target_graph.imports`:

```yaml
target_graph:
  imports:
    - provider: example
      failures: strict # or warn
      config: {}
```

`strict` makes import failure fatal; `warn` reports the failure and continues.
Provider-specific settings belong under `config`.

### Execution backends

An `execution_backend` may accept work through the shared execution contract.
The bundled Container Execution backend accepts a grader only when
the plugin is enabled, an image is configured or resolved, Docker is reachable,
and every requested mount maps from the worker to the Docker host. If any
condition is unmet, execution falls back to the local backend unless workload
policy requires fail-closed execution.

## Runtime session tools

Runtime-capable plugins expose these tools in Coding, planning, and coworker chats (not Local Mode):

`runtime_list_providers`, `runtime_list_sessions`, `runtime_start`, `runtime_stop`, `runtime_inspect`, `runtime_input`,
`runtime_wait`, `runtime_snapshot`, `runtime_capture_artifact`, `runtime_build`, `runtime_get_capabilities`, `runtime_acquire_control`, and `runtime_release_control`.

They are gated by the `coding_mode` flag. Input, build/reload, and existing-session lifecycle mutations require independent agent-owned `input`, `build`, and `lifecycle` leases obtained through `runtime_acquire_control`; read-only inspection, waiting, and initial session creation do not. Provider mutations return and record lease attribution, release leases on every terminal path, and serialize with operator abort so no mutation begins after abort returns. A `runtime_input` result is returned only while the exact input lease that authorized it remains current; lease expiry, release, abort, or takeover quarantines a late result as diagnostic evidence without exposing its payload. Providers advertise supported viewport mutations in `capabilities.viewport`; invoke them through leased `runtime_input`. Browser accepts `{"type":"resize","width":390,"height":844}` for exact CSS-pixel dimensions and `{"type":"emulate",...}` with its advertised emulation fields. Unsupported operations are not advertised and return an actionable unsupported-event error.

`runtime_start` accepts `repository_id` or `repository_slug` to select an attached repository. Omit the selector only when the chat has one accessible repository; with several, the tool lists their slugs and IDs for an explicit choice.
The selected repository must be attached to the current chat and accessible to its user. Coworker product checkouts remain read-only; their Runtime Sessions use separate writable runtime workspaces. Startup refreshes those disposable product checkouts to the current repository default-branch revision before starting or reusing the provider. Browser sessions without an explicit port reserve the first available port starting at 3001, so concurrent attached repositories do not share a listener; an explicit occupied port fails startup. Readiness also requires the launched child to remain alive, and successful readiness opens that session's app URL in its own browser page. Session status exposes `source_revision`, `source_target_ref`, and `source_target_revision` in metadata so callers can verify the exact checkout. A refresh failure leaves the session failed rather than reporting stale source as running. Startup and build/reload have durable bounded operation state. The 45-second caller wait is independent of the provider's five-minute durable deadline and heartbeat evidence. If startup exceeds the caller wait, `runtime_start` returns the non-terminal starting session, active operation and deadline, plus an explicit `runtime_status` polling action; it does not return a failed tool call or require a replacement session. Reconciliation releases the operation fence only after that provider deadline elapses and its heartbeat is stale; a request handled by a different web process is not evidence that the provider process was lost. Inspect `runtime_status.operation` to distinguish active work, a retryable timeout, provider failure, normal completion, and successful late completion. `runtime_logs.operation_entries` contains the corresponding lifecycle/error evidence. Retrying `runtime_start` reuses the matching non-stopped session instead of creating a second provider resource, and build timeouts release the agent's build lease. One-off coworker background runs retain the originating chat for repository authorization, delivery, and explicit operator observation, while Runtime execution ownership and reuse are isolated to the durable Job across its Workflows and Run retries. Each Job receives a separate writable runtime checkout. Worker runtime tools list and implicitly resolve only that Job's sessions; ordinary chat tools resolve only interactive chat-owned sessions. When the Job becomes terminal, Syrus stops all of its provider resources with durable, retryable cleanup history. Preparation failures are returned directly instead of falling back to the coworker's home repository.

Status, session lists, the operator Runtime panel, direct browser tools, and generic provider actions verify provider liveness before reporting or using a session that claims to be live. A definitively missing process, registry entry, port, or relay durably changes the session to `failed` and directs the caller to `runtime_start` for recovery. Liveness probes use two bounded one-second attempts; exceptions and timeouts are recorded as retryable diagnostics without changing the session to a terminal state. Stopped and failed history is never probed, and list probes use brief caching plus bounded concurrency.

Plugins may declare `:secret_env` configuration whose value is read from the
process environment and is never stored in the database. Admins edit the other plugin settings (text, number, checkbox, credential dropdown) from the plugin's Config section; values are validated per field, and each change is recorded in "Config history". Secret values are never shown or recorded.

## Bundled plugins

The Admin inventory is authoritative for the plugins installed on a particular
instance. The standard distribution includes:

- `admin_mysql` — default-disabled MySQL administration and diagnostics.
- `agent_activity` — agent-session activity views; enabled by default.
- `agent_insights` — default-disabled operational insight generation; depends on Agent Memory.
- `agent_memory` — persistent agent memory tools and settings; enabled by default.
- `agy_agent` — default-disabled Antigravity workflow/chat provider; requires a saved Gemini key.
- `alertmanager_investigations` — default-disabled Alertmanager-driven investigations.
- `attention_report` — default-disabled operator attention reporting.
- `browser` — loopback-only browser tools for workflow agents; enabled by default.
- `build_cache` — default-disabled shared dependency/build caching.
- `claude_agent`, `codex_agent`, `muse_agent` — default-disabled workflow/chat providers.
- `cognitive_review` — default-disabled cognitive review, optionally enhanced by Agent Memory.
- `container_execution` — default-disabled Docker execution backend.
- `coworkers` — default-disabled persistent coworker tasks; depends on Scheduled Tasks.
- `credential_store` — experimental, default-disabled credential management.
- `design_docs` — default-disabled collaborative design documents with
  `list_design_docs`, `read_design_doc`, `list_design_doc_sections`,
  `propose_design_doc`, `comment_on_design_doc`, `suggest_design_doc_change`,
  `archive_design_docs`, and `delete_design_doc` tools.
- `discord` — default-disabled Discord delivery, available after bot configuration.
- `django` — default-disabled Django previews; depends on Python.
- `git_history` — experimental, default-disabled repository history views.
- `git_mirror` — default-disabled local repository mirror; depends on Plugin Runtime.
- `github_host` — enabled GitHub repository-content host.
- `github_source` — enabled GitHub issue/PR input and source-control provider.
- `global_search` — enabled cross-product search.
- `go` — enabled Go setup, review, formatting, audit, and affected-test support.
- `ios` — enabled iOS project intelligence.
- `java` — experimental, default-disabled JVM project intelligence; `kotlin` adds Kotlin/JVM support on top of it.
- `javascript` — enabled JavaScript/TypeScript setup, preview, review, autofix, and audit support.
- `k8s_cluster` — default-disabled Kubernetes tools; depends on Credential Store.
- `linear_source` — default-disabled Linear input source.
- `metrics_dashboard` — default-disabled plugin-hosted metrics dashboard.
- `monitors` — experimental, default-disabled deterministic end-to-end monitors: targets, versioned definitions, the rule service, the runner pool with its run state machine, TypeScript script steps, script assertions, shared modules and teardown, the top-level Monitors UI (monitors list, run inspector, monitor page, editing, targets, controls, and approval of loosening changes), and twelve typed MCP tools for administrators in chat; depends on Credential Store.
- `mockups` — enabled preview-panel tools: `write_preview_file`, `edit_preview_file`, `show_preview`, and `close_preview`.
- `mysql_db_browser` — default-disabled database connection and schema browser.
- `operator_briefing` — default-disabled operator briefing; depends on Agent Memory and Design Docs.
- `plugin_runtime` — default-disabled isolated runtime for plugin services.
- `python` — enabled Python setup, review, autofix, audit, and affected-test support.
- `ruby` — enabled Ruby setup, RSpec/RuboCop detail, review, autofix, audit, and affected-test support.
- `runtime_terminal` — default-disabled Runtime Session adapter; depends on Terminal.
- `scheduled_tasks` — enabled recurring and one-shot scheduled work.
- `sdlc_pipeline` — default-disabled repository delivery-pipeline view.
- `spending_insights` — default-disabled spending analysis.
- `syrus_dev` — default-disabled Syrus-development diagnostics and tools.
- `syrus-rails` — default-disabled Rails previews and tools; depends on Ruby.
- `tailscale` — default-disabled connectivity; depends on Plugin Runtime.
- `team_directory` — default-disabled operator directory and profiles.
- `terminal` — default-disabled interactive worker shells.
- `test_insights` — enabled test history, timing, and flakiness intelligence.
- `theming_tools` — default-disabled theme inspection tools.
- `throughput` — enabled delivery-throughput views, optionally integrated with Metrics Dashboard.
- `video_walkthroughs` — default-disabled narrated-video intake and analysis.
- `whisper_stt` — default-disabled local speech-to-text; depends on Plugin Runtime.
- `whiteboard` — enabled canvas tools: `read_scene`, `draw_shape`, `draw_text`,
  `draw_line`, `draw_arrow`, `draw_freedraw`, `draw_frame`, `draw_embed`,
  `draw_image`, `move_element`, `delete_element`, `update_scene`, `save_canvas`,
  `clear_canvas`, and `load_canvas`.
- `worker_timeline` — default-disabled worker and workflow timeline views.

## Capability families

Capability families declare provider capabilities, stability, composition
(`collect`, `broadcast`, `first_claim`, or `keyed`), and absent behavior.
Undeclared capabilities and providers from disabled or non-conforming plugins
are not called; Admin and `syrus plugin capabilities` show the declarations.
Core dispatches each call with one immutable repository, workspace, grader, or
Job context whose fields are additive. Providers read only the fields they need.
Calls share timing, timeout, health, and circuit-breaker isolation, so crashes
become neutral contributions. Missing keyed providers and intentional
`Syrus::Host::CapabilityValidationError` failures remain caller-visible.

## Background jobs

Plugin-owned Active Jobs subclass `PluginJob` and declare their owner with
`plugin :plugin_name`. They run on `plugin_<name>` by default, including jobs
from external plugins. Core jobs keep their existing queues.

The default cap is two concurrent jobs across a plugin's job classes. Raise it
with `plugin :plugin_name, concurrency: 5`, or use `queue_as` when one job has a
specific worker-placement requirement. Concurrency slots use a renewable
15-minute lease so long-running jobs remain capped while abandoned slots can
recover; plugins with an unusual recovery window can pass
`concurrency_duration: 30.minutes`. Ordinary failures retry five times with
polynomial backoff, then the job is discarded and recorded in plugin health.
The admin Queue and Plugins pages show plugin queue depth and failures.
