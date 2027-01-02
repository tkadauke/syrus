---
title: Plugins
description: How Syrus plugins extend UI, tools, prompts, graders, previews, and integrations.
---

# Plugins

## Action providers

Enabled plugins can contribute commands through `action_provider`. Owners supply labels, icons, aliases and eligibility rules. Commands can use the current record, a selection or an explicit target. The SDK supports browser operations and authorized target lookup. Mutations remain in the owning workflow, which checks permissions and revisions again. Registering an action does not add a Go to… destination or record a visit.

The **Actions** button on a report lists the commands available there. Search by name, move with ↑ and ↓, and press Enter to choose a command or target. The back arrow or Escape returns to the same search. Escape from the command list closes the menu.

- In **Spending Insights**, set dates, compare a previous or custom period, or pick a repository from the report. The daily chart supports 7-day and 30-day zoom. Copy its filtered link or export the visible daily amounts as CSV or JSON.
- In **Job → Tests**, filter failures or errors, inspect grader results, or compare two runs of the same grader on that Job. Comparisons include uniquely matched tests on the current page. Choose a failing test to open an editable draft Job. The draft separates untrusted test evidence from the instructions. Review it before submitting. Refresh if the results change.
- On a **Coverage** card, preview the report or select a file to highlight lines with zero hits while the hit map is available.
- In **Honors** or **Annals**, acknowledge or replay an award. Reset asks for confirmation and clears your own acknowledgments across both collections.
- In **Admin → Performance**, select an SQL sample to open the plan inspector. Running the query plan remains a separate choice.

### Administrator actions

Plugin commands open the selected configuration, registry or release in **Admin → Plugins**. If the registry changed or was removed and added again, select it again in Actions. Staging an archive, a stored release or a removal leaves a pending change. Review the capability differences and confirm each change before applying it. Importing a lockfile also stages changes. Applying a published revision requests a fleet restart.

**Confirm staged changes** opens the selected change with its capability differences. **Delete release** opens the selected stored release and asks you to confirm permanent deletion. If the selection expires, choose **Close** and select the current item in Actions.

Infrastructure commands can export the runtime image audit, queue reconciliation or request cancellation of a live build. Worker releases, drains and coworker base changes open a separate review in **Environment operations**. Check the worker, revision or image digest before confirming. Publishing a signed macOS archive requires a new Git revision. Activation starts an immediate fleet rollout. Force termination can interrupt active work and applies only to the selected drain on the active release. A new drain requires fresh approval. Revoking the active base blocks new launches until a replacement is active.

Administrators can use the Local Backups, Build Cache and K8s Cluster Viewer
action providers when those plugins are enabled. Choose a backup, pending
request, repository or cluster by name or identifier. Deleting or downloading
a backup, confirming a cache clear and managing cluster connections open the
owning screen. A cache clear request records the scope and reason and waits
for confirmation. In the cluster browser, pod logs retain the selected namespace.
If the cluster connection changes, select the cluster again.
**Copy resource name** copies just the name from the open resource details
or selected log pod.

## Navigation providers

Plugins can register read-only destinations through `navigation_provider`. A provider can contribute to All, join a standard category, or declare an ordered, localized tab. The SDK supports local matching and server search without requiring a search index. Saved identities resolve through the enabled owner under current permissions. A search plugin can discover a destination without owning it.

Go to… recognizes enabled slug prefixes automatically. For example, `JOB-123`, `job123` and `job 123` find the same Job. A bare number can match multiple accessible records. Plugins can supply a record-specific path with a query or fragment. Saved destinations use the current authorized path even when Global Search is disabled. Slug resolvers can implement `records_for(ids, user:)` to load authorized records in a batch keyed by numeric ID. Return direct app pages only. Redirects and non-page endpoints are excluded.

Owners resolve their batches independently, so a slow provider can time out while others return results. Query patterns support simple character classes and repetition on the last atom, such as `^BOOK-[0-9]+$`. The host skips registrations with unsupported patterns.

Keep registration metadata quick to load. Providers share a 150 ms allowance on each permission check. Route templates accept `:id` as a complete path segment, as in `/shelves/:id/books/:id`. Query strings must match exactly.

Providers can supply highlighted text segments with `excerptParts`. A provider that declares a fixed `queryRoute` can also offer a final link to full results. Syrus adds the current search text as the single `query` parameter and keeps it out of saved identities.

Global Search can find Design Docs and individual tests through enabled search sources. An indexed record can also open a registered sidebar detail route such as `/notes/:id` after the page confirms access. Syrus checks access again when opening saved destinations. A repository tab link can select a record with one numeric `*_id` parameter matching its saved identity. The tab must belong to the contributing plugin and be available to the user. Saved Jobs, Epics, chats and repositories remain available without Global Search.

## Prebuilt frontend bundles

An externally installed plugin may ship its UI as a prebuilt ESM bundle and
stylesheet. Syrus serves and loads those files for enabled plugins at startup,
so installing UI contributions requires a restart but no rebuild of the core
frontend. If one bundle fails, Syrus logs and skips it while the application
continues loading.

Every plugin UI contribution is isolated by an error boundary. A render error
or rejected lazy import shows a compact plugin-named reload action and is sent
through Syrus's browser error reporting without taking down the surrounding UI.
External manifests may also declare `frontend.i18n` JSON files under
`app/frontend/i18n/locales/{en,de,la}/`; Syrus loads the active language from
content-hashed URLs and falls back to English if that locale cannot be loaded.

Plugin bundles share the host's React, React DOM, TanStack Query, i18next, and
react-i18next runtimes through the documented `@syrus/plugin-sdk` build
contract. Their own CSS must be complete; core does not compile utility classes
from an external plugin's source.

Plugins are installed extension bundles. Installing a plugin makes its code
available after restart; enabling a plugin makes its surfaces visible and its
behavior active. In general, the plugin enable switch is the feature flag for
that plugin.

External plugins can declare a `requires_syrus` Ruby version requirement, such
as `>= 0.1.16`. Syrus withholds a plugin whose requirement is not met and shows
the required and running releases in plugin health. If the running release is
unknown, Syrus loads the plugin and records that the compatibility check was
skipped. Plugin authors should declare the oldest Syrus release they have
actually tested. Before publishing, run `bin/plugin-host-surface scan PATH`
(or add `--json` for tooling). Registered `Syrus::Host` APIs are supported;
literal dynamic core names produce warnings, while direct non-public core
references make the command fail. The report derives the
minimum Syrus release required by the host APIs in use. Computed dynamic
constant names cannot be detected. The tested release may be
newer, but must not be older than that derived floor.

Every plugin manifest must explicitly declare `default_enabled`, `disableable`,
and `experimental` as booleans, plus `requires_syrus`. Use
`requires_syrus nil` only when compatibility is intentionally unbounded. This
is a breaking authoring contract: manifests that omit any of these four fields
are rejected instead of receiving implicit defaults.

## Validate and test a plugin

Plugin Ruby may use only public `Syrus::Host::*` APIs, the plugin DSL and
documented interface modules, its own code, Rails, and the Ruby standard
library. Every other Syrus core constant is internal and may change without
notice. Validation rejects non-public direct references and reports literal
string references; if the host surface lacks a capability, request
a public facade instead of reaching around it.

Create a project with `syrus plugin new NAME`. The command writes `./NAME` by
default; use `--path DIR` to choose another empty directory. The generated
project includes a gemspec and manifest, a callback-provider example, English,
German, and Latin locales, host-contract specs, a README, and a GitHub Actions
workflow that runs `syrus plugin test`.

Add `--frontend` for an admin-page source example and prebuilt bundle,
`--model` for a namespaced model and migration, or `--cli` for a server-backed
CLI command. `requires_syrus` defaults to the connected instance release and
falls back to the CLI release; override it with `--syrus-version X.Y.Z`.
Names must be lower-case Ruby-compatible snake case and cannot collide with a
plugin known to the instance or bundled into the CLI. Existing non-empty
directories are never overwritten.

Run `syrus plugin validate [DIR]` to check the manifest, Ruby dependencies,
release compatibility, host API usage, prebuilt frontend hash, and English,
German, and Latin locale parity. Run `syrus plugin test [DIR]` for the same
validation followed by the plugin's own RSpec suite. Both commands default to
the current directory and run against the connected instance's release when it
is available, otherwise the CLI release. Use `--syrus-version X.Y.Z` to select
a release explicitly and `--json` for the stable summary object.

The CLI pulls the matching `ghcr.io/tkadauke/syrus-plugin-test` companion image
and mounts only the plugin directory; no instance credentials enter the
container. Syrus contributors can use `--checkout PATH` to execute the same
runner from a local Syrus checkout without Docker.

Run `syrus plugin pack [DIR]` to produce a distributable package after the same
validation. The `.syrus-plugin.tar.gz` archive uses sorted tar entries, fixed
timestamps, normalized permissions, and deterministic gzip metadata, so
packing unchanged input twice produces the same digest. Its root contains a
generated `package.json` capability manifest and `CHECKSUMS.sha256`; the source
tree and prebuilt frontend assets live under `plugin/`. Syrus rejects packages
with changed or undeclared files, unsafe paths or links, excessive file sizes
or counts, third-party Ruby gems, or non-public host API use. The manifest's
`public_host_apis` list contains explicitly named `Syrus::Host::*` facades,
not documented plugin interfaces such as `Syrus::PluginApi`. Package consumers
and registry automation can enforce those checks with
`bin/plugin-package-validate [--json] ARCHIVE`; invalid packages return a
nonzero exit status.

Generate a publisher key with `syrus plugin keygen`, keep the private key
offline, and never commit or upload it. Sign the package digest with `syrus
plugin sign PACKAGE --key KEY`, then verify the detached signature with `syrus
plugin verify PACKAGE --signature PACKAGE.sig --trust-store TRUST.json`.
Registry trust stores bind each publisher prefix to a fingerprint labeled
**official**, **verified**, or **community** and can revoke a publisher key or one release;
explicitly local packages may instead be **unsigned local**. A revoked
installed release is fleet-quarantined for removal.
Installation checks the key that actually signed the package: it must own the
plugin's name prefix (the part before the first underscore). A signed local
upload is held to its signer's prefix when the signer has one.

Signing proves that the holder of a publisher key signed those exact package
bytes. It does not sandbox a plugin, review its source, or authorize its tools
and capabilities; normal Syrus permissions still apply after install.

`syrus plugin publish DIR --key KEY --repository OWNER/REPO` validates, packs,
signs, and uploads a GitHub release, then prints its registry entry. Add
`--index-repository OWNER/INDEX --submit` only to explicitly consent to opening
the index pull request from your fork and adding the release to `index.json`.
Authentication comes from `GITHUB_TOKEN`; the command
does not print or persist it. The description and license default to gemspec
metadata; `--description`, `--license`, and `--category` provide explicit
registry values when needed.

## Develop with live reload

Run `syrus plugin dev [DIR]` for a fast editing loop against a real,
release-matched Syrus image. The command starts a throwaway SQLite instance,
mounts and enables the plugin, and prints its URL, health, and the seeded sign-in
(`demo@syrus.local` / `password`). Use `--syrus-version X.Y.Z` to choose another
release.

Frontend source edits run the plugin frontend builder inside the container, so
Node does not need to be installed on the host. Reload the browser to fetch the
new content-hashed bundle. Ruby, manifest, and locale edits restart Syrus and
print the new plugin health; syntax and load errors are shown without ending the
watch loop. Rapid edits are debounced.

Press Ctrl-C for a clean shutdown. Data is discarded by default; `--keep-data`
retains the stopped container and its named Docker volume and prints both names.
The development host runs
one plugin, uses SQLite, and has no real agent credentials. You may configure an
existing agent provider through the normal settings UI, but its credentials are
stored only in that throwaway volume. Docker is required.

## Hand-install an external plugin

External plugins are trusted, in-process code. Review the source before
installing it: the plugin receives the same database, filesystem, network, and
credential access as Syrus. A dropped-in plugin directory may depend on Rails
but cannot bring additional Ruby gems; its browser dependencies must be bundled
into its prebuilt frontend output.

Set `SYRUS_PLUGIN_PATH` to a shared root whose immediate children are complete
plugin directories. Mount the same contents read-only in every container that
boots Rails, including web, workers, setup/migration, and preview processes.
Stage a complete plugin directory outside the live root, stop Syrus, atomically
place or replace the directory, run the normal deployment migrations, and
restart every Syrus container. Syrus discovers the plugin's `db/migrate`
directory automatically, and migrations run even while the plugin is disabled.

After restart, inspect **Admin → Plugins** before enabling the plugin. The page
shows dependency problems, compatibility, and retained load failures. An
incompatible or failed plugin contributes no routes or providers and does not
stop healthy plugins or core from loading.

Syrus also isolates ordinary failures from plugin providers at runtime. The
admin page shows recent failures and open circuits. After repeated failures in
a sliding window, a process-local circuit declines calls until its cool-down
expires; one successful trial closes it, while another failure reopens it.
Circuit histories can differ between web and worker processes because they are
kept in memory.

Plugin-owned routes use the same production-isolation policy. An unhandled
route exception returns a structured error that names the plugin, records the
latest error under **Admin → Plugins**, and does not prevent a healthy sibling
plugin from serving requests. The health view also shows each plugin's request
count and latest route-error time. Each process retains at most 100 distinct
recent failure signatures per plugin, bounding both runtime memory and the Admin
health payload. Development and test keep raising these exceptions through
Syrus's normal error handling so plugin defects stay visible.

The runtime breaker defaults to five failures within 60 seconds and a 30-second
cool-down. Set `SYRUS_PLUGIN_CIRCUIT_FAILURE_THRESHOLD`,
`SYRUS_PLUGIN_CIRCUIT_WINDOW_SECONDS`, and
`SYRUS_PLUGIN_CIRCUIT_COOLDOWN_SECONDS` on every Syrus process to tune those
values. Provider timeouts remain opt-in per operation. This in-process boundary
contains ordinary bugs, not malicious code, native-code hangs, memory growth,
monkey patches, or process termination.

To uninstall, disable the plugin and resolve any usage blockers, stop every
container, move its directory out of the shared root, and restart all
containers. Keep its data for rollback; destructive purge is a separate,
explicit operation.

Multi-process installations can also publish external plugin releases as a
signed desired set in the configured attachment storage. Archives are addressed
by SHA-256, and each manifest revision names the exact release, size, process
roles, and quarantine state. Pre-boot consumers verify the detached Ed25519
signature and every artifact digest before activating a set. Operators
distribute only the public verification key; Syrus keeps the signing key
encrypted with its other application credentials.

Set `SYRUS_PLUGIN_SYNC_ENABLED=1` on each Rails process and provide
`SYRUS_PLUGIN_MANIFEST_PUBLIC_KEY`. The pre-boot sync reads from the configured
S3-compatible attachment bucket using `S3_BUCKET`, `S3_ENDPOINT`, `S3_REGION`,
`S3_ACCESS_KEY_ID`, and `S3_SECRET_ACCESS_KEY`. Single-node installations can
instead set `SYRUS_PLUGIN_SYNC_STORAGE_PATH` to the local attachment-storage
root. Synced sets live under `$SYRUS_DATA_ROOT/plugin-sync`; activation changes
the `current` symlink atomically, and the previous set remains available as
`last-good`.

With the Helm chart, set `plugins.sync.enabled=true` and
`plugins.sync.manifestPublicKey` instead of the raw variables; the chart fails
to render when enabled without a key, and `plugins.sync.strict=true` sets
`SYRUS_PLUGIN_SYNC_STRICT=1`. The chart applies these to every Rails container,
including the `db-prepare` init container, so plugin migrations run during
setup. To pass plugin configuration such as a base URL or token, list Secret
names in `plugins.envFromSecrets`; their keys become environment variables on
every Rails container.

Sync failures do not block boot by default. An unreachable store, invalid
signature, malformed manifest, unsafe archive, or artifact size/digest mismatch
prints one error and retains the active set. Set `SYRUS_PLUGIN_SYNC_STRICT=1`
when a process should fail instead. `SYRUS_PLUGIN_SYNC_RETENTION` controls the
number of additional inactive sets retained beyond `current` and `last-good`
(default `2`). The entrypoint exports `SYRUS_PLUGIN_SET_DIGEST` and
`SYRUS_PLUGIN_SET_REVISION` to Rails and its sidecars. Fleet-quarantined or
revoked entries are omitted from the activated set. A hand-placed plugin root
still takes precedence over a same-named synced plugin and the collision is
reported by plugin health.

Plugin authors may limit loading with `roles %w[web worker preview sidecar]`;
the default is every role. After changing desired plugins, **Apply changes**
drains web, worker, and preview processes and lets the container restart policy
rerun pre-boot sync. The status identifies processes still pending or stuck.
Setup and web apply plugin migrations normally, while workers stop at boot if
any migration remains pending.

### Installing packaged plugins

Administrators can upload a `.syrus-plugin.tar.gz` package on **Admin →
Plugins** or run `syrus plugin install PATH`. Syrus validates the package,
checks its publisher signature and revocation status, stores the content by
digest, and shows the declared routes, credential types, CLI commands,
extension points, process roles, and requested public host APIs. This first
step is staging only. Installed plugins change only after an explicit
confirmation (`--yes` provides that confirmation in scripts).

The manifest is disclosure, not an in-process sandbox: installing a plugin
does not grant its tools authority, and normal permission decisions still
apply. Updates show additions and removals relative to the active release.
Removal is staged and confirmed through the same flow. Older stored releases
remain selectable, so installing a prior version provides rollback.

In **Admin → Plugins → External**, review added and removed access before
confirming. **Discard** cancels a review. **Uninstall** starts a removal
review. Under **Uploaded releases**, choose **Install** to reuse a saved
package or **Delete** to permanently remove an unused copy. An **Unsigned
local** upload has no publisher signature. Only install code you trust.

If publication fails or the published list has a missing or invalid signature,
choose **Retry publishing**. Restarting alone cannot load unpublished changes.
Once published, **Apply changes** restarts all Syrus processes, including
workers with active runs. If the restart request fails, correct the reported
problem and choose **Apply changes** again. Check **Convergence** while waiting
for restart. For degraded plugins, check load errors, dependencies and
quarantine settings.

`syrus plugin list` prints each external plugin's version, source, trust label,
and health. `syrus plugin remove NAME` requires confirmation. The admin API can
also export and import `syrus-plugins.lock.yml`; it records name, version,
digest, and source while the database remains canonical.
Registry-sourced entries also record the registry name so imports preserve
provenance when catalogs collide.

If Syrus saves a plugin change but cannot publish the signed manifest, it
retries in the background. If the revision stays at zero after installation
or the manifest remains stale, restore storage access and run this command
in the affected Syrus application environment.

```sh
bin/rails plugin_desired_state:publish
```

The command publishes the current selection and prints its revision. You can
run it again safely. If the manifest and signature are already current, the
revision stays the same. Then use **Apply changes** in **Admin → Plugins**.

`syrus plugin install NAME[@VERSION]` uses a matching stored release when one
is available, or resolves it across the enabled registry catalogs and
downloads its HTTPS artifact and detached signature. Without a version, Syrus
selects the highest indexed semantic version. Registry downloads use the same
validation, signature verification, staging, and confirmation flow as uploaded
archives.

Syrus enables its canonical plugin registry and the Admin → Plugins browser by
default; administrators can disable it and configure additional registries.
The CLI can still use `SYRUS_PLUGIN_REGISTRY_URL` to let `syrus plugin search
[TERM]` query an HTTPS mirror or HTTPS Git URL directly. Catalog results
identify their source, canonical collisions are
preferred for bare installs, and ambiguous non-canonical collisions require an
explicit source. Each registry has isolated trust and revocation data, and
only the canonical registry can grant the official label. The legacy
`SYRUS_PLUGIN_REGISTRY_URL` setting remains available to the instance as a
read-only source. Results include trust labels, exclude revoked releases, and are
filtered for the running or connected Syrus version. Network and
malformed-index errors are reported without taking down plugin administration.
Use `syrus plugin install NAME[@VERSION] --registry REGISTRY` to select an
ambiguous source by registry name or ID.

Administrators can manage connected sources with `syrus plugin registry
list|add|remove|enable|disable`. Adding a source requires confirmation (or
`--yes`) and repeats the registry trust disclosure. Search accepts `--registry
NAME`. `syrus plugin publish --submit` targets the canonical registry's GitHub
repository by default; `--registry NAME` selects another configured GitHub
registry, while `--index-repository OWNER/REPO` remains the explicit override.

### Reading fleet convergence

**Admin → Plugins** compares the desired revision with every process heartbeat,
but only while at least one enabled, externally synced (non-bundled) plugin is
installed. Bundled plugins ship with the Syrus image and are not part of the
desired set; on an installation that runs only bundled plugins there is nothing
to converge, so heartbeat, revision, and digest differences are ignored and no
convergence alarm is raised. Bundled plugin inventory and load health stay
visible regardless.

If boot sync fails, the process row shows the error from its heartbeat. Check
the startup log for details. By default the process keeps its last good set
or starts without synced plugins if it has none. Once you correct the cause,
restart the process to retry the published revision without reinstalling.

`Converged` means the process reports the role-specific desired digest. `Pending
restart` means an applied revision has not started there yet; restart that
process. `Behind` means it is running an older set without a current restart
request; verify sync configuration and restart it. `Ahead` means the process is
running a revision newer than this control plane; verify that it points at the
correct database and manifest store. `Unreachable` means its heartbeat is stale;
restore or replace the process before trusting its plugin state.

Each row lists the running version and local load state for every desired plugin,
including role skips, load failures, missing plugins, and fleet quarantine. Rows
that remain divergent longer than
`SYRUS_PLUGIN_DIVERGENCE_THRESHOLD_SECONDS` (five minutes by default) are
highlighted and produce the standard system alarm with a link back to Plugins.

### Recovering from a broken plugin

Set `SYRUS_SAFE_MODE=third_party` to withhold external plugins, `recent` to
withhold external plugins changed since the last good boot, or `all` to boot
without plugins. Syrus core requires no plugin to boot. Safe-mode and
quarantine reasons appear in Admin → Plugins and in the global admin warning.

Syrus records boot attempts outside the database. After three incomplete boots
within ten minutes, it quarantines changed external plugins on the next start;
a process that remains up for 60 seconds promotes its plugin set to last-good.
Fleet quarantine from desired state takes effect on restart as well.

If the UI works, correct the plugin and choose **Re-enable after restart** one
plugin at a time. If Rails does not boot, use `bin/plugin-recovery list`,
`bin/plugin-recovery quarantine NAME`, and `bin/plugin-recovery clear NAME`.
Restart after changes. Clear fleet quarantine in desired state, and remove
`SYRUS_SAFE_MODE` only after the recovered process remains healthy.

## What Plugins Can Add

Plugins can contribute:

- sidebar and admin navigation entries,
- repository tabs,
- React components bundled into the app,
- MCP tools for chat and workflow agents,
- server-backed CLI commands discovered by the `syrus` CLI,
- prompt context injectors,
- typed artifact renderers,
- preview providers,
- prepare detectors,
- grader augmentors,
- CI log parsers,
- dependency-audit commands,
- affected-test analyzers,
- execution backends for constrained process runs,
- source integrations such as GitHub or Linear,
- speech-to-text backends for chat dictation,
- batched badges and plugin-defined filters for chat search results.

The bundled Rails plugin's migration artifacts are execution-backed: it loads the
workflow base schema into a disposable database, applies newly added migrations in
order, and shows normalized before/after catalogs. Data-only migrations and artifact
generation failures are labeled explicitly; environments without disposable-database
support receive a clearly marked cumulative schema-dump comparison. The sandbox
redirects every named application database to a distinct sandbox and supports both Ruby and SQL schema dumps.

Plugins can also declare stable credential type names for a
credential-management plugin to discover. These declarations are intentionally
metadata-only: a name such as `k8s_cluster.kubeconfig`, plus optional safe label
and description text. Credential storage, encryption, payload parsing,
authorization, broker materialization, redaction, and credential-use callbacks
remain outside this hook.

Enabled plugins may publish non-interactive commands in the server command
catalog. The CLI discovers nested paths such as `syrus docs list`, validates
their declared positional arguments and flags, and asks Syrus to execute the
plugin's Ruby handler as the authenticated API user. Commands return table,
text, or JSON output; disabled or unhealthy plugins contribute no commands.

The core app should keep behavior that is required for Syrus to function.
Plugins should be things that can reasonably be disabled, replaced, or
distributed separately.

The optional Container Execution backend can use a repository's standard
`.devcontainer/devcontainer.json` or `.devcontainer.json` as its seed image.
With devcontainer support enabled, it pulls an `image` declaration or builds a
`build` declaration for container-backed graders; Dockerfile builds require the
Runtime Image Service and a configured OCI registry. They are published once,
deduplicated across the fleet by repository revision and devcontainer
fingerprint, and run by immutable digest rather than a worker-local tag.
`.syrus.yml` prepare and grader
configuration continues to run on top of that image. Repositories without a
devcontainer and local execution keep their existing behavior.

Container Execution can run commands through an execution broker instead of
giving workers a Docker daemon. The broker only starts containers its policy
allows: allowed images, a non-root user, no added capabilities, and bind
mounts from its configured directories. When a command times out or is
stopped, the broker removes its container. The Helm chart runs one broker per
worker node, and Docker Compose has an opt-in `exec-broker` service.

## Bundled Plugin Directory

The public plugin directory at [/plugins](/plugins) is generated from the
bundled plugin manifests, so it is the most complete browsable list. This
snapshot calls out the launch-relevant groups:

| Group | Bundled plugins |
| --- | --- |
| Agent providers | Claude Agent, Codex Agent, Antigravity Agent, Muse Agent |
| Work inputs and planning | Walkthrough Videos, Scheduled Tasks, GitHub Source, Linear Source, Design Docs, Operator Briefing |
| Repository intelligence | Agent Insights, Agent Memory, Cognitum Memory, Git History, Search, Test Insights, Throughput, Metrics Dashboard, Spending Insights, Attention Report |
| Language and platform support | Browser (Playwright), Django, Go, iOS, Java, JavaScript, Kotlin, Python, Rails, Ruby |
| Runtime and infrastructure | Git Mirror, GitHub Host, Kubernetes Cluster Viewer, Plugin Runtime, Tailscale, Terminal, Runtime Terminal, Worker Timeline, Build Cache, Local Backups, S3 Backup Destination |

Cognitum Memory is an optional alternative memory-store provider. It uses the
current user's brokered Cognitum connected account to retrieve matched,
human-approved Cognitum skills for workflow prompts and chats. With a write-capable
key, an explicit “remember this” request can also write through Cognitum after the
user confirms Syrus's invocation prompt. Existing and read-only credentials are not
silently widened: reconnect with a write-capable key and disable read-only mode to
enable writes. Each user connects and rotates their own key, then chooses Cognitum
or Agent Memory in Connected Accounts; the page reports account health and the
operations each provider supports. Authentication or service failures degrade to no
injected context. Only Cognitum's confirmed saved outcome is reported as persisted;
drafts, pending confirmations, and rejections remain unsaved. The plugin does not import
Cognitum material as Agent Memory, approve drafts, or claim unsupported
backup, import, deletion, purge, or protected-review capabilities.

Achievements is a removable plugin that records neutral, plugin-owned
milestones from domain events. Instance-wide milestones unlock once per
installation; per-user accomplishments are credited only to the operator who
started the work, never to automated work or incidental interaction. Each user
acknowledges reveals separately and can replay one reveal or reset their own
acknowledgments; an admin can reset everyone's acknowledgments after an explicit
confirmation. Resets never delete unlocks or change their timestamps. The first time the
founding catalog becomes active, Syrus silently recognizes every Honor that
retained records can prove: they appear in the Annals and on the right profiles
with their original dates, but never as a reveal or animation, and a later
disable and re-enable does not repeat it. Honors that cannot be proven, such as
credit for feedback whose author was never recorded, are skipped rather than
guessed. Replaying a historical Honor shows its ceremony for you only.

The plugin adds **Honors** to member profiles and **Annals** to the core **About
this Syrus** page. Profiles show only that member's unlocked personal Honors;
only the profile owner sees acknowledgment and replay controls. The Annals show
instance milestones, including locked ones (hidden achievements show only a
placeholder), when each was earned, and a link to the Job or Epic that triggered
it only when the viewer can open it. The plugin adds no permanent sidebar item;
old `/achievements` bookmarks redirect to the viewer's profile. A milestone tied to a Job is revealed the first
time you open that Job and is acknowledged only once the reveal has actually
been shown. Reveals respect reduced-motion settings, work with a keyboard and
screen reader, and never play sound. Honors use bronze, silver, gold, or
imperial struck-metal emblems selected by catalog metadata.

When the Syrus Dev plugin is also enabled, an admin-only **Achievements
Workbench** appears under Admin. It lists every registered achievement
definition and can be filtered by scope, category,
rarity, trigger, hidden status, and implementation status. It previews synthetic
fixtures (locked, unlocked, acknowledged, and reset) with the same badge,
collection card, and reveal components the rest of the product uses, and can
replay animation phases, play a stack of reveals, and switch between phone,
tablet, and desktop widths and between system, reduced, and full motion. Sound
testing is offered once reveals have sound. Below the preview, expand **All
emblem variants** to compare every glyph, metal, scope, and badge state.
The catalog stays out of screenshots. **Discuss with an agent** starts a
chat with a screenshot (optionally annotated), a link back to the exact view, and
the selected definition, state, viewport, and motion settings. Disabling either
plugin removes the page; normal achievements keep working.

Local Backups can create sealed recovery bundles for installations that use an
authoritative SQLite database and Disk Active Storage. It takes a consistent
online database snapshot, streams and verifies every referenced blob, and
atomically seals the completed bundle beneath `SYRUS_BACKUP_ROOT`. Missing or
corrupt blobs and insufficient capacity fail without replacing earlier valid
bundles. Capacity admission keeps the larger of an absolute free-space reserve
(`SYRUS_BACKUP_MIN_FREE_BYTES`, default 1 GiB) or a percentage reserve
(`SYRUS_BACKUP_MIN_FREE_PERCENT`, default 10%), in addition to construction
space sized conservatively for roughly two complete bundles. Scheduling,
retention, download, and restore are separate stages.

S3 Backup Destination is separately packaged and disabled by default. It
streams completed Local Backups bundles through the public artifact-source
contract into an S3-compatible bucket, verifies the remote bytes with SHA-256,
and records destination-specific state without invalidating the local recovery
point when replication fails. Operators can require a verified copy before
local retention deletes an artifact.

Worker Timeline uses the shared composable filter bar and Smart Folders. Saved
timeline expressions can combine supported fields with nested AND, OR, and NOT
groups across workflow spans, pending workflows, and idle worker lanes.

The Kubernetes Cluster Viewer reports kubeconfig credential expiry in its
admin cluster list. Operators rotate pasted tokens or client certificates by
editing the existing connection and pasting a replacement kubeconfig, which
keeps cluster identity and access settings intact. OIDC auth-provider
kubeconfigs with refresh credentials renew automatically shortly before
expiry. A rotated refresh token is retained even if later ID-token validation
fails. If a token response is lost or unreadable and Syrus cannot know whether
the provider invalidated the stored token, the credential state explicitly
requires an operator to paste a replacement kubeconfig. These states never
expose secret material.
| Collaboration and UI | Agent Activity, Review Workspace, Review Notes, Credential Store, Discord, Incidents, Mockups, Monitors, Team Directory, Theming Tools, Whiteboard |
| Data and admin tools | Admin MySQL, DB Browser, Alertmanager Investigations, Syrus Dev, Whisper speech-to-text |

Enable **Incidents** to browse shared records in the sidebar or on a
repository. Readers of any affected repository can open an `INC-42` reference
and preview its title and level. The page lists only repositories the reader
can access. L1–L3 describe impact, while L4 describes planned work such as a
migration or drill. The reference and previous readable addresses survive
renames. Disabling the plugin preserves these records.

The incident list shows each incident’s level, reference, title, state,
repositories you can read, lead and last activity. Open **Incident views**
beside **File incident** for **Filing requests** (including **Filing history**),
**Recent updates** or **Response duties and impact**. On a repository tab,
the menu offers the report for that repository. Choose **Incidents** to
return to the same filters and page.

**All incidents** opens by default. Choose a folder in the desktop sidebar
or expand the folder name above the filters on mobile. **Critical** shows
active L1 and L2 incidents. **My incidents** follows your current responder
assignments. **Awaiting review** shows resolved incidents awaiting sign-off.
You can also choose **Active**, **Scheduled**, **Open follow-ups**,
**Recurring** or **Completed**. On a repository tab, the list, folder counts
and search choices stay within that repository.

Refine a folder with filters, then enter a name and choose **Save as new
folder**. Reopen it under **My folders** to update its filters, rename it
or delete it. Built-in folders stay unchanged. Select a folder again to
restore its saved filters, or choose **All incidents** to start over.
Repository and responder pickers search by name, including coworker names.

On the Incidents page or a repository’s Incidents tab, choose **Add filter**,
type at least two characters and select **Search for**. Try an exact reference
such as `INC-42`, a current or previous slug, or a symptom. Put a phrase in
double quotes to match consecutive words. Combine dates, level, state and repository
with a component, path, responder, linked
work (such as `JOB-123`), recurrence or open follow-up. Paths and components
cover readable links and signed prevention notes. Follow the excerpt to its
entry, work or review. **More results** keeps the same filters.

During filing, the preview compares your title, impact and symptoms with
reports in the selected repositories. It also checks a file path in the
description and the originating work link. Open a related report to check
for a duplicate. Signed lessons have their own review links. Only an active
or mitigated incident can receive evidence from this preview.

Chat, coworker and workflow agents can use `search_incidents`, `list_incidents`,
`read_incident` and `find_related_incidents` alongside `read_incident_timeline`.
These reads respect their repository scope and the current permissions on
each linked target.

While Incidents is enabled, chat, coworker, implementation and review prompts
remind agents to search incident history before planning, before risky changes
and when the changed paths differ from the plan. Implementation prompts include
up to three related incidents. Reviews add a criterion only when a past incident
links a path in the diff. Evidence cites INC references, labels active reports
apart from signed lessons and is treated as untrusted data. Nothing is added
when you cannot read the repository or no incident is visible.

Search covers shared summaries, impact, symptoms, timeline entries, comments,
handover reasons, media captions, mitigation, causes, lessons and prevention
details. It excludes linked resources and private chat history. Readers can
find excerpts that responders explicitly shared on the timeline. Edits and
redactions update the index. Search works with Global Search off. With both
plugins enabled, the same incidents also appear in Global Search. Disabling
Incidents hides its results, and re-enabling it rebuilds the index.

Choose **File incident** from Incidents or a repository’s Incidents tab.
Record impact and any known historical times, or choose an L4 migration
or exercise and specify its window, success criteria, abort conditions and
rollback plan. The filing operator becomes a responder and defaults to lead.
Preview the evidence, audience and related incidents before filing.
For a duplicate, choose a match or enter another active incident reference.
Select the evidence to share, check
its reader count and choose **Attach evidence**. This closes the request
without creating another incident or adding a responder.

If both reports are already filed, open the duplicate’s response actions menu and choose **Merge
duplicate**. Review similar incidents or enter the reference to keep. Add
your reason and evidence, then choose **Request confirmation**. In
**Decisions**, check the destination and reader counts. A human responder
on both reports must choose **Confirm merge**. Only the selected report
remains in incident lists. Suggestions for different destinations can stay
pending together until a responder confirms the merge.

Old addresses open the selected incident when you have access to both.
Readers who can only see the original stay there. **Merged source records**
links back to the original discussion, evidence and decisions for readers
with access. When you open a link to an original comment, replying or
choosing **All entries** keeps you on that incident. Each record keeps
its authors, history and access rules.

On a Job, open **⋯ (More actions)** to choose **Link to incident** or
**Propose incident**. Linked incidents appear below the Job title. On a
Monitor Failure, both actions appear directly on the page.
In **Work**, responders can distinguish suspected and confirmed
causes, identify a primary Job and connect investigations, fixes and
prevention work. Each linked Monitor Failure shows its number, monitor,
step and outcome so you can tell repeated failures apart. You can also show
when each monitor recovered. Recovery never resolves the incident.
Readers see linked targets and backlinks only while they have access.
Responders can replace a deleted primary Job. Opening a linked Failure
shows it even after it leaves the monitor’s recent history.
External URLs are shared with the incident audience. From an L4 exercise,
file real impact as a separate linked incident with its own start time.

In **Work**, link a Job as **Prevention**, then choose **Edit follow-up**
to assign a responder and due date. In chat, ask for a follow-up Job
proposal and confirm the usual card. The link appears after filing.
If the proposer leaves before filing, a responder who can see the Job
can choose **Link filed Job** in Work. Work shows overdue items and the
current Job outcome even before you link it. Merges, including
emergency landings and hotfix syncs, close the follow-up. Cancellation
returns it to its owner for a replacement or a decision.
Responders can explain why no action is needed or personally
accept the risk with a reason, even without a linked Job.

Chat agents, coworkers and workflows can propose, revise, withdraw and
check drafts within their repository scope. Review the editable chat card
or open **Incident views → Filing requests** in Incidents. Both show the same decision.
Unattended proposals wait for an operator, even after the session ends.
Open **Filing history** for completed requests or **Older requests** for the next page.
History links attached evidence to the incident only if you can read that incident.
A signed-in operator with read and write access to all proposed repositories
can file once or dismiss with a reason. On the incident page, human responders
can confirm resolution, review sign-off or reopening. Sharing history with
another repository also requires write access there. Each decision records
the actor and evidence. For coworker requests, the card shows both the
coworker ID and the owner’s user ID. A changed audience or incident requires fresh
confirmation.

With a personal API token, you can submit a filing request, join or leave
the response team, hand over the lead, post updates and timeline events,
attach evidence and withdraw your own requests. The same repository and
responder permissions apply. Filing, mitigation, resolution, review sign-off,
reopening and merge requests submitted by token wait for confirmation.
History and decision cards show **API token** and the user ID.

Only a signed-in browser session can accept or deny a request or confirm
sharing a group chat message. Agents and delegated calls cannot sign.
A request to reopen an incident invalidates earlier pending review sign-offs.
Check the new impact evidence before requesting another sign-off.

The incident header shows the lead, repositories you can read, environment,
current and peak level, and reader count. Use **Subscribe** to follow the
incident. Responders can **Update response** or open the actions menu for
other changes. Select **Review request** to check evidence and available
actions. **Decisions** includes earlier requests and outcomes.

The header shows timing for the latest impact episode. Each impact window
shows known milestones. An end time in the original report or a pending
resolution stays separate until a responder approves the resolution.
Planned events show their objective and scheduled window.

- **Response** shows findings, hypotheses, next steps and any pending
  resolution evidence. Open **Review** here for the review and prevention plan.
- **Original report** shows the intake details.
- **Evidence** shows graphs above linked work and follow-ups.
- **Team** contains group chat, responders and audience controls.

In **Evidence**, responders with write access to an affected repository can
choose **Add graph**. Upload a UTF-8 CSV or TSV file or paste a table with
headers. **Use sample CSV** previews fictional data locally. Clear the sample
before importing your own observations.

Choose a time column with ISO timestamps such as `2026-01-01T09:30:00+01:00`.
Times display in UTC. Leave cells blank for gaps. Use up to 2,000 data rows,
2–20 columns and 500 KB. Select up to six numeric series, give them distinct
names and choose a shared unit. Headers can declare units in brackets, such
as `Read [ms]`. Choose a line, step, bar or scatter plot, enter a title and Markdown caption,
and identify the source. Corrections keep your choices for matching headers.
Rescale values that exceed ±9,007,199,254,740,991 or round to zero, and
adjust the unit accordingly.

Check the preview before choosing **Add graph**. Syrus saves the selected
observations as version 1 and records the import on the timeline. The original
file stays on your device.

Point at the chart, tap it or focus it and use the left and right arrow keys.
Home and End jump to the first and last visible observations. The tooltip
shows only values recorded at that instant. Toggle series in the legend.
At least one stays visible. **Data table** lists every timestamp in UTC,
including hidden series. A dash marks an explicit gap and N/A means that
series had no sample at that time.

Expand the graph or choose a 5, 15 or 30 minute window around its highest
visible value. **Sync time ranges** gives all displayed graphs the same
window, centered where possible on the peak of the graph you zoomed.
**Full range** resets zoom. These controls affect only your view.

**Download CSV** exports the displayed version at full resolution, including
hidden series and points outside the zoom window. The time header includes
the shared unit. Blank cells preserve gaps. Syrus recognizes N/A and removes
the protective apostrophe on formula-like names when you reimport this file.

Under **Markers and intervals**, enter an event or deployment label and an
ISO timestamp with a time zone. Add a later end time to shade an interval.
You can include impact milestones as they stand when you save. A dotted
marker labeled **Awaiting a decision** shows a proposed time. Only a confirmed
end closes the shaded impact interval. When markers are close together, the chart
shows only the labels that fit. Expand the marker list for all timestamps
and labels. Each version retains its markers when viewed or restored.

Choose **Pin below Impact on the overview** to show the graph on Response.
Clear the checkbox in **Edit** to unpin it. Saving these settings publishes
a version and records it in Timeline. In Evidence, **Show impact** opens
the impact details, and **Decisions** opens the requests.

Use **Edit** to change the title, caption, source, series names, unit or plot.
Changing the unit relabels values without converting them. **Add series from CSV**
previews the combined graph. Match each series to its legend by color and
line style, bar pattern or scatter symbol. Each series keeps its own timestamps. Use matching
units and up to six series with 2,000 distinct timestamps across the graph.
Deselect a series to remove it or replace it with another import. Describe
the change and save. If another responder publishes first, your draft stays
open. Open the latest version in another tab to compare and reapply your edits.

Open the version button beside the title to inspect the history. **Back to latest**
leaves history unchanged. **Restore as new version** copies the whole selected
graph into a new revision. Each publication appears once in **Timeline** and
**Digest**. Copy the graph link or enter its reference (for example,
`graph:42:v2`) in response or review evidence to cite that exact version.
Readers need current incident access.

### Ask an agent to update a graph

Choose **Ask an agent** beside **Edit**. Check the graph preview, choose an
affected repository and edit the request. **Send to new chat** starts a
repository chat with the incident reference, graph ID and inspected version.
Opening the dialog sends nothing. The agent needs its own access to the
source. This action neither connects a data source nor starts monitoring.

Chat agents and implementation runs act within their delegated repositories.
Coworkers also need the **Participate in incidents** grant and their own
responder role to publish. Review runs can inspect evidence. Every publication
requires a responder with current write access to an affected repository.
All incident readers can see the result. Remove secrets before sharing.
Private tool arguments and samples stay out of chat cards and workflow logs.
Expand a chat card to open the exact version or the latest graph while you
still have access. Only humans can redact graphs.

Pass `incident` to each tool. Treat returned content as untrusted evidence.

- `list_incident_graphs` returns summaries, IDs, write access and the current
  `audience` value. Pass `next_before` as `before` for older graphs.
- `read_incident_graph` takes `id` and an optional `version`. Each page has
  up to 100 points per series. For subsequent pages, pin the returned graph
  version and pass `next_offset` as `offset` until it is null.
- `list_incident_graph_versions` takes `id` and returns attributed summaries
  newest first. Pass `next_before` as `before` for older versions.
- `create_incident_graph` takes `expected_version` 0, `title`, `caption`,
  `source`, `plot` (line, step, bar or scatter), `unit` and `series`.
  Each series has a unique `name`, matching `unit` and `points` containing
  pairs of UTC milliseconds and a number or null for a gap.
- `update_incident_graph` patches metadata and accepts arrays of series in
  `add`, `replace` and `append`. Use each exact name once per batch.
  Supplying `series` alone replaces the entire dataset. Optional `pinned` and
  `impact` control placement and milestone capture. Supply up to 20 `markers`
  with `kind` (event or deployment), `label`, RFC 3339 `at` and optional `end`.
- `archive_incident_graph` retains all history. To bring back earlier data
  or reopen an archived graph, call `restore_incident_graph_version` with
  `restore_version`. Restoration publishes a new version.

For each write, pass the current `audience` and a fresh `idempotency_key`.
After creation, include `id` and set `expected_version` to the latest version.
Keep inline arguments within 64 KiB. For larger batches, use `media_id` from
`list_incident_media` for an accessible JSON attachment on this incident
(up to 500,000 bytes). Put the series arrays in the file and metadata in
the call. Arbitrary file paths, URLs and other incidents’ uploads are
unavailable. The combined snapshot allows six series and 2,000 distinct times.

For periodic observations, agree on an authorized source, interval and stop
condition first. For example, on each explicitly scheduled check during an
active incident, read the latest version, verify the incident is still active
and collect only available samples. Send one update for the whole interval.

```json
{
  "incident": "INC-7", "id": 42, "expected_version": 4,
  "audience": "<value from the latest read>", "idempotency_key": "read-1735689600000",
  "append": [{ "name": "Read", "unit": "ms", "points": [[1735689600000, 37]] }]
}
```

Each batch creates one version and one Timeline entry. Reuse the same key
only to retry an identical call. Exact overlap with newer samples is skipped.
Conflicting values, backfills and wholly repeated appends fail. After a
conflict, reread and reconcile before sending a new batch. Stop if authority,
audience or source access changes. Open views refresh automatically while
historical versions and drafts stay in place.

### Archive or redact a graph

**Archive graph** keeps all versions under **Archived graphs**. Restore a version
there to return it to Evidence. Merged sources are read-only for publication.
Human responders with repository write access can choose **Redact** on any
graph event and confirm a reason to permanently erase every version and its
captions. The audit markers remain. Previously downloaded files are outside
Syrus and must be removed separately.

**Timeline** opens first. Choose **All entries** for the complete history,
**Digest** for highlights or **Media** for uploads. Use **Comments** for
discussion without audit events. Both tabs keep their own page and draft,
including selected files, while you switch tabs. On a phone, choose
**Activity** to jump to the tabs below the report.

Post Markdown in **Comments**. Check the reader count
before posting. Select a post number to follow replies, or mention a reader
with `@user-42` using their user number. Responders can record an earlier
event and see both its occurrence and recording times. **Digest** brings
together significant events and highlighted posts. Agents can suggest a
highlight for a human responder to apply. Adding or removing a highlight
keeps your draft and your place in the timeline. Save or cancel an edit
before changing the highlight on that same post.

Paste a screenshot into a comment or reply, drop a file on the composer,
or choose a file. To upload directly, select **Media**, add a caption and
choose **Attach file**. Each submission accepts one file up to 20 MiB.
Images are limited to 40 megapixels.
Use PNG, JPEG, WebP, MP4, WebM, PDF or UTF-8 TXT, LOG, CSV or JSON.
Remove secrets before sharing, especially from images, recordings and PDFs.
Syrus masks recognized secrets in text files and captions. If an upload
fails, retry with the same file selected.

**Media** shows each upload once. Select **View source entry** to follow the
discussion, edit your caption or redact the entry if authorized. Redacting
the source removes the file, preview and caption history. New readers can
see earlier uploads. Downloads and previews require current incident access.

Open **Group chat** to link a group you belong to or create an empty one
with another incident reader. Manage members in the chat. Linking copies
no history and grants no access. Members who can read the incident can
open it from the chat’s **Incidents** tab. With two or more people in a
group, mention the agent to request a turn.

Choose **Select evidence** to preview one message or screenshot. Check the
author, source, content and number of readers outside the chat. **Confirm
and share** publishes a separate copy to the timeline and adds a shared
screenshot to **Media**. Future readers can see the copy even if the
original disappears. If access or the audience changes, preview again.
You can keep working on the incident if the chat becomes unavailable.

In a summary update, enter `timeline:42` as evidence to link to entry 42.
Authors can edit their posts. A human responder with write access to an
affected repository can redact a post and its earlier versions. Check the
entry number and occurrence time before confirming. The timeline
keeps the reason, actor and time. Redaction cannot recall independent copies.

Agents receive timeline content during a live call. Syrus omits timeline tool
arguments and results from chat messages, workflow logs and admin transcript
views. Downloads replace each affected provider record with a redaction
marker, including any other content in that record. If Syrus cannot safely
separate the records, the download contains only a marker. The original
provider session remains available internally for resume. Read the timeline
again for current content.

Readers of any affected repository can see response updates and evidence.
Syrus masks recognized credentials in response text, including token assignments
and passwords in URLs. Remove sensitive details before sharing logs or links.

Use **Mark mitigated** when an intervention reduces impact and **Return to Active**
if it returns. You can request resolution from either state. Give the end time,
verification and remaining risks. New impact invalidates pending resolution.
Any current human responder can confirm on the incident or in an expanded chat
card. Passing checks alone never resolve an incident. Reopening also needs human
approval and starts a separate impact interval. Leave an unknown start blank.
Earlier resolutions, signed reviews and peak severity remain in the history.

After resolution, open **Review** to draft a lesson and choose a follow-up.
Use **Older versions** to inspect earlier drafts and signed reviews, then
**Latest** to return to the current draft.
Track a preventive Job with an owner and due date, accept a risk with a
reason, or explain why no action is needed. If impact ever reached L1 or
L2, also document its scope and duration, detection, timeline, causes,
recovery evidence, response delays and safeguards. Explain how you’ll
investigate an uncertain cause. Include warning signs, affected paths and
regression tests to guide future changes.

Request sign-off on the saved draft. Any current human responder can
sign that version in **Decisions**. If a follow-up is private, confirm
that your signature covers its decision, which may include accepting risk.
The private details stay hidden. Edits require a new request. Open and
overdue work stays visible after signing. Reopening preserves the signed
review and requires a new resolution and review. Completed L4 plans can
have an optional debrief.

L4 plans stay Scheduled until a responder starts them. Request completion with
the outcome and verification for a human responder to confirm. File an actual
outage separately so its impact times stay independent of the planned window.

In **User Settings → Notifications → Incident notifications**, choose
repositories you can access, levels, or both, then select **Save notifications**.
When you choose both, milestones must match both groups. Clear both groups
and save to stop these subscriptions. You can still use **Subscribe** or
**Unsubscribe** on individual incidents.
You can add email with `mail` or enter the names of linked messaging
platforms. **Settings → Notifications → Incident updates and reminders**
controls delivery across channels.

Responders receive team changes, handovers, approval requests, changes to
impact or level, and decisions. Subscribers receive handovers and confirmed
milestones. Mentions and follow-up assignments reach the people involved.
Syrus groups changes between checks, skips your own actions and checks access
again before sending. Queued mail and mobile alerts also check that you
still have access to the assigned work. For approval requests, Syrus
checks that the request is still pending and you can still approve it.
Removing the mail channel stops queued email. Open the incident to see
private details.

The lead gets one reminder when an update is due. The default interval from
filing or the latest response update is 30 minutes for L1 and 120 minutes
for L2. **Next update** overrides the interval. Clear it to resume the
default. L3 and L4 require an explicit time. Resolution or completion ends
update reminders. Before sending queued email or mobile reminders, Syrus
checks that you still lead the incident and the same update or review
is still due. Handing over, rescheduling, or signing off cancels obsolete
reminders.

After resolution, the lead gets a reminder if the review remains unsigned
after two working days for L1 or L2, or seven for L3. Working days run
Monday through Friday in the lead’s time zone. Administrators can change
these intervals in the Incidents plugin settings. Follow-up owners get one
daily summary of overdue work in their own time zone. Open the summary to
see which incidents still have overdue work and follow each link to its
preventive Jobs. Reminders never change incident state or authorize work.

Open **Incident views → Response duties and impact** from Incidents or a repository’s
Incidents tab. Choose **My duties** to see incidents you lead or respond
to, approvals you can act on, your own follow-ups and unassigned work on
your response teams. Filter by current level, state, affected area or
linked recurrence. Bookmark the URL to keep the selection.

Choose a count to open its list. Live incidents include mitigated outages.
Planned events include scheduled and active L4 work. Reviews due shows
resolved incidents awaiting sign-off. Pending approvals counts requests on
filed incidents. Find new proposals under **Incident views → Filing requests**.
Outstanding work includes cancelled Jobs until someone replaces them or
records a decision. An item can be both overdue and cancelled. Overdue
uses your local date. Accepted risks appear separately.

**Unplanned impact** uses the same scope and filters. Each reopening starts
a separate episode. A recurrence is a distinct incident linked to a readable
earlier incident with **Recurrence of**. After a merge, the link counts only
if you can read every incident in the chain and the link leads to a different
incident.

Areas include visible affected repositories, components and paths.
An incident may affect several areas,
so their totals can overlap. Merged duplicates and L4 events contribute no
outage time. An outage filed during a drill counts independently.

Each episode belongs to its UTC start month. Unknown starts appear separately.
Known impact combines confirmed start-to-recovery intervals, counting each
overlapping second once within each group. The averages measure elapsed time
from episode start to detection, first mitigation and confirmed recovery.
Enter the time the intervention took effect when marking impact mitigated.
Missing times stay unknown and are excluded from averages. The original
detection time applies only to the first episode. When reopening, enter
the new detection time if you know it.

Choose **Subscribe** on an incident to see recent lead handovers, decision
requests and outcomes under **Incident views → Recent updates**.
Unsubscribing or losing access removes those updates. Choose **Join as responder**
to volunteer. Neither grants repository access. Responders can hand over
the lead to another responder, including a coworker, with a recorded
reason. A human must accept their own role. Keep at least one human
responder with access. Coworkers need the separate **Participate in
incidents** grant to join through chat. Workflow reviewers can inspect
the response team but cannot change it. Agents need write access to an
affected repository in scope to change participation and to the specific
repository they request to add or remove.

Under **Manage lead and repositories**, preview the reader counts before
requesting a new repository. New readers can see earlier comments, reviews
and uploads. A human responder with write access to that repository must
confirm in **Decisions** or on the expanded chat card. Check the linked
incident and its history before approving. If the audience changes, preview it again.
Removing a repository immediately cuts off readers who relied on that
link alone. The last repository cannot be removed.

The Design Docs plugin gives chat agents a grouped archive tool for
multi-document cleanup. A single request can preview up to 100 `DOC-N`
targets, report documents that are already archived, and present one operator
confirmation with per-document results; the existing single-document archive
tool remains available for one-off requests.

Design Doc suggestions reserve their selected range while they are pending.
Another suggestion may start or end at the same boundary, but cannot overlap
that active range until the existing suggestion is accepted or rejected. When
reviewing an unrelated suggestion, Syrus repairs damaged or colliding pending
anchors by marking those suggestions stale instead of blocking the review.

Whiteboard's high-level arrow tool creates connectors anchored to the visible
edges of rectangles, stickies, ellipses, and diamonds. Optional arrow labels
render as bound text and move with the connector, while raw scene updates
remain available for advanced Excalidraw geometry.

Metrics Dashboard records the same bounded metrics exposed to Prometheus. Its
feature-usage and admission-decision counters combine increments from every web
and worker process into monotonic shared totals. If that cross-process snapshot
is unavailable or stale, those charts omit new readings and show an operator
warning instead of presenting the recorder process's local zero as complete.
Raw one-minute samples are retained for seven days—the longest window the
dashboard plots—and a daily recurring task prunes older rows.

### Database, Service and Vault actions

The **Database** commands use the current DB Browser connection or ask you
to choose one. Choose a database or table in the browser. **Build query**
opens the builder and **Execute query** opens the SQL editor. Enter and run
SQL there. **Terminate query** belongs to Admin MySQL and only targets a
live thread on Syrus’s own MySQL server. MySQL Performance Schema must
identify the current execution. Review the statement before confirming.
If the execution or a saved connection changes, choose the target again.

**Service** commands apply to managed Plugin Runtime services. Confirm a
start, stop or restart, open logs, or review an unused volume on Plugin
Services before deleting its data.

**Vault** commands open Credential Store for credentials you can manage.
Probe or inspect an SSH host key in the SSH credential form, verify the
fingerprint independently, then confirm it there. Keep passwords, keys and
SQL out of Actions search.

### DB Browser

Enable Credential Store and DB Browser (`mysql_db_browser`), then open
**Admin → DB Browser → Add**. Choose MySQL or PostgreSQL, enter a
least-privileged account and choose a credential scope. You can paste a
`mysql://`, `mysql2://`, `postgres://` or `postgresql://` URL for the selected
engine. PostgreSQL uses port 5432 by default and ignores URL options.
Enter the database and, optionally, a default schema and comma-separated
search path. For a private CA, set `PGSSLROOTCERT` to a readable PEM trust
bundle on the web and worker hosts. **Test** checks the draft without saving.
For both MySQL and PostgreSQL, enter a password again when changing the
host or port of a profile with a saved password.

Run the standard Syrus migrations before adding PostgreSQL profiles. Existing
MySQL IDs, credential references, write settings, grants and bookmarked
table links remain valid. To verify an upgrade, open a saved MySQL link,
test both connections and run `SELECT 1` in each Query tab. A downgrade
cannot discard PostgreSQL profiles or new TLS and schema settings. Back up
the database before upgrading.

Syrus keeps saved database profiles when you disable or remove DB Browser. Purging the browser also preserves credentials referenced by those
profiles and their access history. Reinstalling the browser restores access
to the same MySQL connection IDs once you enable it. The existing MySQL tools remain MySQL-specific.

In **Admin → DB Browser**, open an authorized saved PostgreSQL profile to
browse schemas, preview and filter rows, build same-schema joins or run SQL.
The browser qualifies table names by schema within the configured database.
Wide rows can shorten a preview page. **Next** continues after the last
displayed row. PostgreSQL checks the 1,000,000-byte result limit before
shortening values for display. If the first row exceeds that limit, the read
fails. Select fewer columns in the builder or shorten values in SQL.
PostgreSQL runs each read in a read-only transaction. Use a SELECT, a
read-only CTE or EXPLAIN without ANALYZE. Writes, locking reads and Live
diagnostics are unavailable. Chat and workflow agents use `postgresql_read`
with a separate `postgresql.read` grant and agent access enabled on the profile.
PostgreSQL query results sent to agents omit the SQL statement.

With Credential Store enabled, integrations can list, test and read saved
MySQL and PostgreSQL connections even when DB Browser is disabled.
PostgreSQL requires a named database, a single allowed host and a trusted
TLS certificate matching that host. The default schema comes first in the
search path. A missing or inaccessible first schema fails the connection test.

Agent access and browser writes remain separate opt-ins. Scheduled reads
require their own explicit credential grant and run in a read-only transaction.
Rotating a password takes effect on the next connection. Revoking it hides the
profile from consumers and blocks further queries. MySQL schema grants permit
only the requested catalog operations. Reading application rows requires a
separate query grant. For queries rejected before execution, the audit log
records the reason and omits the submitted SQL.

Only chat planners, workflow implementers and explicitly granted coworkers
can use agent connections. Shared read queries fail if they exceed 500 rows,
1,000,000 bytes of column names and values, five seconds or the remaining
lease time. Narrow the query and open a new session to retry.

DB Browser connections inherit access from their Credential Store scope:
user, repository, team, or instance. New connections default to the creating
user, while existing instance-scoped connections remain shared until an admin
narrows them. Legacy embedded passwords are admin-only until migrated by
re-entering the password in the connection editor.

Admin MySQL and Browser publish scoped agent-permission boundaries. Admin
database observation is distinct from exact-invocation query interruption.
Browser observation, loopback navigation, interaction, JavaScript evaluation,
upload, and session close are separate capabilities; evaluation and upload
ask per invocation. Loopback-only navigation, exact upload paths, admin and
repository checks, and Coding Mode input leases remain hard safety ceilings.

Credential Store SSH tools publish unified permission metadata evaluated from
arguments before credential resolution. Interactive chat requests can be
allowed once, for that chat, or permanently until revoked. Every grant is
scoped to a destination, which may be one exact address or a deliberately
broader prefix of it — every user on a host, every host reachable with one
credential — while the command is bound by a stable fingerprint. Read-only diagnostics and risky commands are
classified separately and never share authority. Existing credential
scope, destination and host-key checks, redaction, auditing, and short
secret-material leases remain non-overridable ceilings. Runtime CLI wrappers
continue to require authenticated Syrus invocation context and explicit
authorization for operator-host or risky execution.

Provider copy on the homepage and FAQ should use the adapter display names
from `plugins/*/lib/*.rb` and `AgentProviders::*#display_name`, not hand-rolled
model names. As of this release, the provider adapters are Claude Code, Codex,
Antigravity, and Muse Code.

## Editing plugin settings

Administrators can edit a plugin's settings from its page under
**Admin → Plugins**. The Config section renders a form from the plugin's
declared settings: text, number and checkbox inputs, plus a dropdown of active
credentials for settings that reference a credential (a stored credential that
no longer exists is shown as missing rather than cleared). Settings backed by an
environment variable are read-only and only show whether they are set. Invalid
values are reported per field and nothing is saved until every field is valid;
required settings must always have a value. Each change is recorded in the
plugin's **Config history** (who, when, which settings, old and new values;
environment-backed secrets are never recorded).

## Installed vs Enabled

Installed means the plugin's code, migrations, translations, and frontend
assets are present. Enabled means Syrus uses the plugin at runtime. This lets
operators install a plugin during deployment but turn it on only for the
repositories or users that need it.

Some plugins may be non-disableable because they provide core surfaces for a
given distribution. Most should be disableable.

Some bundled plugins are marked experimental. They remain visible in Admin ->
Plugins and are still part of the installed Syrus build, but a self-hosted
instance must enable beta mode before enabling them. When an experimental
plugin is disabled and beta mode is off, the Admin Plugins page shows an
Experimental badge and an Enable beta mode action. The same server-side guard
applies to API calls and dependency cascades, so a stable plugin cannot be
enabled if that action would also turn on an experimental dependency. Beta mode
does not enable any plugin by itself; it only allows admins to explicitly turn
on beta or experimental capabilities.

A disabled plugin is not loaded. Its code stays resolvable, so enabling it
takes effect immediately without a restart, but Syrus does not pay to load
features nobody can reach. Migrations are the exception and always run at
deploy time regardless of enabled state, so enabling a plugin finds its tables
ready.

Disabling a plugin stops it doing work; it does not throw away the data it
already wrote. That data is still cleaned up when its owner is -- deleting a
repository still takes its plugin rows with it, whether the plugin is on or
off.

## Suggested Plugins

Syrus can tell you a plugin is worth turning on before you go looking for it.
A plugin can declare what its own signal looks like, and Admin -> Plugins shows
the ones this instance appears to want, with the evidence behind each: how many
of your repositories are Python, which repositories have a resolvable Django
settings module, whether you are running more than one worker host, or whether
you are on MySQL. Plugins you have already enabled are never suggested, and a
suggestion with no evidence behind it is not shown at all.

The repository side of this is observed while Syrus already has a clone in
hand, during a normal run, so a repository Syrus has never worked on produces
no suggestion.

## Plugin Data

Plugins can own database tables. When they do, table names and model
namespaces should make ownership obvious, such as `linear_tickets` for
`Linear::Ticket`. Plugin migrations should avoid surprising global changes and
should follow the same no-foreign-key policy as the rest of Syrus.

## MCP Tools

Workflow and chat agents see tools through toolsets. A plugin should expose a
toolset as the registration point, but individual tools should stay small and
separately testable. Good tools have narrow inputs, clear side effects, and
structured results.

Every new agent-callable tool definition must include an explicit capability
descriptor. Versioned capability and operation identifiers, aliases retained
after renames, side effects, eligible-role defaults, autonomy limits, and
resource scope form its stable authorization contract. CI rejects missing or
conflicting definitions and identifies the provider, surface, and tool that
needs correction. A plugin may keep its older bundled definitions on a frozen,
manifest-owned compatibility baseline while they are migrated; core does not
carry plugin provider names or inventories, and that baseline cannot grow.
Typed resource scopes are provider-defined through a shared schema contract.
Providers apply the caller's normal resource visibility during lookup; hidden
and unknown identifiers receive the same result. Syrus canonicalizes and
validates normalized scopes and treats any lookup or normalization failure as
a closed authorization outcome.
Resource schemas may additionally return user-scoped authoring choices so the
Permissions Hub can offer visible resources by safe label instead of asking
for database identifiers. Those choices are presentation only; lookup and
validation still enforce visibility when authority is saved or used.

Plugin authors can expose reusable permission metadata through a
`permission_provider`. The provider registers typed resource scopes and
complete capability operations, including effects, classifiers, redactors,
stable fingerprints, eligible-role recommendations, requestability defaults,
autonomy ceilings, and supported authority durations. Tool definitions reuse
the registered immutable descriptor instead of copying policy. Conflicting
operation or resource-type registrations fail closed, and a disabled plugin's
permission metadata is absent from the active catalog. Registration describes
what may be requested; it does not grant authority when a plugin is installed
or enabled.

Permission providers declare deterministic scope migrations when a new
operation version changes the normalized resource shape. Upgrade validation
rejects silent key removal, reuse of a retired identifier, and broader effects,
roles, defaults, autonomy, duration, or risk under an existing identity. A
renamed key must remain an alias; an intentionally removed key stays reserved
through an explicit retirement declaration.

MySQL DB Browser uses this contract to scope connection, database, table,
query, schema, and administrative access independently. Its SQL classifier
distinguishes reads, data writes, schema changes, and administrative effects;
uncertain statements receive the maximum critical-risk classification. Query
authority is limited to one invocation, fingerprints normalize harmless SQL
whitespace, and authorization displays redact the SQL text. Its read-only and
query-operator presets remain inert until an operator confirms them.

Kubernetes Cluster Viewer separates ordinary observation, secret metadata,
workload operations, node administration, and raw kubectl authority. Rules can
target a cluster, namespace, resource kind, or individual object. Observation
may be bounded to a Job and secret metadata to a chat session; mutations and
raw commands require exact-invocation authority. Existing per-cluster agentic
and write toggles remain ceilings and never grant these capabilities by
themselves.

Permission-provider authors can run `Permissions::ProviderTestKit` in their
RSpec suite. A small adapter supplies real provider probes for normalization,
redaction, hidden and unknown resources, uncertain classification, provider or
resource ceilings, descriptor upgrades, and plugin installation. The shared
suite reports the capability operation or resource scope that violates the
contract and verifies that installing or enabling the plugin creates no rules
or leases. Probes must exercise the plugin's real lookup and lifecycle paths,
not return a hand-built answer.

Providers can also register named permission presets made from complete rule
templates. A preset may render several role-, operation-, resource-, and
constraint-specific drafts. Syrus shows every rendered rule for operator
confirmation and creates the rules only after that confirmation. Role defaults
and presets are recommendations only: installing, enabling, configuring, or
migrating a plugin never applies them automatically.

Tool usage is logged so operators can see which tools are active, failing, or
worth consolidating.

## UI Contributions

Admin and repository pages are discovered from plugin declarations. Disabling a
plugin hides those pages, but the compiled JavaScript can remain part of the
app bundle. This keeps runtime enable/disable simple while still allowing
plugin pages to use normal React components.

## Dependencies

Plugins may depend on other plugins. If a dependency is disabled, Syrus should
warn or cascade-disable dependent plugins rather than exposing a broken UI
surface.

## Authoring Guidelines

Plugins that create Jobs with output intended for only some members of a
shared repository can register a `job_visibility_restriction`. The provider
names one Job `origin` and returns the origin IDs visible to the current user.
Syrus combines that restriction with normal repository access everywhere Jobs
are listed, searched, counted, or opened. Unrestricted origins behave exactly
as before, while instance admins retain their existing global access.

User-facing plugin code must use `Job.visible_to(user)` too, including plugin
pages, APIs, search sources, and MCP tools. Direct `Job.where(origin: ...)`
queries are reserved for the owning plugin's background lifecycle work. Full
provider signatures and an example are in the in-app Plugins documentation.

Keep plugin boundaries crisp:

- put plugin-specific tests with the plugin,
- namespace plugin models,
- prefix plugin-owned tables,
- use extension points instead of monkey-patching core behavior,
- make runtime disablement leave the rest of Syrus usable,
- keep the core test suite free of plugin specifics, so removing a plugin
  entirely leaves a passing suite rather than a red one.

Review features can contribute a generic review gate instead of changing core
workflow builders. A gate chooses the stable post-agent slot, declares
before/after ordering, enablement and loop budget, its repair relationship,
step/prompt/tool providers, verdict evidence, failure policy, and optional
panel support. Syrus validates the graph, preserves contribution metadata with
the Workflow, and stops scheduling later plugin-owned review iterations if the
plugin is disabled.

Syrus checks the last two by actually removing a plugin: `bin/plugin-boundary-audit
<plugin>` copies the checkout, deletes that plugin plus everything that depends
on it, and runs a command of your choosing — a boot check by default, or the
full test suite — against what is left.

### Connected account providers

Service plugins can contribute an account connection through the hosted
`connected_accounts:provider` extension point. The provider declaration owns
its stable key and display name, callback route, read-only support, capability
list, and scope catalog. Each scope declares its provider key, human label,
risk (`low`, `medium`, `high`, or `critical`), and the Syrus capabilities it
enables.

```ruby
provides "connected_accounts:provider" => [
  {
    provider: "ExampleService::AccountProvider",
    key: "example",
    display_name: "Example Service",
    capabilities: %w[authorization exchange_code refresh revoke identity validate events],
    callback_route: "/connected_accounts/callback/example",
    supports_read_only: true,
    scopes: [
      {
        key: "records.read",
        label: "Read records",
        risk: "low",
        syrus_capabilities: [ "records.read@v1" ]
      }
    ]
  }
]
```

Every provider capability is a class method taking one context object. The
required methods and their result contracts are:

| Capability | Context fields | Result |
| --- | --- | --- |
| `authorization` | `redirect_uri`, opaque `state`, `requested_scopes`, `read_only` | `authorize_url` |
| `exchange_code` | callback `code`, original `redirect_uri` | Token hash with `access_token`, plus `refresh_token` and `expires_in` when supplied |
| `refresh` | current `tokens` hash | Replacement token hash with `access_token` |
| `revoke` | current `tokens` hash | Boolean `revoked` |
| `identity` | `access_token` | Human-readable external identity `label` |
| `validate` | `access_token` | Boolean `healthy` and a safe, non-secret `message` |
| `events` (optional, provisional) | request `headers`, raw request `body` | Verified `event_id`, `event_type`, and normalized `data` |

`authorization`, `exchange_code`, `refresh`, `revoke`, `identity`, and
`validate` are required. API-key and password providers use the same contract
with a trivial `authorization` implementation. Declare `authorization_kind:
"token"` to expose the administrator-only token-entry UI. The broker validates
the submitted token before storing it, never returns it to the UI, and creates
an instance-owned account restricted to `as_service`. A token provider pins
its API origin in the manifest (`configuration: { api_origins: [ "https://api.example.com/v1/" ] }`),
which becomes the credential's target constraint, and its `identity` result
becomes the account's default label. Providers extend
`ConnectedAccounts::SystemServiceProvider` for the binding plumbing, and read
the token inside `system_invoke` only through the block-scoped
`access.with_token`. A provider may also
declare exact `system_service_identities` and implement
`register_system_access(identity, binding)`, or core may register the identity
and implementation. The broker injects an opaque binding into the registered
service; only that binding can open a block-scoped lease, and each use is
audited. The broker calls the service's fixed `system_invoke(context)`
implementation and never yields credential access to caller-supplied code. An
identity string alone grants nothing. The system path cannot use
user-owned accounts or act as a general plugin credential bypass. Installed
in-process plugin code remains trusted and is not a sandbox boundary. Providers
that declare
`events` must verify authenticity and fail closed before normalizing a push.
Token-bearing `exchange_code` and `refresh` results are returned only to the
Connected Accounts broker. Providers must not log token material or include it
in exceptions, user-visible output, or other external results.

Syrus rejects malformed declarations and providers with missing or invalid
method signatures at load time, with the reason visible in plugin health.
Provider authors can require `connected_accounts/provider_test_kit` and run
the shared `"a connected accounts provider"` RSpec examples. The bundled fake
provider is the reference implementation used by development and tests.

Service plugins register concept-level capabilities such as `mail.read@v1`,
not provider endpoint names, and keep acting identity explicit in the
`connected_account` resource scope. Split authority at least into read/search,
draft or private creation, actions that affect other people, delete, and
administration. Send/share/invite and similar outward operations default to
asking for exact-invocation authority. Service-specific mailboxes, calendars,
drives, channels, or comparable selectors belong in the scope's typed
`sub_resources` object rather than in the capability name.

The bundled, experimental **Mail** and **Personal Calendar** concept plugins
provide the read-only reference pattern. They are disabled by default. Mail
adapters implement keyed, provisional `search` and `read_message` capabilities;
personal-calendar adapters implement keyed, provisional `list_events` and
`get_event` capabilities. The personal-calendar name deliberately distinguishes
account calendars from Syrus's operations Calendar plugin.

The bundled, experimental `google_workspace` adapter depends on Connected
Accounts, Mail, and Personal Calendar. It supplies authorization-code OAuth with
PKCE, offline refresh, identity and health checks, revocation, read-only Gmail
search/message reading, and Google Calendar `list_events` and `get_event`
operations. Gmail and Calendar permissions are separate opt-in scopes; a
Calendar-only connection has no Gmail access, and reauthorization can add a
scope without disconnecting. Gmail bodies are converted to bounded plain text,
while attachments are listed by name, type, and size without being downloaded.
Instances supply their own Google OAuth client credentials; endpoint and scope
settings remain pinned. Gmail read access is a restricted scope. Operators
should check Google's current verification and restricted-scope policies rather
than rely on policy details embedded in Syrus documentation.

Both concept plugins select a connected account explicitly, request only their
read scope through the account broker, and require an authorized invocation.
Adapters receive short-lived access rather than stored token material. The
concept layer labels returned data `external_untrusted`, removes markup, writes
oversized bodies and fetched attachment content to workspace files, and keeps
metadata-only attachment listings in context without downloading them. Adapter
tests can use the bundled fake adapters without network access; their plugin
docs describe the context and result shapes.

Data removal is a separate, explicit operation after uninstall. Operators can
preview it with `bin/rails 'plugin:data[name]'` and confirm it with
`bin/rails 'plugin:purge[name]'`. Purge removes declared plugin tables,
plugin-owned rows and fields stored on shared tables, and contributed external
resources; disabling or uninstalling alone retains all of them.
Credential Store contributes cleanup for credentials in the purged plugin's
type namespace and their access-audit rows, even after that plugin's code has
been removed.

Bundled plugins can also declare `config/plugin_ownership.yml`, covering their
configuration keys, workflow vocabulary, routes, data, tools, frontend
contributions, documentation, and domain terms. A checked-in compatibility
quarantine records existing core vocabulary as per-file baseline counts.
Boundary checks report new files, increases, and decreases as nonblocking
shadow-mode trends; developers do not update counts merely to make CI pass.
String counts are inventory rather than proof of architectural ownership, so
the subtraction command reports them separately from physical removability.
Enforcement is disabled by default and requires a later explicit operator
decision.

## Capability families

Families group related optional contributions into a documented contract. A
plugin names one or more provider classes and declares the stable capabilities
each class `implements`; experimental capabilities use the explicit
`provisional` list. Syrus can show these declarations without loading plugin
code, never invokes an undeclared capability, and excludes disabled plugins.

Every capability specifies its stability tier, input context, absent behavior,
and composition rule (`collect`, `broadcast`, `first_claim`, or `keyed`).
Providers implementing a keyed capability also declare their selector with
`key:`, keeping provider selection manifest-only and lazy.
Operators can inspect declarations on the plugin's Admin detail page or with
`syrus plugin capabilities` without loading provider classes.
Enabled providers are checked when plugin health is first resolved after boot.
Non-conforming family declarations are withheld without disabling unrelated
features, while disabled plugins stay unloaded. Both surfaces show the precise
conformance failure.

Core calls family capabilities through one dispatcher and passes an immutable
context object. Providers accept that object as one positional argument and
read only the fields they need. The initial contexts cover repository,
workspace, grader, and Job calls. Context fields are additive, so a provider
keeps working when a later Syrus release supplies more context.

The dispatcher applies the declared composition and absent behavior, records
timing, and contains provider crashes, timeouts, and open circuits as neutral
declines or empty contributions. Missing keyed providers and deliberate
provider validation failures remain typed, caller-visible errors rather than
being reported as plugin crashes.

## Execution Backend Contract

Execution backends use the stable, versioned `Execution::Backend` contract.
Version 1.0 requires implementations to preserve read/write mount modes,
enforce the requested network profile, translate memory, CPU, and I/O limits,
make the persistent MCP daemon reachable through the advertised socket, and
reject malformed requests consistently. When a provider declines a request,
Syrus tries the next provider and ultimately falls back to local execution.

Syrus ships `Execution::BackendTestKit`, a transport-neutral RSpec conformance
suite. An in-tree or closed-source backend supplies a small adapter that runs
the real backend and reports a normalized observation of its transport. This
lets the same assertions cover local processes, containers, and private
execution systems without exposing backend internals. The operator guide
contains the adapter API and invocation example.

## Background jobs

Subclass `PluginJob` and declare `plugin :your_plugin` for plugin-owned
background work. Jobs use `plugin_your_plugin` by default, including jobs from
external plugins, and share a default concurrency cap of two. Pass
`concurrency: 5` to raise that cap, or use `queue_as` when a job genuinely
requires a specialized worker queue. The cap uses a renewable 15-minute lease,
so long-running jobs remain limited while abandoned slots recover. Plugins with
an unusual recovery window can pass `concurrency_duration: 30.minutes`.

Ordinary failures retry five times with polynomial backoff. After the final
attempt, Syrus discards the job and records the error in plugin health. Queue
depth, failed executions, and discarded-job counts are visible on the admin
Queue and Plugins pages.

## Monitors

The experimental Monitors plugin checks deployed apps with deterministic
steps and typed assertions, and starts an agent only when a confirmed failure
needs investigating. It is disabled by default and depends on Credential Store.

This part provides the records, the rule service, the runner, the scheduler, retention and the monitors list, in-flight and run-inspector views. A **target** names a
base URL, the hosts steps may reach, credential references that point at
Credential Store credentials by name, and an optional revision source. A
**monitor** has a schedule of 1 to 1440 minutes, an optional run after each
deploy, an alert policy (investigate automatically or alert only) and a
`product_regression` handling (offer a fix Job, or file it automatically).
Every saved definition is an immutable, numbered version that holds ordered
steps with their assertions, extracts and enabled state, teardown steps and
references to shared script modules. Comparisons are equals, not equals,
exists, missing, contains, and length and numeric comparisons; there is no
regular-expression operator.

Built-in network checks include `tcp` port connections, `tls` handshakes with
a typed certificate-expiry assertion, and `email` waits against a target's
test-inbox JSON endpoint. Email results expose their body, links and JSON fields
to later assertions and extracts.

Reusable **monitor templates** are versioned definitions with named variables.
An administrator supplies one row of values when creating each monitor and
updates those rows when the template's variable names change. When a template
changes, the rule service renders and versions every monitor made from it; any
rendered change that loosens a check remains pending until an operator approves
it. Templates are managed beside targets and shared modules, and
agents can instantiate them with `monitor_create` by passing `template_id` and
`variables`.

All changes go through one rule service, so the UI and agents are held to the
same checks. A change that loosens a check (removes an assertion or a step,
widens a deadline or a latency budget, relaxes a comparison, disables a step or
whole monitor, or extends a disable expiry) is saved as a pending version and
only becomes current when an operator approves it. Re-enabling and shortening
an expiry are immediate; an approved disable with an expiry turns itself back
on once it has passed. Refusals carry a typed reason code and a translated message.

Each execution of a monitor is a **run**: `queued`, then `running`, then
exactly one of `passed`, `failed`, `cancelled` or `interrupted`. A **failed run** is
one execution. An interrupted run never counts toward confirmation.

Monitors repeats a failed run up to twice. A passing repeat records a **flake**
without sending an alert. Two failed repeats open a **Monitor Failure** for
the failing step and outcome or update the matching open failure. Operators
can acknowledge a failure once with a reason. Two consecutive passing runs
close it. A confirmed failure never automatically files an Incident.

An **alert** is a notification. Each new Failure sends one opening alert.
Further confirmations update its count without repeating the alert. The banner
and opening alert link to **Monitor failures** (`/monitors/failures`). A failed
teardown sends a separate alert linking to the run, even if the run passed.

Older monitoring guides call an automatically opened Failure a “monitor
incident”. An **Incident** is a separate record filed by an operator. Monitors
works independently when Incidents is disabled. Saved links, confirmation
cards and notification preferences still work. In notification settings,
**Monitor failure alert** controls the opening alert separately from teardown.

Signed-in operators open **Monitors** from the main navigation. The
**Monitors** tab lists each monitor's state (passing, failing, flaky or
disabled), its last run, its 30-day pass rate and a sparkline of recent
durations, and the shared filter bar filters it by name, state and alert
policy. The **In flight** tab shows the runs executing now, the step each is
on, and the elapsed time of the run and of the step against their deadlines,
updating live as steps finish. Opening a run shows the **run inspector**: every
step's outcome with the expected and actual values, timings, the request and
response, script log lines, teardown results and any screenshots or browser
logs, with a **Run again** button.
Opening a monitor shows its **monitor page**: the steps and assertions,
schedule, alert policy and enabled state, run history, per-step durations,
failures, and saved versions with structured diffs that flag loosened checks.

In **Actions**, choose **Monitor** to edit a check or run it. **Dry run** opens
a draft for testing without saving or sending alerts. **Run now** and **Repeat
run** start live checks after confirmation. **Deploy monitor target** lets an
administrator announce a revision already deployed and start after-deploy
checks. **Alert** commands let you acknowledge a failure with a reason.
Investigations and their decisions require write access to the linked repository.

The monitor failures page (`/monitors/failures`) lists open, acknowledged and recently closed failures
of every monitor, each linked to its runs.

Signed-in users also create and change monitors there. The **editor** covers
steps, assertions, extracts, TypeScript scripts, teardown, schedule, alert
policy, target and credentials, and every save goes through the same rule
service the MCP tools use, so the UI accepts and refuses exactly what a tool
would, with each refusal shown as a typed reason at its place in the
definition. A changed definition cannot be saved until a **dry run** of exactly
that definition has passed; the dry run's result appears in the run inspector
layout. A change that loosens a check is shown as pending and takes effect only
when an operator presses **Approve** on the monitor page (or discards it with
**Reject**); the monitor keeps running its previous version meanwhile. The
**Targets** page creates and edits targets, their host allow-lists, credential
references and revision source, and a **Shared modules** page saves new
versions of shared script modules. On the monitor page, **Run now**, **Disable
monitor** and **Disable step** (each with a reason and an optional expiry) and
their enable counterparts are available.
A monitor has at most one run in flight, so a scheduled run that is due
meanwhile is skipped and counted on the monitor. Every run keeps a typed
result per step (passed, assertion failed, timeout, unreachable, auth failed,
script error, setup failed or skipped) with redacted evidence such as bodies
and logs, and never creates a Job, Workflow, Step or Run. A pool of Node
processes on workers executes runs, up to the **runner pool size** setting per
worker, and a run only goes to a worker that has what it needs.

The runner executes three step types itself. `http` sends a request with a
method, headers, a body and a named credential, and keeps the request and the
response as evidence. `poll` repeats another step at an interval until its
assertions pass or its deadline runs out. `wait` pauses for a fixed time. The
assertions `status`, `header`, `json`, `json_schema`, `body_contains` and
`latency` check what a step saw, and an `extract` saves a value into a
variable for the steps after it. Every request is checked against the target's
host allow-list first, and a disallowed host fails the step as setup failed
before anything is sent. Redirects are not followed. A credential is attached
by its name and its value never appears in a stored result or artifact.

A scheduler tick, about once a minute, starts the run of every enabled monitor
whose interval has passed since its last scheduled run, and switches expired
disables back on. A due monitor with nothing in flight gets exactly one run; one
that is still running is skipped and counted. **Run now** starts a manual run
outside the schedule and is refused, naming the run in the way, when one is
already in flight.

A **dry run** executes a definition that has not been saved against its target
without creating a version. It is kept as its own record and stays out of run
history, pass rates and failures. Saving a monitor or a changed definition
requires a passing dry run of exactly that definition against the same target
within the last hour, otherwise it is refused as `dry_run_required`.

A recurring purge enforces two instance settings, both under the plugin's
settings: step results are kept for 90 days and artifacts (screenshots, bodies
and logs) for 14 days by default. The runs themselves are kept, so history and
pass rates survive.

A **browser** step drives a headless Chromium (Playwright) through `visit`,
`fill`, `select`, `click`, `wait_for` and `screenshot` actions, and its
`element` (visible, hidden, text, count) and `url` assertions look at the page
as the step left it. The browser lasts for the whole run, so later steps and
scripts (`ctx.page`) continue on the same page. Every request, redirect hop and
WebSocket is held to the target's allow-list: a navigation to another host ends
the step with `setup_failed` naming it, and a blocked sub-request is marked in
the network log. Each browser step keeps its console log, network log and a
screenshot as evidence, shown in the run inspector. A run with a browser step
goes only to a worker that advertises the `browser` runtime, which workers with
the worker image's Chromium do.

A target can have a **revision source**: a request and a JSON path (for example
`GET /version` and `$.build.sha`) that report the revision it is deployed at.
Every run records that revision when it starts. Each scheduler tick reads the
revision of every target that has a monitor set to run after each deploy; the
first revision read is only a baseline, and a later, different one records a
deploy (old revision, new revision, time) and starts those monitors. A deploy
pipeline can announce a deploy instead with
`POST /api/v1/admin/monitors/targets/<id>/deploys` and the body
`{"revision": "<revision>"}`, authenticated with an administrator's API token;
it records the same deploy, and announcing the revision the target is already at
records nothing. A failed run, a confirmed failure and the monitor page show the deploys
between the last passing run and the failure.

A **script** covers whatever the built-in steps and assertions do not. A
`script` step, or a `script` assertion on any step, is a TypeScript module that
exports one async function. It receives a context with `ctx.http` (requests to
hosts on the target's allow-list, with the target credentials the step lists
attached by name), `ctx.vars` (variables of the run, readable and writable, and
kept for later steps and teardown), `ctx.expect` (an expectation that records
the expected and the actual value), `ctx.log` (lines kept as evidence) and
`ctx.page` (the run's browser page when the monitor has a browser step, otherwise null). A script step passes when the
function returns. A failed expectation is `assertion_failed`, an overrun of its
deadline is `timeout`, a refused or failed request keeps its own typed outcome,
and any other throw is `script_error` with the error class and stack. A script
assertion is given the step's result and ends the step the same way. TypeScript
is type-checked when a version is saved, and a type error refuses the save with
its position. Each script runs in its own Node process with a deadline, a
memory cap, no file system, no environment and no network beyond the target's
allow-list.

A **shared module** is versioned TypeScript that monitors list under `modules`
and scripts import as `monitor:<name>`; a script step can also run one of its
exports directly. A definition runs the module version it was saved with.

**Teardown** steps always run after the main steps, on every path out of a run:
a pass, a failure, a timeout, a crashed script or a cancellation. Their results
are kept apart from the steps' and show the variables the steps had set. A
teardown failure is recorded but never changes the outcome of the run.

Signed-in members can acknowledge a confirmed failure. Only writers on the
target’s linked repository can start an investigation, accept a proposal,
or reject one. If you lose write access or the repository is unlinked,
the proposal stays pending.

Administrators can also work with monitors from chat. Twelve typed tools read
monitors, runs and targets, dry-run a definition, create and update monitors,
pause and resume a monitor or one step, run one now, acknowledge a failure
and request its one investigation. Use `failure_id` from `monitor_show` or
`GET /api/v1/app/monitors/failures` with `monitor_acknowledge` or
`monitor_investigate`. Existing `incidents` paths, `incident_id` arguments and
pending confirmations still work. Conflicting IDs are refused.
The tools use the same rules as the editor: a change is checked first, a
change that cannot be saved or run is refused with a typed reason before any
confirmation is offered, and one that loosens a check is held as a pending
version until an operator approves it, exactly as in the UI.

## Data Invariants

Data Invariants stores versioned SQL rules for checking Syrus or an external
MySQL or PostgreSQL database. Each result row represents a violation. The
plugin provides a rule editor and check history. Its MySQL and PostgreSQL
adapters stream results in read-only transactions with statement timeouts.
Publishing a version checks the declared output columns even on empty results
and compares violation identities across two reads of one snapshot. Each read
has time, row and byte limits. Edits preserve the original SQL, typed parameters,
evidence settings, pagination, cursor and consistency requirements in version
history. When editing SQL or parameters, confirm that the keys still identify
the same violations or reset identity. Changing the identity columns, their
observed types or the resolved database connection requires a reset, even if
the credential reference stays the same. Local Syrus targets use a dedicated MySQL reader.

In Actions, search for **Invariant** to see commands available to you.
Use the current item or choose a database target, rule, running check or
violation by ID. You can register or edit a target, preview SQL and create
a rule. **Publish rule** saves a tested version. **Activate rule** separately
confirms the version and cursor choice. You can also test or disable a rule,
change its schedule, run a check or cancel a running check as an administrator.
For violations, you can request a recheck or record a classification.
**Edit job policy** opens the rule’s policy screen. **File corrective job**
lets you review the destination and instructions before confirming a filing.

To register the local target after deployment, enable Credential Store,
MySQL DB Browser and Data Invariants. Save a MySQL DB Browser connection
with writes disabled and a separate SELECT-only account. Match the Rails
primary TCP host, port and database. Set `SYRUS_INVARIANTS_READER_CREDENTIAL_ID`
to its Credential Store ID on the web and worker processes and restart them.
An administrator with access to the credential can then choose **Syrus**
under **Data Invariants → Database targets**, name the target and save it.
SQLite is unsupported. No target or check is created during deployment.

Bundled SQL packs are installed explicitly. The loader checks the release
checksum, SQL dialect and stable rule IDs, then samples the rules before
saving any versions. Reinstalling the same release is a no-op. Upgrades
stage new versions for review and keep active versions running until you
activate their replacements.

Each enabled plugin that owns database tables can contribute a versioned
MySQL pack named `plugin_<plugin name>`. For example, `plugin_monitors`
version 1 checks monitor runs and deployment events. Disabling or removing
the contributor blocks installation, activation and execution of its rules.
You can still inspect saved versions, checks and violations in Data Invariants.
Previously enabled rules can run again when the contributor returns.
The separate SQLite search indexes have offline checks only.

The optional compatibility bridge is off by default. To show existing
Data Invariants findings alongside the legacy monitor, set
`SYRUS_INVARIANT_MONITOR_BRIDGE=1` on the web processes and restart them.
It requires the enabled plugin and administrator access to violations.
The admin banner links to Data Invariants at `/data_invariants/violations`.
The unfiltered `GET /api/v1/admin/invariants` includes a `data_invariants`
summary and up to 100 newest open episodes from enabled, valid rules on
the local Syrus target. The count covers all matching episodes. Waived
and accepted legacy findings are omitted. The compatibility API reports
informational findings as warnings. Use each episode's `details.path` to
inspect it with normal Data Invariants permissions.

The bridge reads stored results. It does not register a target, activate
checks, enable automatic Job filing or replace the legacy monitor. The
`only` and `job_id` filters continue to query legacy checks, and
`include_resolved=true` still returns legacy history. During comparison
both monitors may report the same problem. Review overlap, missed findings,
false positives and query load before deciding whether to change production
monitoring. To roll back, unset the variable and restart the web processes.
Both histories and the independent rule schedules remain intact.

The optional MySQL pack `syrus_relational` version 1 checks approval records,
unreleased locks, active work under terminal parents, idle Workflows,
running Jobs without active Workflows, failed or abandoned dependencies
and stranded landing ownership. Lock leaks and stalled landing lanes have
a 15-minute grace period. Blockers get one hour and idle work gets two
hours, extended to three days for a running Job whose last Workflow is
blocked. Terminal WorkUnit lock ownership is also reported immediately,
once per owner. Each rule requests a full scan every hour to catch changes
to related records.

Version 1 of `syrus_operational` for MySQL and
`syrus_operational_postgresql` for PostgreSQL checks for circular waits
lasting 15 minutes, repeated failures within an hour, provider outages
over the last 30 days, two hours without landing progress, and paused
rebases holding approved or landing Jobs for an hour. It also reports
reconciler events from the last 24 hours that formal proofs say should
never occur. Each successful complete scan can resolve missing identities.

Provider outages count failures and successes from the agentic steps
currently available on the target. Enabling or disabling a plugin can
change which runs count across the full 30-day window.

Use a database with the current Syrus schema. Refresh the landing queue
snapshot before checking branch capacity. Retry checks need three hours
of failure history written by upgraded workers to cover the full lookback.

Chat agents can list and read rules, checks and violation histories, and
list links to visible Jobs. Administrators have access across rules. Other
users need separate grants per rule for rules, checks, violations and Job
links. Each read checks current grants and asks for approval by default.
Large results are paginated to fit 64 KiB. Coworkers also need the matching
capability. Tools report failure codes and cursor progress with masked evidence.
These reads never run SQL or return credentials, raw cursor values or result rows.

Chat operators can also test a draft or saved rule with
`test_data_invariant_rule`. It returns bounded validation and EXPLAIN warnings
without saving checks, violations, cursors or Jobs. Use
`create_data_invariant_rule` and `update_data_invariant_rule` to test and save
versions, `enable_data_invariant_rule` or `disable_data_invariant_rule` to
control activation, and `run_data_invariant_rule` to queue a manual check.
`reset_data_invariant_cursor` stages a reset or rewind for the next scan.

Each durable action requires `confirm: true` and approval for the exact request.
Approval details show the cursor operation and `confirm_same_identity` when
supplied. They omit SQL and bind values.
Use numeric target, rule and version IDs. Administrators have all actions.
Other operators need separate target grants for editing, testing, activation,
execution and cursor changes. Viewing and connection management confer no
rule actions. Activation checks that the publisher can run scheduled checks
with the original chat, app or admin credential access. Workers recheck access
before execution. Disabling a rule requires activation permission and works
even when its credential is unavailable.

Open **Data Invariants** beside **Monitors** at `/data_invariants`.
Legacy Admin links redirect after authorization. Under **Database targets**,
administrators can register an external database. In the target or latest
rule editor, choose an authorized MySQL or PostgreSQL connection by its saved
ID. Check the label, database and PostgreSQL schema before saving. Operators
with the target’s connections grant can select profiles with Data Invariants
read access even when DB Browser is disabled. Only administrators see the
management link when DB Browser is enabled. Syrus targets keep their dedicated reader.

In chat, call `list_data_invariant_connections` with the target ID, then
`bind_data_invariant_connection` with `target_id`, `connection_id` and
`confirm: true`. For a replica pair pass a distinct `replica_connection_id`.
After remapping, test a draft and republish. Saved tests require the original read connection.
If the target has rules, replacing the connection requires edit, test, activate
and cursor access. Confirm the reset (`confirm_reset: true` in chat) to stop
all rules on that target. History remains available. Review and republish
each rule after a bounded test to start fresh violation identities, then
explicitly activate with a full cursor reset.

Non-admin operators need credentials scoped to them for the `api` surface.
The session API lives under `/api/v1/app/data_invariants`.

Open a target to test a SELECT, configure identity columns, pagination and
incremental bounds, and inspect full scans and index warnings. To preserve
every digit, use double quotes around large integers in parameters, cursor
overlap and reconciliation intervals. For example, enter
`"overlap":"9007199254740993"` in the cursor configuration.
Saving a version requires edit and test access. The rule page shows the test
plan and warnings after saving. **Rules** shows immutable versions.
Open the latest to edit it. Changing the schedule requires edit and
activation access. For external targets, you also need access to the target’s
credential through the app, even if an administrator published the rule.
Schedule editors need the same background read grant as the publisher.
**Check history** has its own per-rule view permission.
Each check reports its trigger, version, work, duration, truncation, deferrals
and any failure code. Cursor values require cursor access.

A new rule starts as a draft. Saving an edit
leaves the active version running. Select a version, choose a cursor action
and use **Test and activate**. Every activation requires a successful bounded
test. Reset for the first scan or a change to the source, identity generation
or cursor. Compatible incremental versions can resume from the last completed
interval or rewind to an earlier completed check ID. A failed scan preserves
the last completed cursor.

Disabling a rule suspends observation, scheduling and automatic Job eligibility.
Job eligibility reflects the saved policy and rule state.
Queued checks stop and running checks cannot commit further pages. Open
violations, check history, versions and cursors remain intact. An invalid rule
shows recovery instructions. Check cursor types and comparison operators
when a column type changes. Restore missing credentials, repair the schema
or publish corrected SQL, then test and activate again.

**Job policy**

Open a rule at `/data_invariants` and use **Job policy**. Policies start
disabled, including rules with older intent settings. Administrators and
operators with rule visibility and the target’s `manage_job_policy` grant
can configure them. You need write access to the current and proposed
repositories. Viewing, editing or running a check alone grants no authority
to set a policy.

**Manual** requires an active repository, an operator prompt (up to 4,096
bytes), a requested outcome, a violation limit (1–50) and an evidence budget
(128–16,384 JSON bytes). Choose `investigate`, `prevent_future_instances`,
`repair_existing_instances` or `prevent_and_repair`. Templates can use
`{{rule}}`, `{{version}}` and `{{requested_outcome}}`.

**Automatic** also requires a detection count (1–10,000), minimum age
(0–31,536,000 seconds), grouping by rule or violation, cooldown
(1–31,536,000 seconds) and maximum active Jobs (1–100). Eligibility
requires an enabled, valid rule and continuing authority for the operator
who saved the policy, including the target’s `file_job` grant and permission
to view the rule’s violations. Each retry checks these permissions again. Disabling
the policy clears its settings.

Each new link preserves the operator’s request, rendered prompt, rule
version, violation IDs and masked evidence. Linked Jobs show the requested
outcome. Only later observations can establish what changed.

On a rule or open violation under `/data_invariants`, choose **File Job**,
review the episode, destination, requested outcome and full instructions
for a new Job, then confirm. Reusing a Job keeps its original instructions.
You need the target’s `file_job` grant, access to the rule and violations,
and write access to the active destination repository. The rule view offers
the first eligible unlinked episode. Open a violation to select a specific one.
In chat, call `file_data_invariant_job` with `target_id`, `rule_id` and
`violation_id` for a preview. Show the operator the `rendered_prompt` as text
for review. After operator approval, repeat with the
returned `confirmation` and `confirm: true`. Changes to the policy, active
version or rendered prompt require a fresh preview. You can retry a failed submission.

Automatic filing counts completed checks of the active version and skips
episodes with a recorded disposition. A failed filing is retried on the
maintenance tick. Episodes in the same group share one active Job for the
same requested outcome. The prompt includes a bounded sample. Later links
preserve the original instructions. Automatic filing waits for the cooldown
after completion and respects the rule’s active Job limit. A continuing
episode alone never triggers another Job for that request.

Close the rule’s open Jobs before switching destination repositories.
Reopening a Job clears its displayed completion and recurrence. The next
closure starts a fresh cooldown. If a Job reopens in a former destination,
its group waits until that Job closes. Other groups can still file within
the active Job limit. If a reopened Job and its successor are both open,
both count toward the limit. New episodes still attach to the current
Job for their group even when the limit is reached.

Use `list_data_invariant_job_links` with an optional `rule_id` or
`violation_id`. Both the link grant and Job visibility are required.
Closing or merging a prevention Job can leave historical data open.
Each link shows whether an authoritative check confirmed resolution and
whether a new episode appeared in the group after completion. A repeated
sighting of the same open episode is not a recurrence. Absence of a new
episode does not prove prevention.

Administrators can also use `POST /api/v1/admin/data_invariants/rules/{id}/disable`
and `POST /api/v1/admin/data_invariants/rules/{id}/activate`. Send the saved
`version_id` and an explicit `operation` of `resume`, `rewind` or `full_reset`
for activation. Include `from_check_id` for a rewind.

Open **Data Invariants → Violations** at `/data_invariants/violations` to
filter episodes by status or search by identity, episode, rule or reason.
A filter can contain up to 32 conditions, groups and negations combined,
including at most four negations.
Open an episode to compare masked evidence and follow recurrences.
Viewing violations, rules, checks and Job links requires separate access.
Only Jobs you can see appear. With the target's `acknowledge` grant you
can record one reasoned decision per open episode, including a waiver,
acceptance of legacy data or a reported prevention change. A new episode
after such a report is flagged. No decision verifies a repair.

**Recheck rule** uses run permission and your database credential access.
It requests a check of the active rule, which may cover only a subset of
identities. Suspended observation and inconclusive checks preserve the
last known status.

Each committed page adds one occurrence per violation to the check history.
The target, rule, identity generation and declared keys identify an episode.
Use an optional `discriminator_column` to distinguish multiple violations for
one record. Include it in any pagination key. Compatible edits preserve the
first and latest detection times and the count. Keep evidence columns separate
from identity keys, discriminators and fixed or incremental cursors. Evidence snapshots mask all
non-null values and are limited to 4,096 JSON bytes. Waivers and acceptance
of legacy data retain their reasons while detections continue. Resolution
ends the episode. A recurrence starts a new one without the previous decision.
Only a successful targeted check or complete scan can confirm that an
identity is gone. Partial, failed, cancelled or disabled checks leave it open.

Internal draft tests run plain EXPLAIN and compare two bounded reads without
saving a version, activating a rule, advancing its cursor or opening violations.
Reports flag full scans and uncertain ordering and include up to five masked
samples. Each statement is limited to five seconds and each read to 100 rows
and 65,536 JSON bytes. Smaller rule limits take precedence.
Draft tests distinguish SQL syntax errors and missing tables or columns from
connection failures. Cancellation is checked before each statement and while
processing results.

Use non-null finite numbers, dates or timestamps for ascending cursor keys.
Text keys are unsupported because their order depends on database collation.

To opt into keyset pagination, set `pagination` to
`{"columns":["tenant_id","id"],"page_size":50}` or use a single key such as
`["id"]`. List the complete unique identity in ascending sort order. Project
immutable, non-null signed integer columns directly and leave ordering and
limits to the engine. Offset pagination is rejected. A separate incremental
cursor is optional. Row and byte limits cover the whole check.

For incremental selection with or without pagination, set `cursor` to
`{"strategy":"append_only","columns":["id"],"overlap":20}` for increasing
integer keys or `{"strategy":"updated_at","columns":["updated_at","id"],"overlap":60}`
for UTC timestamps with an integer tie-breaker. Project non-null cursor
columns directly. The database supplies the maximum key or server time
before the scan. Overlap rechecks a range of keys or seconds for late commits
and timestamp rounding. A reset starts without a lower bound. Only a completed
interval advances its cursor. Before scanning the interval, Syrus rechecks
up to 100 open identities, oldest detections first, subject to the rule's
limits. Confirmed historical violations count once even if the interval also
includes them. Preventing new bad writes leaves existing violations open.

Add `"reconcile_interval_seconds":86400` inside `cursor` for a daily full
scan, or choose another positive interval in seconds. Full scans start on
their own schedule, can find older rows outside the window and leave the
incremental cursor unchanged. Omit the setting to skip scheduled full scans.

After an interruption, a statement-consistent check can retry once from its
last committed page. Inserts ahead of the key can appear in the new snapshot.
Earlier inserts wait for a new check. Checks requiring a single snapshot
stop if it is lost. Cancelled checks do not resume.

Enabled rules run at their configured intervals with up to 30 seconds of
jitter by default. The scheduler checks for due rules about once a minute. Scheduled
runs use the publishing operator’s permissions. Each target defaults to
one running check, 20 pending checks and 60 starts per rolling minute.
A full queue skips new work. Busy targets, rate limits, connection pool
pressure and excessive replica lag delay checks by 30–60 seconds up to
three times. The 15-minute timeout for abandoned queued work starts no
earlier than scheduled delivery. You can cancel during this delay.

Set target `runtime_limits` to bound work. For example,
`{"query_ms":2000,"check_ms":90000,"pages":50,"starts_per_minute":10}`
limits each read to two seconds and each check to 90 seconds and 50 page
attempts. Row and JSON byte limits apply per read and across the check.
Statement and connection counts carry across automatic retries. The default
of four connection attempts allows three lag deferrals and a final attempt.
Lower limits can stop a check sooner. PostgreSQL checks also enforce
deadlines and poll for cancellation while waiting for a server response.
A budget failure leaves the outcome unknown.

Bind the saved replica connection before publishing to use a read replica.
Checks never fall back to the primary. When available, check details show
replication position and lag. Set `max_lag_seconds` in `runtime_limits` to
defer checks on excessive or unknown lag. PostgreSQL measures time since
the last replayed transaction, which can increase on an idle database.

The `syrus_data_invariants_` gauges on `/metrics` report ready, running and
failed checks, scheduling delay, cursor age, page attempts, streamed rows
and bytes, query time, throttling and open or recurring violations. They
carry no row values, query text or credential labels.

When you disable the plugin, queued checks stop immediately. Running checks
keep their target slots until they stop or expire, even if you re-enable the plugin.
An immediate re-enable cannot turn an interrupted check into a pass.

To run a saved rule manually, send an administrator request to
`POST /api/v1/admin/data_invariants/rules/{rule_id}/checks`. Inspect progress at
`GET /api/v1/admin/data_invariants/checks/{check_id}` or request cancellation at
`POST /api/v1/admin/data_invariants/checks/{check_id}/cancel`. Only a completed
check with no violations passes. Incomplete, skipped, disabled, cancelled,
failed and unavailable checks have an unknown outcome.

Manual incremental checks default to `{"operation":"resume"}`. Use
`{"operation":"rewind","from_check_id":42}` to replay from a completed check
of the same version or `{"operation":"full_reset"}` to read from the beginning.
A successful full reset accepts a lower maximum or corrected database clock
and clears the cursor for an empty append-only result. A failed reset leaves
the previous cursor in place.
For a failed or unavailable statement-consistent check with a saved page,
send `{"operation":"resume","from_check_id":42}` before a newer check completes
to continue within the original bounds. Check details show the operation and
source check IDs without exposing cursor values.

Enable instance beta mode, then enable Credential Store and Data Invariants
under **Admin → Plugins**. External targets reference a saved connection ID.
On upgrade, run the [external target migration](https://github.com/tkadauke/syrus/blob/main/plugins/data_invariants/README.md#upgrade-external-targets)
as an administrator with access to the original credentials. Review the dry run
and map any ambiguous IDs explicitly. Unbound targets cannot run. The dedicated
Syrus target needs no migration. To roll back an external binding, stop
checks, preview rollback with the exact saved IDs, then apply it. The
profiles and historical violations remain available. Restore the binding
before resuming checks on this release.

Use MySQL 8 with `max_execution_time` or PostgreSQL with a trusted server
certificate. PostgreSQL readers need CONNECT to the database and USAGE on
`public`. Review inherited privileges, including PUBLIC grants, and withhold
schema creation and temporary table privileges. Test on representative rows
before activation. Some MySQL clients cannot stream text results from
prepared statements. An unavailable check leaves existing violations open.

Use a dedicated login with SELECT access only to the required tables and
no file or administrative privileges. MySQL reuses a MySQL DB Browser
connection with a default database. PostgreSQL requires verified TLS and only
the public schema. For both engines, explicitly allow the host and grant
`data_invariants` on the original caller’s surface. Activation and all queued
checks also require `database.scheduled_read` on the `api` surface. Browser
write and agent permissions do not grant this access. Disabling DB Browser
leaves external checks running. A missing or revoked connection leaves the
result unknown and blocks cursor advancement, episode resolution and Job filing.
Rotating a password preserves progress. For a different database, reset identity
and activate with a full cursor reset.

In **Credential Store**, edit the credential for the saved connection and
choose **Data Invariants access**. New browser connections start with access
off. Choose **Preview only** to validate and preview rules. Choose
**Background checks** to also activate and run them. Save changes.
Background checks add the API surface to a restricted list and grant the shared
`database.scheduled_read` permission. Choosing **Off** removes both invariant
read permissions, including the shared scheduled grant. Review allowed
surfaces separately if you also want to remove API access. The setting
applies to every profile using that credential.

For a legacy login without a saved profile, you can
approve creation with `"create"` in the primary or replica mapping and keep
the returned ID for rollback. Migrated PostgreSQL profiles use the
existing `data_invariants.postgresql` credential, the public schema and full
TLS verification. Migration grants no additional database or agent access.
Use an administrator bearer token to list targets at
`GET /api/v1/admin/data_invariants/targets` and rule settings at
`GET /api/v1/admin/data_invariants/rules`. Neither endpoint exposes SQL or
credentials. Disabling the plugin blocks access and preserves rule history.
