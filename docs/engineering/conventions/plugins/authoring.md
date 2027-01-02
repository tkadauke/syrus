# Plugins

This is the complete contributor reference for authoring Syrus plugins. The
short [operator and agent guide](../../../../config/syrus_docs/plugins.md)
documents supported runtime behavior without exposing implementation details.
For generated contracts, use the [host API reference](host-api.md) and the
[single-file plugin specification](plugin-spec.md). The latter is designed to
be pasted whole into an LLM context and records its generated size.

## Go to… providers

See the [navigation provider SDK](navigation.md) for the shared search and batch resolution contract, canonical keys, page metadata, and a runnable plugin fixture.

## Review extension contracts

Review plugins may register `reviewer_target_provider`,
`review_context_contributor`, `review_presentation_contributor`, and
`problem_provider` contributions. Reviewer targets are opaque core envelopes:
the provider owns authorization, availability, uniqueness, resolution, and the
safe display snapshot. Review-context contributors receive the pinned target,
provide a bounded restricted prompt plus a safe manifest, and return an opaque
post-verdict persistence receipt. Restricted text is enclosed in core's
untrusted-data prompt boundary. A contributor that supplies workflow tools must
also declare the existing workflow capability authorizing that tool set; core
does not advertise it when the current role and step lack that capability.
Presentation contributors declare component keys for provider-rule target
editors, Job/Workflow evidence, audit payloads, and settings summaries; their
copy lives in the plugin's English, German, and Latin i18n bundles and every
contribution declares an accessibility label key. Problem codes must use the
provider's namespace (for example `example.target_unavailable`). Disabled or
unhealthy plugins contribute no live providers, while stored safe snapshots
remain readable without plugin code.

Syrus plugins are Rails Engine gems that register extension point providers at
boot through `Syrus::PluginRegistry`. The registry currently supports:

- `agent_provider`
- `chat_provider`
- `mcp_tool_set`
- `input_source`
- `test_result_parser`
- `preview_provider`
- `admin_page`
- `repo_page_tab`
- `sidebar_page`
- `chat_mcp_tool_set`
- `source_control_provider`
- `artifact_renderer`
- `grader_failure_summarizer`
- `callbacks`
- `post_implementation_review_provider`
- `diff_review_annotation_provider`
- `workspace_tab`
- `retention_policy`
- `repository_content_provider`
- `repository_configuration`
- `review_gate`
- `execution_backend`
- `workspace_git_transport`
- `purge_contributor`
- `slug_type`
- `job_visibility_restriction`
- `repository_filter`
- `system_alert_provider`
- `sign_in_provider`

## Sign-in providers

Sign-in plugins implement `Syrus::Host::SignInProvider`. The host exposes
`/auth/:provider` and `/auth/:provider/callback`, creates and validates state,
nonce, and PKCE values, links the returned stable `(provider, subject)` to an
existing user, and starts the normal browser session. Providers return only a
verified `Syrus::Plugin::SignInProvider::Identity`; they must never create or
select users themselves. First-time linking is allowed only when the verified
email exactly matches an existing Syrus account. Subsequent sign-ins use the
stable subject even if the provider email changes.

## Question delivery channels

Question-channel plugins declare the provisional `question_delivery` family
capability `question_events`. Core broadcasts an immutable
`Syrus::Host::QuestionDeliveryContext` for every `asked`, `answered`,
`withdrawn`, and `timed_out` event. Providers create or update their platform
copy through an existing `platform_delivery` adapter; the family does not
duplicate outbound transport. An `answered` event with `active: false` tells
all other channels to close their copy, as do `withdrawn` and `timed_out`.

Submit inbound answers only through
`Syrus::Host::QuestionDelivery.answer(question_id:, job_id:, answers:,
answered_by:, source:)`. Pass the question and Job identifiers from the
delivered event and the authenticated Syrus user mapped from the platform
sender. Core verifies that user can see and write the Job; providers must not
accept a claimed Syrus user identity from inbound message content. The caller
also supplies a stable source identifying its channel. The method returns false
when authorization fails, the identifiers do not match, another channel already
answered, or the question is otherwise closed, preserving first-answer-wins
and resuming the workflow once.

```ruby
provides question_delivery: "Acme::QuestionChannel",
  provisional: %i[question_events]
```

The provider implements `key`, `display_name`, and
`question_events(context)`. There are intentionally no core providers; chat
platform plugins opt in independently.

## Workflow composition anchors

The workflow kernel hosts three qualified extension points. A plugin that
contributes a step must also register that step and its handler through
`workflow_kinds`.

- `workflow:judge` providers expose `.judges`, returning entries with
  `step_kind`, `order`, `trigger_kinds`, and a callable `rounds_for(job)`.
  Core pairs each enabled judge with the workflow's agent step and creates a
  review-first `Workflows::Loop`; plugins do not control `review_first`.
- `workflow:post_implementation` providers expose `.post_implementation`,
  returning entries with `step_kind`, `order`, and callable
  `enabled_for(job)`. These steps run once after judge and grade loops and
  before summary/PR publication.
- `workflow:post_pr` providers expose `.post_pr`, returning the same fields
  plus `fail_policy`. The policy must match the registered `Step::Kind`; use
  `:advance` for advisory work that must not fail the parent workflow.

Contributions are ordered by `order`, then plugin and step kind for a stable
tie break. The resulting loop and step nodes serialize into the existing
`chain_template`; no plugin-specific persistence is available or required.
Disabling a plugin is refused while a non-terminal workflow contains one of
its step kinds, including when that particular step has already finished.

`repository_filter` providers receive an accessible Repository relation and
the current user through `apply(scope:, user:)`. They may narrow
general-purpose repository discovery surfaces without changing direct access
or repository authorization.

The `work_policy` capability family hosts three related operational policy
contracts. `work_gate` receives an immutable `WorkContext` containing a
Workflow or WorkUnit and returns zero or more typed `Veto` values. A veto has a
stable reason, human message, details, and a `landing?` flag; no providers means
pass, any veto wins, and provider failures fail open while appearing in plugin
health. `system_alerts` contributes arrays of `SystemAlerts::Alert` values;
providers must keep messages redacted, use stable IDs and evidence-specific
dismissal keys, and avoid expensive unbounded queries. `repair_classifier`
receives a failed Run or Workflow plus failed Steps and returns the first
applicable provider-owned classification; no provider or no claim returns
`nil`. Core invokes all three through the family dispatcher. The legacy
`system_alert_provider`, `work_gate`, and `repair_classifier` registrations are
bridges for providers migrating to a `work_policy` family declaration.

## Ecosystem capability family

Language and toolchain plugins contribute through one `ecosystem` family
declaration. Providers implement only the capabilities they claim, receive one
of the typed repository, workspace, grader, or Job contexts, and are invoked by
core exclusively through the family dispatcher.

| Capability | Composition | Purpose | Tier |
|---|---|---|---|
| `detect_prepare` | collect | Detect a repository and return preparation plans, version files, and command-span labels. | stable |
| `grade_candidates` | collect | Propose complete grader configurations during onboarding. | stable |
| `grader_types` | keyed | Expand a named declarative grader type into concrete grade steps. | stable |
| `deploy_types` | keyed | Expand a `deploy:` block's `type:` into a `DeployPlan` (ordered commands, placement, timeout, credential handles, outputs). | provisional |
| `grader_diagnostics` | broadcast | Add structured detail after grader failures. | stable |
| `review_criteria` | collect | Add repository-specific adversarial and security review criteria. | stable |
| `prompt_context` | collect | Add bounded ecosystem context to workflow prompts. | stable |
| `autofix` | collect | Return applicable deterministic formatter or autofix commands. | stable |
| `dependency_audit` | collect | Return lockfile ownership and vulnerability-audit commands. | stable |
| `focused_tests` | first claim | Build focused, preparation, or isolated-test commands. | stable |
| `analyze_coverage` | first claim | Parse a supported coverage artifact. | stable |
| `affected_tests` | collect | Expand changed files with transitively affected tests. | provisional |
| `stall_diagnostics` | collect | Contribute environment that makes a stalled grader's processes dump their own stacks. | provisional |
| `parse_ci_log` | first claim | Parse provider-specific CI failure logs. | provisional |
| `review_file_patterns` | collect | Classify ecosystem-specific generated or noisy files. | provisional |
| `target_graph` | keyed | Import build-system projects, targets, and dependency edges. | provisional |

Stable means at least two bundled plugins implement the capability and the
generated contract kit covers it. `affected_tests` and `stall_diagnostics`
remain provisional because only Ruby implements them in-tree. `parse_ci_log`, `review_file_patterns`, and
`target_graph` have live core callers but no bundled implementation yet; fake
providers in the contract kit keep their contracts executable without freezing
an unproven external API.

A language plugin normally declares one provider and may split keyed grader or
graph implementations into additional providers:

```ruby
provides ecosystem: "AcmeLang::Ecosystem",
  implements: %i[detect_prepare grade_candidates review_criteria autofix],
  provisional: %i[affected_tests]
```

Each provider defines `key` and `display_name`, then implements the declared
capability methods with one typed context argument. Use the generated
[`ecosystem` family reference](families/ecosystem.md) for exact context, return,
decline, and absent-result contracts, and run `it_behaves_like "a valid ecosystem provider"`
from `syrus/plugin/test_kit`.

External plugins that used a removed point must migrate the manifest and method
together. For example, replace:

```ruby
provides prepare_detector: "AcmeLang::PrepareDetector"
```

with:

```ruby
provides ecosystem: "AcmeLang::Ecosystem", implements: %i[detect_prepare]
```

and replace `PrepareDetector.detect?(repo_path)` / `prepare_commands(repo_path)`
with `AcmeLang::Ecosystem.detect_prepare(repo_context)`, returning
`Syrus::Host::EcosystemPreparePlan` values. Registering any former Ecosystem
extension point is now a plugin-health error; there is no compatibility bridge.

## Toolkit family

Agent-facing tool discovery, permission declarations, workflow run context, and
credential probing belong to the `toolkit` facet. Bundled plugins use the
manifest helper so their provider has a stable name and resolves plugin
constants lazily across reloads.

Replace separate declarations such as:

```ruby
provides mcp_tool_set: "Acme::WorkflowTools",
         chat_mcp_tool_set: "Acme::ChatTools",
         permission_provider: "Acme::Permissions"
```

with:

```ruby
toolkit workflow_tools: "Acme::WorkflowTools",
        chat_tools: "Acme::ChatTools",
        permissions: "Acme::Permissions"
```

Credential integrations declare `credential_probes:` and
`secret_extractors:` on the same helper instead of installing callbacks on
`CredentialProbe`. See the generated [`toolkit` family reference](families/toolkit.md)
for contexts, return shapes, and decline values. `run_context` is provisional
because it currently has one bundled implementation; the other capabilities
are stable and have multiple independent bundled providers.

## Surface family

Pages, repository and workspace tabs, UI slots, artifact renderers, preview
viewers, and filter registrations belong to the `surface` facet. The Ruby
manifest declaration is catalog-visible data; React components continue to
register at runtime through `pluginContributionRegistry` and external bundle
entry points. Catalog reads therefore never load a plugin's application code.

Replace legacy registrations with the manifest helper:

```ruby
surface sidebar_pages: "Acme::SidebarPages",
        repo_page_tabs: "Acme::RepoPageTabs",
        ui_slots: "Acme::UiSlots",
        filter_subjects: {
          acme_record: { model: "Acme::Record", chips: "Acme::Filters::CHIPS" }
        },
        filter_chips: {
          job: { "acme_state" => "Acme::Filters::JobState" }
        }
```

Referenced constants are strings and resolve only for enabled contributions.
Keep the matching frontend contribution in `frontend` and register its
component key with `registerPluginContribution`; this migration does not change
component keys, lazy loaders, locale loading, or error boundaries. See the
generated [`surface` family reference](families/surface.md) for exact contracts.

## Per-origin Job visibility

A plugin whose Jobs contain data for only a subset of repository members can
contribute a `job_visibility_restrictions` capability through the Policy family. Repository membership remains the
outer access boundary; this provider narrows only Jobs whose `origin` matches
its `origin_key`.

```ruby
class PrivateTasks::JobVisibility
  include Syrus::Plugin::JobVisibilityRestriction

  def self.origin_key = "private_tasks"

  def self.visible_origin_ids(user:)
    PrivateTasks::Task.where(owner_user_id: user.id).select(:id)
  end
end

# In the plugin's manifest definition:
policy job_visibility_restrictions: "PrivateTasks::JobVisibility"
```

`visible_origin_ids` may return an array or a one-column relation. Core applies
it through `Job.visible_to(user)`, which is the mandatory scope for every
user-facing Job list, search, count, detail lookup, serializer, and related
Workflow/Run lookup. Origins with no registered restriction retain their
existing repository visibility. Only one provider may restrict an origin;
duplicate providers fail closed with an error. Global admins bypass origin
restrictions, matching their existing cross-instance access.

The owning plugin may use a direct origin-scoped relation for lifecycle work
that is not serving a user, such as `Job.where(origin: origin_key)`. Its own UI,
API, MCP, and search queries are user-facing and must start from
`Job.visible_to(user)` like core queries. Disabling or uninstalling the plugin
removes its restriction along with its provider, so a plugin that stores
sensitive Job output must clean up or otherwise retain protection for those
records as part of its disable lifecycle.

Plugins may also declare credential type names for discovery by a
credential-management plugin. This is not an extension point with executable
callbacks. A declaration is only a stable type name, plus optional safe display
text:

```ruby
syrus_plugin "k8s_cluster" do
  credential_type_names "k8s_cluster.kubeconfig"
  credential_types [
    {
      name: "k8s_cluster.service_account",
      label: "Kubernetes service account",
      description: "Credentials used by Kubernetes tools."
    }
  ]
end
```

Credential type names must be lowercase dot-separated strings namespaced with
the declaring plugin name, such as `k8s_cluster.kubeconfig`. Disabled or
unhealthy plugins do not contribute credential types. Core does not let
plugins define credential storage, encryption, payload parsing, authorization,
broker materialization, redaction, or arbitrary credential callbacks; those
remain the responsibility of the credential-management plugin.

Operators can inspect the registered plugins from **Admin → Plugins**
(`/admin/plugins`). The index page is the scan-and-filter inventory: each card
shows the plugin's name, version, enabled state, category, short description,
dependency summary, and usage blockers; the plugin's name links to its
canonical detail page. Disableable installed
plugins can be enabled or disabled live from either the index card or the
canonical detail page (`/admin/plugins/:name`) — both share the same
enable/disable control, disable-blocked tooltip, and cascade-confirmation UI.
Experimental bundled plugins are visible in the same inventory and carry an
`Experimental` badge. They are available in the Syrus build, but a self-hosted
instance must enable beta mode before any experimental plugin can be enabled.
If a disabled experimental plugin is blocked by that instance setting, the
Admin Plugins control shows an **Enable beta mode** action instead of the
normal enable action. Beta mode does not enable any plugin by itself; it only
allows admins to explicitly enable beta or experimental capabilities. The
shared server-side enable path enforces the same rule for API callers and
blocks the whole request when a dependency cascade would enable an experimental
plugin.

Fresh installs also leave Build Cache, Design Docs, Spending Insights, and
Team Directory disabled until an admin opts in. Credential Store and Git
History are experimental as well as default-disabled, so beta mode must be
enabled before either can be turned on. Registry synchronization updates this
declared policy without overwriting an existing instance's `PluginRecord#enabled`
choices.
From the index, successful enablement navigates to the detail page so the
operator lands on the surfaces, docs, and metadata for the plugin they just
turned on; disabling reloads in place. From the detail page, both enabling and
disabling reload in place. New requests and sidecars use the latest
`PluginRecord` state through `PluginRegistry.providers_for`.

The page filters plugins with the same chip-based `FilterBar` query builder
used on `/admin/queue` and `/admin/users` (no smart-folder saved-filter nav).
The `admin_plugins` subject exposes `enabled`, `author`, `extension_point`,
`experimental`, `category`, and `search` chips. `enabled` filters enabled vs.
disabled plugins. `experimental` filters experimental vs. stable plugins but
is not applied by default. `author` is a free-text column filter.
`extension_point` filters against the extension point names a plugin registers in `provides:`. A
`category` chip (`Filters::Chips::AdminPlugins::Category`, bucket `enum`,
values from `Syrus::Plugin::Category::ENTRIES`) filters by the taxonomy key;
its `is`/`is_not`/`is_one_of`/`is_none_of`/`is_set`/`is_unset` operators (from
the shared `Filters::Chips::EnumColumn` base) also make "uncategorized
plugins" (`is_unset`) directly filterable. A `search` chip
(`Filters::Chips::AdminPlugins::Search`, bucket `string`, `contains` only)
replaces the old plain-text search box and filters by name, display name,
description, and category — it delegates to `PluginRecord.search`, so it keeps
running as a real MySQL `FULLTEXT` `MATCH ... AGAINST` query in production,
with SQLite (dev/test) falling back to a `LIKE` scan. This is still a plain
per-table full text search, not the SQLite FTS5 `SearchRecord` search engine
used for Jobs/Epics/chat/operational logs. Chips combine with AND semantics.
The filter tree is base64url-encoded into the `q` query param on
`GET /api/v1/app/admin/plugins`, which also returns `filter` (the active tree)
and `controls.filter_schema` (the chip definitions) for the `FilterBar`
component, exactly like `Admin::Queue::Payload`/`Admin::Users::Payload`.
The bearer-token `GET /api/v1/admin/plugins` API is unchanged: it keeps its
original plain-text `q=<text>` full-text search (via `Admin::PluginsPayload`'s
legacy `query:` argument), independent of the chip filter framework, so
existing external tooling built against it keeps working.

### SmartFolder-backed plugin filters

A plugin that adds predefined folders to a FilterBar surface registers the
filter subject and the folder subject while enabled. Folder definitions use
stable, namespaced keys and ordinary filter ASTs:

```ruby
Filters.register_subject(name: :my_records, model: MyPlugin::Record, chips: CHIPS)
SmartFolder.register_subject!(
  :my_records,
  builtins: [
    { key: "my_plugin_pending", name: "Pending", visibility: :always,
      filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "pending" } ] } }
  ],
  effective_filter_contract: :smart_folder_resolution,
  path: ->(**query) { "/my_records?#{query.to_query}" }
)
```

The endpoint resolves the selected folder with
`Filters::SmartFolderResolution` and uses its `filter` both for the returned
`filter` payload and for the applied relation. A built-in is exposed as one
editable `smart_folder_preset` chip; an explicit `q=`, including an encoded
empty tree, replaces it completely. The required
`effective_filter_contract` registration and its inventory spec prevent new
SmartFolder subjects from silently implementing different precedence.
FilterBar surfaces without SmartFolders register only their Filters subject
and do not opt into this contract. On the frontend, render the returned tree
with `SmartFolderFilterBar` so editing retains navigation state while clearing
the final preset sends an explicit empty `q=`.

`GET /api/v1/app/admin/plugins/:name` returns one canonical plugin detail
payload by manifest name. It reuses the same manifest serialization as the
index, then adds heavier detail-only fields:

- `docs`: Markdown files from `plugins/<name>/docs/syrus_docs/*.md`, including
  path, title, and body. The index never loads doc bodies.
- `metrics`: metric declarations retained from the plugin manifest DSL, with
  name, type, tags, comment, and `available` (true when the metric is currently
  live in `Syrus::Metrics`, false when it is declared but absent because the
  plugin is disabled or unhealthy).
- `links`: plugin-provided operator destinations declared by the manifest.

The React detail page renders overview/status/recommendation, the same
enable/disable control the index card uses (disable-blocked tooltip, usage
blockers, and cascade confirmation included), a right-rail metadata summary,
config schema/current values from the existing plugin config payload,
extension points, declared routes, plugin-owned docs, declared metrics, and
enabled plugin links. Empty docs/metrics/routes/config sections render
explicit empty states; docs remain owned by the plugin and are not copied
into core docs.

Plugins can declare operator links/surfaces with the manifest DSL:

```ruby
syrus_plugin "terminal" do
  link "Open Terminal", "/terminal",
       description: "Open the top-level Terminal workspace browser."
end
```

The stored shape is deliberately conservative:

```json
{
  "label": "Open Terminal",
  "href": "/terminal",
  "description": "Open the top-level Terminal workspace browser.",
  "kind": "surface",
  "enabled_only": true
}
```

`enabled_only` defaults to true, so links to disabled plugin surfaces are hidden
until the plugin is enabled. Set `enabled_only: false` only for destinations
that are meaningful while the plugin is off.

Installation and enablement are deliberately separate. Installed plugin gems are
loaded at boot, so their Ruby code, controllers, frontend modules, and i18n
files are available after deploy/restart. Runtime enablement only decides
whether extension points are visible or usable. Disabling a plugin hides admin
pages and removes providers/tools from registry lookups, but it does not unload
compiled JavaScript or locale strings.

Availability is reported per extension point. Agent and chat providers run the
provider class's `.available?` check. Input sources show how many repository
`InputSource` records use that source class. Source-control providers identify
which installed plugin owns branch, PR, and merge operations for a repository;
they are separate from input sources because polling and PR operations are not
the same capability. MCP tool sets are listed as registered because their
runtime availability depends on the repository context that invokes the sidecar.
Test result parsers and coverage analyzers are listed as registered parser
classes.

## What a disabled plugin costs

A disabled plugin's code is **not eager loaded**. Its `app/` directories stay on
the autoload path -- a Rails engine required through the Gemfile always does --
so Zeitwerk resolves its constants on first reference and enabling needs no
restart. What goes away is the cost of loading code for features nobody can
reach: on a typical instance that is roughly a quarter of all plugin code.

Ruby cannot unload a constant tree, so "unload on disable" is not available at
all; "never load it" is, and this is that. The lookup fails open -- if
`plugin_records` cannot be read, everything is eager loaded as before.

### The three states a plugin can be in

| State | `while_enabled` effects | `always` effects | Code eager loaded |
|---|---|---|---|
| Enabled | yes | yes | yes |
| Disabled, enabled here before | no | yes | no |
| Never enabled here | no | no | no |

`always` effects exist so disabling a plugin does not orphan the rows it wrote
-- a deleted repository still has to take them with it. A plugin that was never
enabled on this instance wrote none, so running its cleanup would only load its
models for nothing. `plugin_records.ever_enabled` is stamped by the model
whenever a record is saved enabled, so every path that turns a plugin on
records it, and it is never cleared: it is a fact about the instance's history.

Existing records were backfilled to `true` rather than to their current
`enabled` value. We cannot tell whether a plugin that is off today was once on
and left rows behind, and an orphaned row costs more than one cleanup effect
installed for nothing.

**Plugin migrations run regardless of enabled state**, at deploy time, like
every other migration. Enabling a plugin finds its tables ready. Running
migrations from a runtime toggle would mean choosing which of several processes
runs them while the others serve traffic against a changing schema, with no
rollout gate -- the deploy path exists precisely to avoid that.

Declare `roles %w[web worker preview sidecar]` only for genuinely
process-specific plugins; omission means all roles. Invalid names are rejected,
and an unlisted process records a skipped-role health reason. Language,
framework, prepare, and preview providers must remain available to `preview`.
Installing, replacing, removing, or changing roles requires **Apply changes**,
which drains long-lived processes and lets the supervisor restart containers
through pre-boot sync. It does not hot-unload plugin code or run a second
migration mechanism.

## Telling an admin a plugin exists

The three states above all assume somebody already knows the plugin is there.
A plugin nobody has ever enabled is exactly the one that needs to introduce
itself, so there is a fourth thing a manifest can declare, evaluated whatever
the plugin's state:

```ruby
suggests_enabling "Python repositories get uv/Poetry/pip prepare detection, " \
                  "pytest grader detail, ruff/black autofix, and dependency scanning." do |signals|
  signals.repositories_detecting("python")
end
```

The block receives `Syrus::PluginSignals` and returns **evidence** -- a count,
a list of repository slugs -- or anything falsy for "no". Evidence is the
point: "3 of your repositories are Python" is actionable, "you might like this"
is noise, and a suggestion with nothing behind it does not render. Enabled
plugins are never recommended, however loud the signal; the admin has already
answered the question.

### The placement rule that keeps this cheap

A recommendation may only reach code under the plugin's **`lib/`**, which the
gem requires at load time regardless of enabled state. It may **not** touch the
plugin's `app/` tree, which Zeitwerk manages and which is deliberately not
eager loaded while the plugin is disabled. A suggestion that woke the plugin up
to ask whether it should be woken up would defeat its own purpose.

This is why the language plugins' detectors already live in `lib/` -- the
existing `detect_prepare` capability classes are reused as-is, so the language
suggestions cost nothing beyond a closure.

### The signals available

| Signal | Answers |
|---|---|
| `repositories_detecting(name)` | Repositories whose file layout matched that plugin |
| `worker_hostnames` | Distinct worker hosts seen in the last 30 days |
| `database_adapters` | Every configured adapter, across all four databases |
| `agent_spend_usd` / `completed_runs` | Recent agent activity |
| `repository_count` | Active repositories |
| `syrus_repositories` | Active repositories that are `tkadauke/syrus` or track it as their upstream |

`repositories_detecting` is fed by `Steps::Prepare`, which runs the detectors
against every fresh clone anyway and stamps the widened result -- installed
plugins, not just enabled ones -- on `repositories.plugin_signals`. That makes
it a lagging indicator: a repository Syrus has never run on has no observation,
and produces no suggestion. Silence rather than a guess is the right failure
direction for a nudge.

Signals fail open. An unreadable table yields an empty answer, an empty answer
suppresses the suggestion, and one plugin's raising block costs only its own
recommendation.

## Where a plugin's documentation lives

A plugin's own full documentation lives in the plugin, at
`plugins/<name>/docs/syrus_docs/*.md`, so deleting the plugin directory removes
its docs with it. Core docs may still *mention* a bundled plugin -- this file
describes the whole model, and cross-references are fine -- but a doc whose
entire subject is one plugin does not belong in `config/syrus_docs/`.
`spec/architecture/plugin_docs_live_in_plugins_spec.rb` enforces both halves.

`search_syrus_docs` assembles its corpus from three places:

* core's `config/syrus_docs/*.md`, always;
* the docs of every **enabled** plugin;
* for a plugin that is installed but **disabled**, a single teaser section so an
  agent searching for a capability learns it exists and is one toggle away,
  instead of being told there is no such thing.

The teaser is generated from the manifest's `long_description` (falling back to
`description`) -- the same copy the admin Plugins page renders -- rather than a
separate file, so there is nothing to drift. It leads with the fact that the
plugin is disabled and how to enable it, because a long description would
otherwise push that past the section truncation. Naming the plugin in the query
boosts its teaser, since one teaser otherwise competes with dozens of core
files. A plugin that cannot be disabled never produces one.

## Plugin categories (`category`)

A manifest's `category:` kwarg must resolve to a key from
`Syrus::Plugin::Category` (`lib/syrus/plugin/category.rb`) — the same small
registry-of-record pattern `Workflow::TriggerKind`/`Step::Kind` use, applied
to plugin categories instead of scattering ad hoc strings across engine
initializers. `Syrus::PluginRegistry.register` validates `category:` (when
present) against this list and raises `RegistrationError` for anything else;
a blank/absent category is still allowed, the same as a blank `author`.

| Key | Label | Bundled plugins |
|---|---|---|
| `language` | Language & framework intelligence | `ruby`, `javascript`, `java`, `kotlin`, `python`, `go`, `syrus-rails`, `django` |
| `agent_provider` | Agent provider | `agy_agent`, `claude_agent`, `codex_agent`, `muse_agent` |
| `agent_capability` | Agent capability | `browser`, `mockups`, `theming_tools`, `whiteboard`, `agent_memory`, `credential_store` |
| `input_source` | Input source | `github_source`, `linear_source` |
| `platform_delivery` | Platform delivery | `discord` |
| `connectivity` | Connectivity | `tailscale` |
| `observability` | Observability | `admin_mysql`, `agent_activity`, `agent_insights`, `git_history`, `spending_insights`, `test_insights`, `throughput`, `worker_timeline` |
| `collaboration` | Collaboration | `design_docs`, `global_search`, `team_directory` |
| `tooling` | Tooling | `build_cache`, `container_execution`, `mysql_db_browser`, `syrus_dev`, `terminal` |

A category answers **what the plugin is for**, never which extension point it
registers. `mcp_tool_set` was both a category and an extension point, which put
the memory store in a bucket named after a mechanism it only incidentally uses;
`agent_capability` is the question an operator scanning the list is actually
asking. `collaboration` was split out of `tooling`, which had become a grab bag
holding a build accelerator, a people directory, search, and dev diagnostics.

```ruby
syrus_plugin "my-plugin" do
  category "language"
  provides ecosystem: "MyPlugin::Ecosystem", implements: %i[detect_prepare]
end
```

`Syrus::Plugin::Category.values` lists every valid key; `.label_for(key)`
returns the human-readable label. `Admin::PluginsPayload` emits both the raw
`category` key and a derived `category_label` in the Admin → Plugins JSON
payload, so the frontend never has to humanize the machine key itself.
`spec/plugins/plugin_categories_spec.rb` statically scans every bundled
plugin's `syrus_plugin` declaration and fails if a plugin ships with no category,
or an unrecognized one — a newly added plugin can't merge without picking a
category from this table.

## Plugin icons (`icon_url`)

A manifest can set `icon_url:` to the path of a static SVG asset, e.g.:

```ruby
syrus_plugin "claude_agent" do
  icon_url "/plugin-icons/claude_agent.svg"
  provides agent_provider: "AgentProviders::Claude"
end
```

`Admin::PluginsPayload` always emits a non-null `icon_url` in the Admin →
Plugins JSON payload: the manifest's own value when set, otherwise
`/plugin-icons/spqr_eagle.svg` — an SPQR-style Roman legionary standard, the
same fallback the frontend's plugin icon lookup (`app/frontend/lib/pluginIcon.ts`)
falls back to for any plugin name it doesn't recognize. A plugin with no
natural brand mark (internal tooling, a connectivity daemon, etc.) is expected
to leave `icon_url` unset rather than invent one.

Icons are committed static SVGs under `public/plugin-icons/`: one small
lookup, plain `<img>` rendering, no bespoke component per icon, no runtime
fetching or generation. They render at
Admin → Plugins, in the agent/chat provider selectors, and next to a
Workflow's detected-plugins list.

Format is SVG only — plugin icons only ever render small and inline, so a
single normalized vector file per plugin is sufficient and stays crisp at any
size; there is no multi-size raster set to generate or maintain.

Source real marks rather than fetching them at runtime, to avoid a licensing,
availability, or CDN-uptime dependency on some third party at request time.
Bundled plugins use [Simple Icons](https://simpleicons.org) (CC0-licensed,
already vector) for `ruby`, `syrus-rails`, `javascript`, `python`, `django`,
`go`, `github_source`, `discord`, and `linear_source`, and each provider's own
official mark where one is reasonably available under a CC0/Simple-Icons-style
license for `claude_agent`. Plugins without a suitable sourced mark (including
`codex_agent` and `muse_agent`, since no suitable mark is currently published
through Simple Icons) fall back to the SPQR eagle like any other unset
`icon_url`.

`bin/process-plugin-icon SOURCE OUTPUT [--padding=FRACTION]` is an author-time
tool (uses the already-present `image_processing`/`ruby-vips` gems) that
normalizes a newly sourced icon's viewBox and padding so it sits consistently
next to the rest of the set, and rasterizes a raster-only source into an
embedded normalized SVG as a fallback. It is run by hand when adding or
updating an icon; it is never invoked by a workflow agent and has no presence
in the worker Docker image, the same way `public/icon.png` is a checked-in
static asset rather than something generated at runtime.

## Plugin dependencies (`depends_on`)

A plugin manifest can declare `depends_on: ["other_plugin_name"]` — an array of
other plugin names it needs to function:

```ruby
Syrus::PluginRegistry.register(
  default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
  name: "syrus-rails", version: "1.0.0",
  depends_on: [ "ruby" ],
  provides: { preview_provider: SyrusRails::PreviewProvider }
)
```

This is a real relationship, not just an illustrative example: the bundled
`syrus_rails` gem (`plugins/rails`, registered manifest name `"syrus-rails"`)
declares `depends_on: [ "ruby" ]` because its Rails-specific tooling assumes
the Ruby-generic RSpec/SimpleCov/Gemfile support the `ruby` plugin provides.
Enabling `syrus-rails` cascades to enable `ruby`; disabling `ruby` while
`syrus-rails` is enabled surfaces the confirmation/cascade-disable path
described below.

### Declaration strengths

| Declaration | Meaning |
|---|---|
| `depends_on: ["x"]` | Hard. The plugin cannot function without `x` installed and enabled. |
| `optionally_depends_on: ["y"]` | Soft. Behavior is richer when `y` is enabled, but the plugin works without it. This is the declaration form of the `defined?(Y) && Y.enabled?` guard pattern core uses for `DesignDocs`. |
| `conflicts_with: ["z"]` | Mutually exclusive. For extension points that expect a single provider — two competing memory stores, say. |

Only `depends_on` and `conflicts_with` can make a plugin unhealthy;
`optionally_depends_on` is documentation plus admin metadata.

The distinction is load-bearing for `bin/plugin-boundary-audit`: removing a
plugin also removes its hard dependents, but an *optional* dependent stays and
must keep passing without the thing it optionally uses. (The audit read the two
as one for a while, because `optionally_depends_on` ends in `depends_on` --
`spec/architecture/plugin_source_boundary_audit_spec.rb` now pins them apart.)

### Plugin health

Dependency problems resolve into a **health state**, never an exception. A
misconfigured plugin must not stop Syrus from booting — the operator has to be
able to start the instance and fix it from inside.

| State | Meaning | Effect |
|---|---|---|
| `ok` | Dependencies satisfied | Normal |
| `degraded` | Enabled, but a hard dependency is missing or disabled, or an enabled plugin conflicts with it | **Providers are withheld** — `providers_for` skips it. Data, admin row, and settings survive. |
| `cycle` | Participates in a dependency cycle | Providers withheld for every member |

Withholding providers rather than raising is the point: a broken plugin becomes
inert instead of fatal, and nothing else in the instance is affected.

Health is computed by `Syrus::PluginHealth` and recomputed on every
`providers_for` call, so enabling the missing dependency fixes the degraded
plugin immediately with no restart. `Syrus::PluginRegistry.health` returns the
statuses; each plugin's state and the specific unmet dependency appear on the
Admin → Plugins page under `health`.

Boot calls `Syrus::PluginRegistry.report_health!` from the same
`Rails.application.config.after_initialize` block that calls
`fire_boot_callbacks!` — plugin engine initializer order isn't guaranteed, so a
dependency may register after the plugin that depends on it, and the check has
to wait until every engine has had a chance to register. Every unhealthy plugin
is logged with its reasons; nothing raises.

Cycles are reported across the whole installed set rather than only the enabled
one, because a cycle is a packaging defect that stays true regardless of which
plugins an operator happens to have switched on. `bin/check-plugin-boundaries`
fails the build on one.

This declaration drives two behaviors in Admin → Plugins:

- **Enabling** a plugin cascades to enable every plugin in its `depends_on`
  chain, transitively, silently. There is no confirmation step, since enabling
  is additive and safe.
- **Disabling** a plugin checks whether any other currently-enabled plugin
  depends on it, transitively. If so, the API responds with
  `{ requires_confirmation: true, plugin_name:, dependents: [...] }` instead of
  disabling anything; the frontend shows the dependent plugin names and asks
  the operator to confirm. Retrying the request with `confirm_cascade: true`
  disables the target plugin and every one of those dependents together, in a
  single transaction. This is independent of `Admin::PluginDisableGuard`'s
  existing hard blockers (configured users/repositories/chats/input
  sources/etc., which still return a `409 plugin_in_use` and block the
  disable outright) — a plugin can be blocked by usage, have dependents, both,
  or neither.

`Admin::PluginDependencyGraph` computes both the transitive dependency and
dependent sets from the registered manifests and is cycle-safe. The API
payload for each plugin includes its declared `depends_on` array and a derived
`dependents` array (every plugin — enabled or not — that transitively depends
on it), so the relationship is visible on the Admin → Plugins page even before
an operator tries to disable anything.

The cheap source-boundary audit runs as its own grader (`plugin-boundaries`,
required in the review/landing/ci phases) and as a spec:

```bash
bin/check-plugin-boundaries
bundle exec rspec spec/architecture/plugin_source_boundary_audit_spec.rb
```

It verifies that bundled `depends_on` names resolve to installed bundled
plugins, that the dependency graph is acyclic, that core code only reaches
plugins through explicit extension boundaries or documented legacy exceptions,
and that plugin-to-plugin source references follow a declared dependency edge
directly or transitively.

A plugin may also declare `config/plugin_ownership.yml`. The manifest records
its configuration keys, step kinds, target types, routes, tables, problem
codes, tools, frontend contributions, documentation, and owned vocabulary.
Plugin-owned data stored on a shared table uses `inline_fields`. Each table may
declare `drop_columns` and, when entire rows belong to the plugin,
`delete_rows_where_present`. The latter accepts a column name and deletes rows
where that column is non-null before any declared columns or plugin tables are
dropped. Purge ignores shared-table data unless the manifest opts into these
operations explicitly.
`compatibility_quarantine` is a per-core-file baseline of occurrences of that
vocabulary. New files, increased counts, and decreases after extraction are
reported as trends in shadow mode. They do not affect
`bin/check-plugin-boundaries`' exit status, and developers do not need to edit
the baseline to make CI green. Raw case-insensitive string counts are useful
inventory, but are not reliable proof of a boundary: copy, documentation,
compatibility rendering, and diagnostics can produce false positives, while a
neutral rename can hide a reimplementation.

All ownership signals introduced with this manifest remain nonblocking until
an operator explicitly decides otherwise, including future AST identifiers,
import edges, registry provenance, disablement, and physical-subtraction
signals. A future enforcement trial can opt in locally with
`PLUGIN_OWNERSHIP_ENFORCE=1 bin/check-plugin-boundaries`; this mode is disabled
by default and is not configured in required graders.

The audit reads git-tracked source only. Untracked and gitignored files are
skipped, because the working tree can contain build output — Vite entry bundles
under `app/assets/builds/` are gitignored but present after any frontend build,
and their minified contents match short plugin names well enough to report a
violation that does not exist in the source. When no git index is available (the
`git archive` copy the physical-removal script builds), everything is scanned
instead.

The stronger subtraction check is manual for now:

```bash
bin/plugin-boundary-audit ruby
bin/plugin-boundary-audit ruby --command "bundle exec rspec spec/models/job_spec.rb"
```

For a plugin with an ownership manifest, the command reports two independent
results: the nonblocking vocabulary inventory shows changes from the recorded
baseline, while physical removal tests whether core remains bootable after the
plugin and its dependent plugins are removed. The inventory cannot prove that
core did or did not reimplement plugin behavior. Its optional
`--enforce-ownership` mode is reserved for a later explicit operator decision
and is disabled by default; the pre-existing physical-removal command still
fails when its requested smoke/test command fails.

Two things make it usable in practice. The temporary copy has no
`config/master.key` (it is gitignored, so `git archive` does not carry it), so
export `RAILS_MASTER_KEY` before running — the parent environment is inherited
by the command, which keeps the key out of the printed command line. And the
default command bundles into the temporary copy's *own* `vendor/bundle`, a
full fresh install per plugin; pointing `BUNDLE_PATH` at the real checkout's
bundle takes a run from minutes to seconds:

```bash
# The command runs with the temporary copy as its working directory, so point
# BUNDLE_PATH at the real checkout through an env var the child inherits.
cat > /tmp/boundary-boot.sh <<'SH'
set -euo pipefail
export BUNDLE_PATH="$SYRUS_REPO/vendor/bundle"
export BUNDLE_APP_CONFIG="$PWD/.bundle"
bundle check >/dev/null 2>&1 || bundle install --jobs 4 --quiet
bundle exec rails runner "Rails.application.eager_load!; puts :boot_ok"
SH

SYRUS_REPO="$PWD" \
  RAILS_MASTER_KEY="$(cat config/master.key)" \
  PLUGIN_BOUNDARY_AUDIT_COMMAND="bash /tmp/boundary-boot.sh" \
  bin/plugin-boundary-audit agent_memory
```

`Rails.application.eager_load!` is worth adding to the boot command: a plain
`rails runner` in development lazily autoloads, so a core file referencing a
removed plugin constant would not be touched.

To run the suite in the copy instead, prepare its database first
(`rails db:test:prepare`) and then invoke `bundle exec rspec`. Do not pipe the
command's output through `tail`: the pipeline's exit status is `tail`'s, and the
audit will report PASS over a failing suite.

**The core suite is expected to stay green in the copy.** Core specs must not
enumerate plugin-provided things — tool names, smart-folder counts, search
types, migration paths. Subtract plugin contributions and assert core's own
set (see `sidecar_registry_tool_names` in `spec/services/mcp_tool_registry_spec.rb`),
or move the example into the plugin that owns it. Specs that genuinely need a
git working tree are tagged `:requires_git_checkout` and skip in the copy.

Given a selected plugin, the script removes that plugin plus every transitive
dependent from a temporary `git archive` copy outside the real checkout. It
also removes their one-line `Gemfile` path entries, runs the configured command
in the temporary copy, and prints the removed plugins, kept plugins, command,
and failure evidence. This intentionally models source-tree/bundle absence,
not `PluginRecord` runtime disablement. The default command is only a boot
smoke; set `PLUGIN_BOUNDARY_AUDIT_COMMAND` or pass `--command` for a fuller
suite. Removed plugin-specific specs are naturally absent because the plugin
directories are physically deleted from the temporary copy.

Limitations: the script uses committed `HEAD` via `git archive`, so commit
local edits before relying on it for a final answer; it does not edit lockfile
contents directly, leaving Bundler to reconcile the temporary copy during the
smoke command. A small set of legacy frontend imports is currently documented
in `Admin::PluginSourceBoundaryAudit::LEGACY_FRONTEND_IMPORT_EXCEPTIONS`; the
manual physical-removal check is expected to expose those remaining gaps until
they move behind plugin-discovery boundaries.

## `:preview_provider`

Preview providers tell Syrus how to start, seed, and health-check a preview
application for a repository. The provider is selected at runtime by
`Syrus::PreviewProviderResolver.for(repo_path)`, which calls `detect?` on each
registered provider in order and returns the first match.

A repository's explicit `.syrus.yml preview:` section takes precedence over
plugin auto-detection. Providers should supply safe framework defaults; repos
with production-specific guardrails should declare them in `.syrus.yml`.

Include `Syrus::Plugin::PreviewProvider` and implement the interface methods:

| Method | Signature | Description |
|---|---|---|
| `detect?` | `(repo_path) → bool` | True if this provider handles the repo |
| `start_command` | `(port:) → String` | Shell command to start the server |
| `setup_commands` | `() → Array<String>` | Commands to prepare the fresh preview checkout before seed/start |
| `seed_command` | `() → String \| nil` | Command to seed the database (nil = skip) |
| `health_check_path` | `() → String` | URL path polled to determine readiness |
| `health_check_timeout_seconds` | `() → Integer \| nil` | Seconds workflow `start_preview` waits for readiness (`nil` = default 60s) |
| `log_paths` | `() → Array<String>` | Log paths (relative to repo root) to tail |
| `env` | `() → Hash<String, String>` | Environment variables to set for setup, seed, and server commands |
| `unset_env` | `() → Array<String>` | Inherited environment variables to remove for setup, seed, and server commands |

Register an instance using the direct form:

```ruby
Syrus::PluginRegistry.register_direct(:preview_provider, MyPlugin::PreviewProvider.new)
```

Or via a gem manifest:

```ruby
Syrus::PluginRegistry.register(
  default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
  name: "my-plugin", version: "1.0.0",
  provides: { preview_provider: MyPlugin::PreviewProvider }
)
```

Select a provider programmatically:

```ruby
provider = Syrus::PreviewProviderResolver.for(repo_path)
# => SyrusRails::PreviewProvider instance, or nil if nothing matches
```

The Rails provider supports SQLite development databases without additional
configuration. For `adapter: postgresql`, the preview runtime must be given a
deployment-only `SYRUS_RAILS_PREVIEW_POSTGRES_URL` whose user can create and
drop databases. The provider derives an isolated database name per preview,
checks server readiness, runs `db:create db:migrate db:seed`, and drops the
database when an agent preview stops. The credential is passed only through
the child-process environment and database URLs are redacted from diagnostics.
An explicit repository or nested-project `.syrus.yml preview:` block continues
to take precedence over provider auto-detection.

## `:runtime_session_provider`

Runtime session providers back DOC-17's Interactive Runtime Sessions for
Coding Mode: a live process, app, device, emulator, or service stack attached
to a Coding Mode workspace (a browser dev server, an iOS Simulator build, a
CLI/TUI process, and so on). Core owns the `RuntimeSession` record —
lifecycle state, ownership, capabilities, artifacts — while a plugin per
platform supplies the execution.

The `browser` plugin's `SyrusBrowser::RuntimeSessionProvider` is the first
visual provider : a headless-Chromium session driving the repo's own
dev server, via the same `PreviewProcessLauncher` (`app/services/`) the
`start_preview` MCP tool uses — one dev-server start/health-check
implementation, keyed by an arbitrary caller-supplied identifier in
`Mcp::Tools::AgentPreviewRegistry` (a workflow Run id for `start_preview`, a
`RuntimeSession`'s `workspace_ref` here), not two independently-drifting
copies. The `runtime_terminal` plugin contributes the `cli_tui` provider by
composing the existing `terminal` plugin instead of reimplementing PTY
spawning, scrollback inspection, or input delivery. This section documents the interface
contributors implement.

`provider_key`, `display_name`, `detect`, and `capabilities` are class
methods, so a provider can be selected for a repository/config before any
session exists. The remaining lifecycle methods are instance methods, called
on a provider instance scoped to one running session. Include
`Syrus::Plugin::RuntimeSessionProvider` and implement:

| Method | Signature | Description |
|---|---|---|
| `self.provider_key` | `() → String` | Unique stable identifier (e.g. `"browser"`) |
| `self.display_name` | `() → String` | Shown in the Coding Mode runtime panel |
| `self.detect` | `(repository, config) → truthy/falsy` | Whether this provider applies |
| `self.capabilities` | `(repository, config) → RuntimeCapability Hash` | stream/input/inspect/build/artifacts this provider offers |
| `#start_session` | `(workspace_ref, config) → Hash` | Starts a session; return value seeds the `RuntimeSession` record |
| `#session_live?` | `(session_id) → Boolean` | Verifies a persisted running session still has a usable provider resource before reuse |
| `#build_or_reload` | `(session_id, options)` | Restarts/recompiles/hot-reloads the target |
| `#launch` | `(session_id, options)` | Launches (or relaunches) the target inside the session |
| `#snapshot` | `(session_id, options)` | Captures a point-in-time view (e.g. a screenshot) |
| `#inspect` | `(session_id = nil, options = nil)` | Structural inspection (DOM, accessibility tree, view hierarchy) |
| `#input` | `(session_id, event)` | Delivers a pointer/keyboard/touch/stdin event |
| `#logs` | `(session_id, cursor, options)` | Next chunk of log output after `cursor` |
| `#stop_session` | `(session_id)` | Tears down the underlying process/device/VM lease |

`#inspect` shadows `Kernel#inspect` to match DOC-17's interface naming; its
arguments default to `nil` so anything that calls plain `.inspect` with no
arguments (RSpec failure output, pry, logging) raises `NotImplementedError`
instead of `ArgumentError`.

Register via a gem manifest, the same as any other extension point:

```ruby
Syrus::PluginRegistry.register(
  default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
  name: "my-plugin", version: "1.0.0",
  provides: { runtime_session_provider: MyPlugin::RuntimeSessionProvider }
)
```

Look providers up through `RuntimeSessionProviders`:

```ruby
RuntimeSessionProviders.for("browser")              # => provider class, or raises ConfigurationError
RuntimeSessionProviders.detect_for(repository, {})   # => first provider class whose .detect matches, or nil
RuntimeSessionProviders.all                          # => every registered provider class
```

**Context-aware tools: two independent axes.** The browser provider does not
reimplement browser automation — its `#snapshot`/`#inspect` delegate into the
same `browser_*` MCP tool classes (`SyrusBrowser::ScreenshotTool`,
`SyrusBrowser::SnapshotTool`, ...) that workflow `visual_review` steps already
call, by passing a `server_context` shaped `{ runtime_session: session }`.
Making a tool that already assumed "the current session is a workflow Run"
usable from a Coding Mode chat's `RuntimeSession` splits into two independent
resolutions, both derived from the same call context — don't conflate them:

- **Session-owner routing** (`SyrusBrowser::SessionContext.resolve`) — which
  live browser session (keyed in `SyrusBrowser::SessionRegistry`) does this
  call operate on? Checks, in order: an explicit `:runtime_session` key (set
  by the provider itself when delegating), then `:chat_session` (a live chat
  MCP call, resolved to that chat's active browser `RuntimeSession`), then
  falls back to the existing Run-based resolution. Local Mode's daemon-routed
  browser is a deliberately unimplemented third branch here — DOC-16's own
  broker work adds it later.
- **Artifact-sink routing** (`SyrusBrowser::ArtifactSinks`) — where does
  captured evidence (a screenshot) get filed? A `Null` sink for the Run path
  (unchanged — the `visual_review` agent still files evidence explicitly via
  `submit_visual_artifact`) or a `ChatMedia` sink for Coding Mode, which
  writes a chat-visible `Document` via `ChatMediaLibrary.materialize_captured_image!`.

A tool opts into the artifact-sink axis with `captures_artifact!` (see
`SyrusBrowser::BrowserTool`); most proxied actions (click, fill, navigate)
have nothing to capture and leave it off.

**Input-lease enforcement: the same axis gates both entry points.** Browser
can deliver pointer/keyboard/text input to a `RuntimeSession` through generic
`runtime_input` (and the operator panel's matching app API) or through the
direct `browser_click`/`browser_fill`/`browser_hover`/`browser_drag`/
`browser_drop`/`browser_file_upload`/`browser_evaluate` tools exposed by
`SyrusBrowser::ChatToolSet`. Generic input payloads carry the caller owner
(`agent` or `user`) so `SyrusBrowser::RuntimeSessionProvider#input` can
require the matching active input lease before translating the provider-neutral
event into DOM input. `evaluate` earns the same gate as the others because
arbitrary JS can dispatch synthetic click/keyboard events or set form field
values, functionally simulating the same input the rest of the gated tools
perform — a JS-execution escape hatch would otherwise make the lease
trivial to route around. `drop` delivers a real Playwright-synthesized
drag/drop the same as `drag`; `file_upload` feeds real files into an open
file chooser and has no state linking "a chooser is open" to "the caller
holds the lease," so gating the tool itself is what closes that path. A tool
opts into the check with `requires_input_lease!` (see
`SyrusBrowser::BrowserTool#call`); enforcement is a no-op unless
`SessionContext#owner` is an actual `RuntimeSession` (the workflow Run path
used by `visual_review` has no lease concept and is unaffected), and rejects
the call as `lease_required` unless `RuntimeSession#active_agent_input_lease`
is present — the exact same lease a `runtime_acquire_control(mode: "input")`
call grants. This closes what would otherwise be a bypass: without it, a
Coding Mode agent could call `browser_click`/`browser_fill`/`browser_drag`/
`browser_drop`/`browser_file_upload`/`browser_evaluate` directly and skip
DOC-17's Shared Human/Agent Control entirely, racing the operator instead of
coordinating with them. `navigate` (also how `runtime_launch` drives the
initial page load, which must not itself require a pre-acquired lease),
`resize`, `close`, `snapshot`, `screenshot`, and `wait_for` stay ungated —
they are either lifecycle/observational actions with no "input" analog in
DOC-17's capability sense, or (navigate) already used internally by a flow
that must not be gated.

### Generic `runtime_*` MCP tools and Runtime Control Lease

Coding Mode chat agents reach Runtime Sessions through thirteen generic
`runtime_*` core MCP tools (`app/services/mcp/tools/runtime_*_tool.rb`,
registered in `McpToolRegistry#chat_entries` with
`feature_flag: :coding_mode, required_roles: [AgentRole::CHAT_CODING]` — same
gate as `reset_workspace`/`complete_implement_step`/`submit_coding_changes` —
so they are never advertised to a planning or Local Mode chat, or when the
`coding_mode` feature is off):

| Tool | Delegates to |
|---|---|
| `runtime_list_sessions` | `chat_session.runtime_sessions` (core-only, no provider call) |
| `runtime_start` | `RuntimeSessionProviders.for`/`.detect_for`, then `#start_session` |
| `runtime_status` | core-only: the `RuntimeSession` row + its active lease |
| `runtime_build_or_reload` | `#build_or_reload` |
| `runtime_launch` | `#launch` |
| `runtime_snapshot` | `#snapshot` |
| `runtime_inspect` | `#inspect` |
| `runtime_logs` | `#logs` |
| `runtime_acquire_control` | `RuntimeControlLease.acquire!(owner: "agent", ...)` |
| `runtime_release_control` | releases the agent's active lease(s) |
| `runtime_input` | `#input` (the provider itself enforces the lease gate below) |
| `runtime_capture_artifact` | `#snapshot` (the only capture-capable provider method today) |
| `runtime_stop` | `#stop_session` |

All thirteen accept an optional `session_id`; when omitted,
`Mcp::Tools::RuntimeSessionToolSupport#resolve_runtime_session` defaults to
the calling chat's primary active session, falling back to its most recently
started active session, mirroring `SyrusBrowser::SessionContext`'s own
provider-scoped default. `runtime_start` is the one write that also owns
`RuntimeSession` lifecycle bookkeeping: it resolves `ChatWorkspace.repo_path_for`
as `workspace_ref`, creates the row (`primary: true` only when the chat has no
other active session), and transitions it `starting` → `running` on success or
`failed` (with `last_error`) if the provider raises. `runtime_build_or_reload`
and `runtime_stop` make the same `running`/`failed`/`stopped` transitions on
their own outcomes; the read/interact tools (`snapshot`, `inspect`, `logs`,
`launch`, `input`, `capture_artifact`) leave session state untouched and wrap
provider errors as an `invalid` tool response instead of raising.

**Runtime Control Lease (`RuntimeControlLease`, DOC-17's Shared Human/Agent
Control)** gates input so the operator and agent never race each other on the
same session. `mode` is `input`, `build`, or `lifecycle` (`observe_only` never
needs a lease); input is serialized on its own `SERIALIZATION_GROUPS` key
while `build`/`lifecycle` share a second group, so an agent can hold an input
lease and a build lease at once but never two input leases. Leases are
short-lived (`MIN_DURATION`/`MAX_DURATION` clamp to 15-60s, default 30s) and a
second `acquire!` for an already-held group raises `RuntimeControlLease::Conflict`
(surfaced as an `invalid` tool response). `runtime_acquire_control` always
acquires as `owner: "agent"`; `runtime_input` tags provider input payloads as
agent-owned and delegates to the provider's own `#input`, which is what
actually enforces the gate (see `SyrusBrowser::RuntimeSessionProvider#input`,
returning `{error: "lease_required"}` with no matching active input lease). The
same lease also gates the raw `browser_click`/`browser_fill`/`browser_hover`/
`browser_drag`/`browser_drop`/`browser_file_upload`/`browser_evaluate` tools
directly (see `requires_input_lease!` above) so there is exactly one
enforcement point regardless of which tool surface an agent uses to drive
input. Every acquire/release/cancel/expire and delivered input event is
audited via `JobLog` (when the session has a `run`) and broadcast live over
`runtime_session_<id>_control` for the operator's Take Control / Abort Agent
Control affordance.

**Operator surface: the Coding Mode Runtime panel.** The right sidebar's
`runtime` tab (`app/frontend/routes/RuntimePanel.tsx`, wired into
`ChatWorkspacePanel` in `WorkspacePanels.tsx`) is a human-facing mirror of the
agent's `runtime_*` tools, not an MCP tool itself -- it is intentionally
operator-only per DOC-17, so it goes through the ordinary app-scoped JSON API
instead: `Api::V1::App::RuntimeSessionsController`
(`/api/v1/app/chats/:chat_id/runtime_sessions[...]`), gated the same way as
the MCP tools (`Feature.coding_mode_enabled?` and `chat_session.coding?`).
`index`/`show`/`logs` mirror `runtime_list_sessions`/`runtime_status`/
`runtime_logs` (same `RuntimeSessionPresenter` JSON shape both surfaces
share); `capture` mirrors `runtime_capture_artifact`; `input` is the
operator-side user-owned input path for visual providers and refuses events
unless the current operator holds an active user input lease; terminal-backed
`cli_tui` sessions render live through the terminal plugin's shared xterm
component and subscribe directly to `TerminalChannel` with the mapped
`Terminal::Session#id` from `metadata["terminal_session_id"]` rather than
polling `runtime_logs`; `take_control` is the operator's
`RuntimeControlLease.acquire!(owner: "user", ...)`, and always calls
`RuntimeControlLease.abort_agent_control!` first so an operator's Take
Control / Abort Agent Control click immediately preempts whatever the agent
was holding, per DOC-17's "the operator can always abort agent control
immediately"; `release_control` releases the operator's own active lease(s).
`RuntimeControlLease::DEFAULT_DURATION`/`MAX_DURATION` (30s/60s) are
intentionally short per DOC-17 ("leases should be short-lived and
auto-expire"), so the panel requests the max duration up front and then
heartbeats a `renew_control` call (`RuntimeControlLease#renew!`, extending
`expires_at` on the same lease row in place rather than releasing and
re-acquiring) roughly every 5s once within 15s of expiry, for as long as the
operator's tab stays open holding the lease. If a heartbeat ever fails to
renew in time (network hiccup, or something else claimed the group), the
panel stops pretending it still holds control and shows an explicit
"control lapsed" message instead of leaving a stale "You (input)" badge.
`RuntimeSessionPresenter.session_payload`'s `metadata` excludes
`INTERNAL_METADATA_KEYS` (currently just `latest_frame_document_id`, the
`frame` action's own lookup key -- see below) so Syrus's internal
bookkeeping never renders next to genuinely useful provider fields like
`url`/`port` in the panel or in the agent's `runtime_status`/`runtime_inspect`
payloads.
The tab only appears once the chat has at least one `RuntimeSession`
(`runtimeTabVisible` in `app/frontend/routes/chat/utils.ts`, backed by
`chat.runtime_session_count` in the chat payload). A dedicated `frame` action
streams the session's `latest_frame_url` -- browser and terminal runtime
artifact sinks both use `ChatMediaLibrary` and, when a capture is attributed
to a session (an operator's `capture` click, or the agent's `runtime_snapshot`/
`runtime_capture_artifact`/`browser_screenshot`), stamp
`latest_frame_url`/`latest_frame_at` on that session pointing at the `frame`
endpoint so the panel's periodic-screenshot polling has something to show.

## `mcp_tool_set` / `chat_mcp_tool_set`

Chat tool-set providers may declare coworker grants with a duck-typed
`coworker_grants` class method. It returns descriptor hashes with `name`,
`label`, `description`, `maximum_policy`, and the `tools` unlocked by the
grant. A scopeable grant additionally supplies `scope_options_callback`
(`user:` keyword), `scope_label_callback` (the stored value), and
`valid_scope_callback` (the value plus `user:` keyword). Only enabled
`chat_mcp_tool_set` providers are collected, so disabling a plugin removes its
declarations from the catalog.

Every chat context inherits plugin chat tools by default (interactive chat tool
parity; see `Mcp::ChatToolParity`, which is generic and names no plugin-owned
context). A context-specific exception is allowed only when the operation is
semantically incoherent in that context, not merely risky. A provider declares
one with `.chat_parity_exceptions` (or a definition with `parity_exception:`):
a hash with `reason_code`, `explanation`, `owner`, `test_ref` (an existing spec
path), and `absent_from` (the contexts, for example `%i[planner coding local]`).
The reason code is either a core code or one the provider owns through
`.chat_parity_reason_codes`; an incomplete hash raises. Each plugin declares and
tests the exceptions for the tools it contributes. A plugin that contributes its
own chat context (such as coworkers) owns that context's baseline, comparison
rules, exceptions, reason codes, and specs: its chat tool set returns a
participant from `.chat_parity_participant` (see `Coworkers::ChatParity`), and
it is only active while the plugin is enabled. Boolean exclusion forms are
removed and rejected. Admin-only definitions set `admin_only: true` and are
shared with every context whose operator is an admin. Resource state (no
browser session, no checkout) is reported by the tool when called, not by
hiding it from discovery.
Exceptions are documented in the generated MCP catalog. Never use an exception
to avoid authorization: risky, destructive, admin, external-write, and
credential-using tools stay shared and rely on canonical descriptors, grants,
and per-resource checks. Every inherited tool
keeps its canonical capability descriptor, availability checks, resource
scope, and handler. Definitions without a legacy `coworker_grants` declaration
are grouped by their descriptor capability and default to confirmation.
Existing grants remain supported for labels, scope choices, and compatibility.
`ungated` on a definition must mean exactly what `essential: true` means on its
descriptor (the registry validator rejects a mismatch): tools confined to the
coworker's own conversation that reveal no data beyond the owner's visibility
and incur no external cost. Approval replay resolves the tool by name through the enabled
provider instead of coupling core code to plugin handler classes.

Contributes MCP tools to workflow agents (`mcp_tool_set`) or chat agents
(`chat_mcp_tool_set`). A plugin registers exactly one tool-set entrypoint per
surface — include `Syrus::Plugin::McpToolSet` or `Syrus::Plugin::ChatMcpToolSet`
and implement:

| Method | Signature | Description |
|---|---|---|
| `.tool_definitions` | `() → [{name:, description:, input_schema:}, ...]` (chat: `(tier:)`) | Every tool this set can offer |
| `.available_for?` | `(repository) → bool` (chat: `(chat_session, tier:)`) | Whether the set is offered at all |
| `#handle` | `(tool_name, params, server_context) → MCP::Tool::Response` | Dispatch a call |

#### `approval_effect`

A definition may set `approval_effect: true` when the tool's only mutation
before approval is creating the owner's confirmation card, so the gates skip
the generic tool-call request instead of asking twice. Policy is still
evaluated and a deny still refuses the call. Core honours the flag only when
the plugin registers that card as a pending action named after the tool (a
`PendingActions::<ToolName>` class whose `action_key` is the tool name) and
the tool creates its card under that key; a bare flag is ignored. The
Coworkers spawn tools are the reference (`PendingActions::SpawnCoworkerChat`).

#### Consequence classification (required)

Every operation must be classified on purpose, and
`Permissions::CapabilityRegistryValidator` fails CI otherwise:

- **`essential: true`** -- consequence-free work an agent needs for research,
  planning, coordination, context management or bounded workflow execution.
  It is still evaluated and audited, but the evaluator returns `allow` over
  every rule, lease and preset, the gates never create a request, and the
  permission UI never offers a rule for it. An essential descriptor may not
  declare a barrier effect (`CapabilityDescriptor::BARRIER_EFFECTS`).
- **Gated** -- the descriptor declares a barrier effect (external write,
  communication, destructive, irreversible, credential use, privilege change,
  operational, persistent autonomy, operator-host access, financial).
- **`deniable_reason:`** -- no barrier effect, yet deniable for a named reason
  from `CapabilityDescriptor::DENIABLE_REASONS` (confidential cross-boundary
  reads, instance-wide observability, material control, shared state, ...).

`default: allow` is **not** non-deniable: an explicit deny overrides any
default. Internal persistence alone is **not** a consequence barrier -- a
private memory, a draft, a bookmark or a workflow summary is essential;
sharing or destroying it is gated. Split a family whose operations differ
(read and write a private memory are essential; publish and delete are
gated). Core tools are classified in `Permissions::ConsequenceClassification`;
plugins classify their own operations in `register_capability` (or with
`essential: true` on a legacy tool definition), so core never names a plugin
tool. Coworkers have their own rules but the same essentials as chat: a chat
essential stays essential on the coworker surface, and only tools that exist
on one surface alone carry surface-specific classifications.

Every operation that asks can be allowed forever. To keep a broad grant from
being offered, narrow `breadth_ceilings:` instead of capping durations, for
example raw SQL: `{ family: :invocation, tool: :invocation, resource: :permanent }`
(once for the family or tool, forever for one named database).

Every agent-callable definition is normalized to a
`Permissions::CapabilityDescriptor` and audited in CI. New definitions must
provide `capability_descriptor:` explicitly, with stable versioned capability
and operation identifiers, effects, eligible-role defaults, autonomy/duration
ceilings, resource scope, classification, fingerprint normalization, and
redaction hooks. A renamed identifier remains listed in `capability_aliases`
or `operation_aliases`; aliases are versioned, cannot repeat the canonical
identifier, and may resolve to only one canonical identifier registry-wide.
When a new descriptor version changes the normalized resource-scope shape, the
permission provider must also register `migrate_permission_scope` with the old
and new operation keys and a deterministic transform. Providers validate an
upgrade with `validate_permission_upgrade!`; it rejects broader effects,
defaults, eligible roles, autonomy, durations, or risk under an existing
identity. Removing a key requires an alias, a scope migration, or a durable
`retire_permission_identifier` declaration. Retired keys remain reserved and
cannot later be reused as canonical identifiers or aliases.
Diagnostics identify the plugin provider, surface, and tool when mappings or
descriptor contracts conflict. Missing and malformed explicit descriptors fail
registry validation; plugin inventories have no compatibility bypass.
Resource scopes use `Permissions::ResourceScopeSchema`. Providers own the
resource-specific lookup and scope hooks, while core canonicalizes normalized
JSON, runs validation, and exposes uniform label and comparison results. Every
hook returns an explicit result: normalization or provider failures fail closed,
and lookup deliberately reports the same `not_found` result for an unknown id
and an id the current principal cannot see. Provider lookups must therefore
apply ordinary application visibility before returning a resource.
Schemas may also provide an `authoring:` callback that returns user-scoped
field options for permission editors. This callback receives the normal
context and must expose only safe labels and identifiers visible to that user;
it is presentation metadata and does not replace lookup or validation.

Plugins register reusable authorization contracts through the
`permission_provider` extension point. Its class includes
`Syrus::Plugin::PermissionProvider`, calls `register_resource_scope(type, ...)`
for each plugin-owned resource schema, and calls `register_capability(...)` for
each operation. The capability declaration accepts the full descriptor
contract: versioned family and operation identifiers, effects, risk,
requestable-role recommendations and defaults, autonomy and authority-duration
ceilings, classifier, fingerprint normalizer, redactor, aliases, and presets.
It may reference a local resource schema by type. `capability_descriptor(key)`
returns the immutable descriptor for reuse in MCP tool definitions, avoiding a
second copy of authorization policy. Set `reuse_completed_result: false` for
reads that must recheck resource grants on every call. Otherwise an identical
request can receive the previous approved result without invoking the handler.
Duplicate operation keys within a provider
and duplicate resource-type ownership across enabled providers fail closed.
Disabled providers contribute neither capabilities nor scopes to
`Permissions::Catalog`; enabling a plugin registers metadata, never authority.
When a plugin-owned pending-action kind needs domain-specific descriptor or
subject resolution during approval replay, the same provider calls
`register_authorization_adapter(action, adapter)`. Action ownership is unique
across enabled providers, and the adapter implements `permission_descriptor`
and `subject_selector`. Core retains request, lease, single-use invocation,
replay, and audit ownership. Disabled or unhealthy providers are absent from
resolution, so stored actions fail closed instead of loading plugin domain
classes. The permission contribution diagnostic inventories registered action
keys alongside capabilities and tools.
Permission providers should run the public RSpec conformance kit from their
own specs:

```ruby
require "permissions/provider_test_kit"
Permissions::ProviderTestKit.define_examples(
  RSpec,
  adapter: ->(example) { MyPermissionProviderContractAdapter.new(example) }
)
```

The adapter exposes its `provider` and supplies real probes for fingerprint
arguments, redaction secrets, hidden and unknown resource identifiers,
uncertain classification, non-delegable ceilings, the previous descriptor
release, installation/enablement, and an authority snapshot. The shared tests
check deterministic idempotent normalization, redaction, visibility safety,
maximum-risk fallback, ceiling enforcement, identifier migration, descriptor
completeness, and the rule that installation and enablement grant no authority.
Failures name the operation or resource scope that violated the contract.
Visibility and installation probes must cross the plugin's real lookup and
lifecycle boundaries; returning fabricated results does not prove conformance.

`CapabilityDescriptor#role_recommendations` exposes the provider's role-specific
defaults as recommendations. Providers may also call
`register_permission_preset(name:, label:, description:, rules:)`. Each rule
declares a capability, operation, eligible role, `allow`/`ask`/`deny` policy,
resource scope, and constraints; `rules` may instead be a callable when a
resource-specific draft depends on the operator's selection. Rendering adds the
selected subject and returns complete immutable rule drafts. The confirmation
for `apply_permission_preset` displays every draft before one transaction
creates the rules. Registration, plugin installation or enablement, resource
configuration, and migrations only expose this metadata and never apply a
recommendation or preset automatically.

Workflow tool sets may optionally implement `.available_for_context?(McpToolContext)`
and `.tool_definitions(context:)` when availability depends on the agent role
(e.g. only the `implement` step), not just the repository — see
`AdminMysql::WorkflowToolSet` and `SyrusDev::WorkflowToolSet`.

## `post_implementation_review_provider`

Contributes to the generic post-implementation review-note host step. Core
owns a single `post_implementation_review` Step kind; enabled providers decide
whether that Step should appear in implementation-style workflow chains and
what prompt/tool contract it should use. A disabled plugin contributes no Step
and its provider methods are not called.

Built-in implementation-style workflows, including `coding_handoff`, append the
host Step only when at least one enabled provider's `.review_needed?` method
returns true for that trigger kind.

Register a class that includes `Syrus::Plugin::PostImplementationReviewProvider`
and optionally implements:

| Method | Signature | Description |
|---|---|---|
| `.review_needed?` | `(job:, trigger_kind:) → bool` | Whether the host Step should be appended for this Job/workflow kind |
| `.prompt_sections` | `(job:, workflow:, run:) → Array<String>` | Prompt sections for the review-note agent pass |
| `.required_mcp_tools` | `(job:, workflow:, run:) → Array<String>` | Workflow MCP tool names the agent must call |

The host Step is best-effort: provider or agent failures create a structured
workflow warning without failing the parent workflow. Operators can retry only
the review pass or acknowledge and skip it from Job workflow detail; a
successful retry resolves the warning without changing or republishing the PR.
Plugin-owned review-note data remains plugin-owned; core stores only recovery
status and diagnostic evidence in the generic warning record.

## `diff_review_annotation_provider`

Contributes display payloads to the Job review tab. Providers registered under
`diff_review_annotation_provider` are called only while their plugin is enabled.
They return a hash from:

```ruby
review_annotations(job:, user:, version:, base_sha:, head_sha:, files:)
```

Core normalizes these optional keys:

| Key | Shape | Rendered as |
|---|---|---|
| `annotations` | `{ "path.rb" => { "12" => [{ id:, title:, body:, tone:, component:, marker_component:, inline_component:, props:, actions: }] } }` | Compact markers on matching new-line diff rows, plus an inline panel on the annotated row when an inline component or fallback body is present; shorthand for simple new-side notes |
| `ranges` | `{ "path.rb" => [{ side: "old"|"new", start_line:, end_line:, id:, title:, body:, tone:, component:, marker_component:, inline_component:, props:, actions: }] }` | Compact markers on every matching old- or new-side diff row, including multi-line ranges, plus an inline panel at the first covered line |
| `panels` / `cards` | `[{ id:, title:, body:, component:, props: }]` | Cards in the review side panel for the currently displayed diff version |
| `sidebar_panels` | `[{ id:, diff_review_version_id:, title:, body:, component:, props: }]` | Cards in the review side panel across review versions; the host groups them with comments by `diff_review_version_id` |
| `actions` | `[{ id:, label:, href:, method:, component:, props: }]` | Side-panel actions |
| `counts` | `[{ id:, label:, value:, tone: }]` | Count badges for the currently displayed diff version; `cognitive_review.*` counts also enable the fixed right-side review-note risk metric gutter in the diff |
| `sidebar_counts` | `[{ id:, label:, value:, tone: }]` | Side-panel count badges across review versions |

If a payload entry names `component: "plugin_name/Component"`, the frontend
looks for `plugins/<plugin_name>/app/frontend/review_annotations/Component.tsx`
and passes the item as a prop. Entries without a plugin component use core's
generic card/action/line-marker rendering.

Diff-row annotation entries may split the renderer used in each placement:
`marker_component` renders the compact marker in the review-note gutter, while
`inline_component` renders the full inline panel in the diff body at the
annotated line or the start of the covered range. When either field is absent,
the host falls back to `component` for that placement, and then to generic
marker/card rendering.

The diff renderer's right-side metric gutter is intentionally generic: core
registers the cognitive-review risk metric from the annotation payload and the
PR coverage metric from workflow coverage diff annotations, while additional
per-line metrics can register line metric providers without replacing the diff
table or the sticky gutter host.

**One class per tool.** The entrypoint is a single class, but internally each
non-trivial tool is its own `MCP::Tool` subclass in its own file — the same
style core workflow/chat tools under `app/services/mcp/tools/` use — with
`tool_name`, `description`, `input_schema`, and a `.call(server_context:, **params)`
class method. The tool set holds a small `TOOL_CLASSES` array and dispatches
by name instead of growing a `case` statement:

```ruby
# app/services/my_plugin/read_widget_tool.rb
module MyPlugin
  class ReadWidgetTool < MCP::Tool
    tool_name "read_widget"
    description "Reads a widget by id."
    input_schema(type: "object", properties: { id: { type: "integer" } }, required: %w[id])

    def self.call(server_context:, id:)
      widget = Widget.find(id)
      MCP::Tool::Response.new([ { type: "text", text: JSON.generate(widget.as_json) } ])
    rescue StandardError => e
      MCP::Tool::Response.new([ { type: "text", text: "Error: #{e.class}: #{e.message}" } ], error: true)
    end
  end
end

# app/services/my_plugin/mcp_tool_set.rb
module MyPlugin
  class McpToolSet
    include Syrus::Plugin::McpToolSet

    TOOL_CLASSES = [ ReadWidgetTool ].freeze

    def self.available_for?(_repository) = true

    def self.tool_definitions
      TOOL_CLASSES.map { |k| { name: k.tool_name, description: k.description_value, input_schema: k.input_schema_value.to_h } }
    end

    def handle(tool_name, params, server_context)
      klass = TOOL_CLASSES.find { |k| k.tool_name == tool_name.to_s }
      return MCP::Tool::Response.new([ { type: "text", text: "Unknown tool: #{tool_name}" } ], error: true) unless klass

      symbolized = (params || {}).each_with_object({}) { |(k, v), h| h[k.to_sym] = v }
      klass.call(**symbolized, server_context: server_context)
    end
  end
end
```

`Sidecar` always calls `#handle` with a raw `params` hash whose keys may be
strings (e.g. a JSON-decoded request or a test double) — symbolize before
splatting into `.call`'s keyword arguments, as above.

When several tools in one set share real logic (not just similar shape), pull
it into a small shared module or base class instead of duplicating it per
tool — `SyrusBrowser::BrowserTool` (a shared `MCP::Tool` base class for the
five browser tools that proxy to the same upstream Playwright MCP session)
and `Mockups::ToolSupport` (a mixin of response/panel-lookup helpers
used by all four preview tools) are the two real examples in this codebase.
Don't invent a shared abstraction for tools that don't actually share logic.

This convention is followed by `syrus_dev` (`SyrusDev::WorkflowToolSet`,
the original precedent), `syrus_rails` (`SyrusRails::McpToolSet`), `browser`
(`SyrusBrowser::McpToolSet`), `admin_mysql` (`AdminMysql::ChatToolSet`,
`AdminMysql::WorkflowToolSet`), and `mockups` (`Mockups::ChatToolSet`).

## `callbacks`

Plugins that include `Syrus::Plugin::Callbacks` participate in the lifecycle
event system. The following methods have no-op defaults.

| Method | When called |
|---|---|
| `on_boot` | Every process, after Rails `after_initialize` |
| `on_shutdown` | Every process, via `at_exit` |
| `on_enable` | When an operator enables the plugin at runtime (via `PluginLifecycleJob`) |
| `on_disable` | When an operator disables the plugin at runtime (via `PluginLifecycleJob`) |
| `on_disable_in_transaction` | During the database update that disables the plugin, before commit |
| `on_tick` | On a recurring schedule declared by `tick_interval` (via `PluginTickJob`) |

These methods are available as class methods on the provider thanks to the
module's `included` hook, which calls `base.extend(self)`. Plugins only need
to override the methods they care about; the nil defaults make the others silent
no-ops.

Register a callbacks provider:

```ruby
class MyPlugin::LifecycleCallbacks
  include Syrus::Plugin::Callbacks

  def self.on_boot
    Rails.logger.info("[MyPlugin] booted")
  end

  def self.on_enable
    MyPlugin::Daemon.start!
  end

  def self.on_disable
    MyPlugin::Daemon.stop!
  end

  def self.on_tick
    MyPlugin::Daemon.heartbeat!
  end
end

Syrus::PluginRegistry.register(
  default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
  name:          "my_plugin",
  version:       "1.0.0",
  home_queue:    :control_plane,
  tick_interval: 30.seconds,
  provides:      { callbacks: MyPlugin::LifecycleCallbacks }
)
```

The `provides: { callbacks: ... }` form above is the legacy registration. It
keeps working through the compatibility bridge, but new plugins declare
`lifecycle callback_providers: "MyPlugin::LifecycleCallbacks"` in the manifest
DSL.

`home_queue:` (default `:default`) is the Solid Queue queue used for
`PluginLifecycleJob` and `PluginTickJob`. `:default` means the job's
class-level `queue_as` declaration applies. Use a named queue such as
`:control_plane` when the plugin owns long-running daemon processes that
require queue isolation.

`tick_interval:` (optional ActiveSupport duration) declares how often the
plugin wants `on_tick` fired, and that is all a plugin needs to do -- no
`config/recurring.yml` entry, which a plugin cannot add anyway.

`PluginTickSchedulerJob` runs every minute and enqueues `PluginTickJob` for
each enabled, healthy plugin whose interval has elapsed, on that plugin's
`home_queue`. The claim is a conditional UPDATE on `plugin_records.last_ticked_at`,
so overlapping scheduler runs across workers cannot double-fire an interval.
A disabled or `degraded` plugin is skipped, and a plugin with no `:callbacks`
provider is skipped since there is nothing to call.

The interval is a floor, not a guarantee: the scheduler runs once a minute, so
an interval shorter than that ticks at most once per minute.

`on_enable` and `on_disable` are enqueued asynchronously via `PluginLifecycleJob`
from a `PluginRecord` `after_commit` callback whenever the operator toggles a
plugin's enabled state through Admin → Plugins.

The job skips stale events if the operator has already reversed the toggle.
Use `on_disable_in_transaction` for short, local database updates that must
survive a rapid re-enable. An exception rolls back the toggle and the updates
together. Keep remote calls and teardown in the asynchronous callback.

### Effect registration (`effect`)

Pairing an `on_enable`/`on_boot` side effect with a hand-written
`on_disable`/`on_shutdown` teardown method means the inverse has to be
reconstructed by hand and kept in sync separately — easy to let drift, and it
does nothing for a side effect that only got half set up before a later step
in the same call raised. Register the cleanup at the point the effect actually
takes hold instead, with the class-level `effect(&cleanup)` helper
`Syrus::Plugin::Callbacks` provides:

```ruby
class MyPlugin::LifecycleCallbacks
  include Syrus::Plugin::Callbacks

  def self.on_enable
    MyPlugin::Daemon.start!
    effect { MyPlugin::Daemon.stop! }
  end
end
```

`effect` resolves the including class's own plugin name from
`Syrus::PluginRegistry.all_plugins` (raising if the class isn't registered as
some plugin's `callbacks` provider) and delegates to
`Syrus::Plugin::EffectRegistry.register`, a mutex-guarded, per-plugin-name
stack of cleanup procs. `Syrus::Plugin::EffectRegistry.drain!(plugin_name)`
pops and runs every registered cleanup for that plugin, most-recently-registered
first — LIFO, the natural inverse of setup order — then clears the stack. A
cleanup that raises is rescued and logged rather than blocking the rest.

Draining is automatic, so plugin authors don't call `drain!` themselves. Both
places that dispatch lifecycle callbacks apply the same policy:
`PluginLifecycleJob` (operator-triggered `on_enable`/`on_disable`) and
`Syrus::PluginRegistry.fire_boot_callbacks!`/`fire_shutdown_callbacks!`
(process-wide `on_boot`/`on_shutdown`, called from
`config/initializers/plugin_registry.rb`'s `after_initialize` and `at_exit`).

- After `on_disable` or `on_shutdown`, effects always drain, even if the
  callback method itself raised — and even if the plugin never overrides
  `on_disable`/`on_shutdown` at all, since draining doesn't depend on the
  callback method doing anything.
- If `on_boot` or `on_enable` raises, whatever effects it managed to register
  before failing are drained immediately, then the error re-raises (or, for
  `fire_boot_callbacks!`, logged and swallowed the same way a plain `on_boot`
  failure already was). A failed enable never leaves an orphaned effect
  waiting for a disable that may never come.

`effect` isn't limited to the callbacks class itself — call it with an
explicit receiver (`SomePlugin::Callbacks.effect { ... }`) from any
collaborator that needs to register a cleanup at the moment its own effect
takes hold, immediately after the action that needs undoing and before any
later step that could fail — so a failure partway through setup still gets
that one effect cleaned up instead of leaked, even though the callback
method itself never returned.

## `artifact_renderer`

Maps agent-submitted artifact types to a core frontend renderer. Include
`Syrus::Plugin::ArtifactRenderer` and implement two class methods:

| Method | Returns | Description |
|---|---|---|
| `.artifact_type` | `String` | Artifact type identifier (e.g. `"rails_schema_erd"`) |
| `.renderer_type` | `Symbol` | One of `:erd_diagram`, `:migration_diff`, `:data_table`, `:before_after_diff`, `:image_diff` |
| `.payload_schema` | `Hash\|nil` | Optional JSON Schema for the payload (documentation only, not validated) |

A plugin may register multiple renderer classes by passing an array to the
`:artifact_renderer` key:

```ruby
Syrus::PluginRegistry.register(
  default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
  name: "syrus_rails", version: "1.0.0",
  provides: { artifact_renderer: [SchemaErdRenderer, MigrationDiffRenderer] }
)
```

When a job's workflow contains `typed_artifacts`, the job detail page annotates
each entry with the matching `renderer_type` from registered renderers and
displays them through contextual Review and Report artifact surfaces. Artifacts
with no registered renderer fall back to a raw JSON display.

The Ruby side above only maps `artifact_type` -> `renderer_type`; the frontend
component a `renderer_type` actually dispatches to is registered separately,
by directory convention (`app/frontend/artifactRendererRegistry.ts`, mirroring
`tool_card` below). A plugin owns both halves for a custom renderer type: drop
a file under `plugins/<name>/app/frontend/artifact_renderers/<renderer_type>.tsx`
whose default export is an `ArtifactRendererDefinition` (`rendererType`,
`artifactTypes`, `displayLabel`, `description`, `supportedPayloadShape`,
`render`) -- `app/frontend/pluginArtifactRenderers.tsx`'s `import.meta.glob`
discovers it automatically, the same way `erd_diagram.tsx` and
`migration_diff.tsx` register the Rails plugin's two renderers. Core-owned
renderer types (`image_diff`, `before_after_visual_diff`, `data_table`,
`before_after_diff`, and the `raw_json` fallback) are registered directly in
`app/frontend/components/artifacts/coreArtifactRenderers.tsx` instead, since
they ship with core rather than a plugin.

Export a named `examples` array (`ArtifactRendererExample[]`) alongside the
`default` export so the renderer has synthetic fixtures the `syrus_dev`
plugin's **Artifact Renderer Catalog** admin page (`/admin/artifact_renderers`,
gated behind the `syrus_dev` plugin like the rest of its diagnostics) can
render without a real workflow artifact -- each example needs a stable `id`
(survives reordering), a `label`, an optional `description` for non-obvious
fixtures, and a ready-to-render `artifact`. Set `expectedFallback: true` on a
fixture that is deliberately malformed/edge-case input and is expected to
degrade to a fallback body, and give it a `description` saying so
(`coreArtifactRenderers.tsx`'s `missing_image_url`/`empty_table`/`no_pairs`
fixtures are the pattern to copy) -- the catalog page renders these examples
right alongside normal ones rather than hiding them. Cover at least one
large-payload fixture when the renderer's shape can grow meaningfully (many
rows, many pairs, long text). Every registered renderer needs at least one
example, or must set `fallbackOnly: true` on its `ArtifactRendererDefinition`
with a reason a reviewer can sanity-check; see `artifactRendererRegistry.test.ts`'s
fixture-coverage tests -- a `fallbackOnly` renderer still shows up in the
catalog page (with a badge and no example selector) instead of being hidden
for having zero examples. Fixtures must stay synthetic -- no secrets,
production credentials, real private URLs, or repository-sensitive payloads.

## `tool_card`

Upgrades how one MCP tool call renders in a chat `ToolGroup` (and the admin
transcript viewer, which shares the same rendering path) — a friendly
expanded view and an accurate one-line collapsed summary, instead of the
generic highlighted-JSON/text body. No Ruby manifest entry: the frontend
already has the tool name from the transcript for every call, so dispatch is
a pure client-side lookup by normalized tool name (`mcp__`/sidecar-server
prefixes stripped — the same normalization `toolLabel`/`toolPresentation`
apply).

Frontend components are discovered purely by directory convention — drop a
file under `plugins/<name>/app/frontend/tool_cards/<tool_name>.tsx` and it is
picked up automatically (`app/frontend/pluginToolCards.tsx`'s
`import.meta.glob("../../plugins/*/app/frontend/tool_cards/*.tsx", { eager:
true })`); adding, changing, or removing a plugin's card never touches any
core file or central list. Core-owned tools may register the same way, under
`app/frontend/routes/chat/tool_cards/*.tsx`. Each file's default export is a
`ToolCardRenderer`:

```tsx
// plugins/my_plugin/app/frontend/tool_cards/my_tool.tsx
import type { ToolCardContext, ToolCardRenderer } from "@app/pluginToolCards"

const myToolCard: ToolCardRenderer = {
  toolName: "my_tool",
  collapsedSummary: (context: ToolCardContext) => "...",   // optional; null/undefined keeps the generic guess
  renderExpanded: (context: ToolCardContext) => null        // null falls back to the generic body (malformed payload, etc.)
}

export default myToolCard
```

`ToolCardContext` carries the normalized `toolName`, the raw `resultBody`,
`resultError`, and a best-effort `parsedResult` (`JSON.parse`d, or `null`).
Both callbacks are called inside a try/catch by the registry — a thrown
error or a `null`/`undefined` return falls back to the generic renderer, so a
malformed or unexpected payload shape degrades gracefully instead of
blanking the row. A tool with no registered card, core or plugin, keeps using
the generic renderer. The raw JSON "Raw details" disclosure and the
collapsed-by-default row behavior apply regardless of which body renders.

## `adjudicator`

Rung 0 of the attention ladder (see `docs/plans/workflow-engine-v3.md`): free,
deterministic judgment about whether a `Problem` should stand, tried before
anything is spent on a repair or an agent turn.

```ruby
.adjudicate(problem:, workflow: nil, step: nil, **context) # => Adjudication
.name                                                      # => "short_identifier"
```

Return `Adjudication.inconclusive` whenever the check does not apply or cannot
tell. That is not a formality -- the ladder only works because a cheap rung
that declines lets a more expensive one take its turn, and an adjudicator that
guesses instead spends someone's attention on a wrong answer. An adjudicator
that raises is treated as declining, loudly: rung 0 runs on the failure path,
and a broken cheap check must not stop the expensive rungs from running.

Verdicts do not apply themselves. A call site passes `authorized:` naming the
adjudicators whose verdict it will act on; an unauthorized adjudicator still
runs and its verdict is still reported, marked as withheld, so a decision is
recorded without being acted on. `Steps::GraderCollect` pre-authorizes
`inherited_grader_failure`, `known_flaky_failure`, and
`isolated_repro_dismissal`, which is exactly what it acted on before rung 0
existed plus the two flakiness checks added alongside it.

Core ships four. Two are adaptations of checks that already existed in their
own private shapes: `inherited_grader_failure` (`.syrus.yml`'s
`grade.failures: allow_inherited`, via `MainBranchFailureClassifier`) and
`validated_landing` (the `LandingValidationCache` reuse decision). The other
two dismiss a required-grader failure on flakiness grounds, from two
different kinds of evidence: `known_flaky_failure`
(`Adjudicators::KnownFlakyFailure`) when every one of its failing tests
already has a confirmed-flaky history after excluding the workflow currently
being adjudicated. It also refuses mostly-failing recent histories, because a
test that is failing more often than it passes is more likely a live
regression than a safe-to-dismiss flake. `known_flaky_failure` covers the
case `inherited_grader_failure` cannot catch because the flake reproduces on
the base branch too, just intermittently -- and `isolated_repro_dismissal`
(`Adjudicators::IsolatedReproDismissal`, see `landing_queue.md`'s
`isolated_repro_dismissal_enabled`) when every one of its failing tests has
an agent-recorded, same-SHA, pre-fix "did not reproduce in isolation" record
instead of accumulated history. Both read their evidence through the
`:test_evidence` extension point below rather than depending on a specific
test-history plugin directly, and both are opt-in per repository
(`Repository#known_flaky_failure_dismissal_enabled` /
`#isolated_repro_dismissal_enabled`, off by default) because dismissing a
real failure on a flaky reputation is a real risk. A language plugin that can
tell "this grader was already failing" from its own parsed output is the
obvious contributor to this extension point.

## `chat_media_source`

A media ref is a `"<kind>:<id>"` string a chat agent passes to `propose_job`
or `submit_chat_feedback`. Three questions get asked about every ref -- is it
valid, does it belong to this chat, and how does it become a Job attachment --
and they used to be a `case kind` repeated in `ChatMediaAttacher`,
`ChatProposal`, `submit_chat_feedback`, `list_chat_media`, and `ChatMediaRef`'s
format regex, with `snapshot` (whiteboard) and `preview_panel_version`
(mockups) named in core.

A provider answers:

```ruby
.chat_media_kind                                   # => "snapshot"
.chat_media_exists?(chat_session:, id:)            # => true / false
.attach_chat_media(chat_session:, job:, ref:, id:) # => Document, [Document, ...], or nil
.list_chat_media(chat_session:)                    # => [ { id:, kind:, ... } ]  (optional)
.chat_media_context(chat_session:)                 # => { key => value }         (optional)
```

`ChatMediaSources` merges core's own `chat_image` source with the registered
providers, and `ChatMediaRef` derives the valid kinds from it -- so
contributing a kind is no longer also an edit to core. `attach_chat_media`
returns nil when the id does not resolve; the caller records a skipped ref
rather than failing the whole attach. `chat_media_context` exists for
kind-specific context that sits beside the list: whiteboard reports how
many elements are currently on the canvas.

## `chat_prompt_injector`

The chat-specific sibling of Ecosystem `prompt_context`, which supplies context
to workflow agents.
They are separate points because the contexts differ: a workflow prompt is
about a Job in a repository, a chat prompt is about a conversation that may
have no repository attached at all.

```ruby
.chat_prompt_section(chat_session:, repository:) # => String or nil
```

Return nil or a blank string to add nothing for this chat -- a plugin whose
tools this session cannot call should not spend prompt budget describing them.
Sections join in provider order, which follows `prepare_priority`.

`Prompts::ChatSystem` used to spell out the whiteboard's drawing tools and
preview panels' file tools directly, so core's prompt described tools core
does not own. `video_walkthroughs` is the third customer, and this is the
point that unblocks moving it out of core.

## `chat_workspace_lifecycle`

Plugins whose chats need a durable Git workspace can own checkout behavior
without making `ChatTurnJob` depend on plugin models. Providers implement:

```ruby
.applies_to?(chat_session:)       # => true / false
.prepare!(chat_session:)          # => Pathname used as the agent working directory
.finalize!(chat_session:)         # commit, merge, or otherwise persist the turn
```

The first applicable provider prepares the checkout before agent invocation.
Core calls that same provider's finalizer before ending the turn and promoting
a queued message, so two turns from one chat cannot overtake persistence.
Finalizers should surface recoverable conflicts in the chat and return; an
unexpected finalization failure is logged and posted as a system message.

## `chat_turn_lifecycle`

Plugins whose agents need custom turn admission, serialization, or invocation
context can own those decisions without adding plugin vocabulary or model
checks to `ChatTurnJob`. Providers implement:

```ruby
.applies_to?(chat_session:, user_message:) # => true / false
.new(chat_session:, user_message:)
#admission                              # => {} or queue/outcome/message keys
#context                                # => chat-like invocation context
#synchronize { ... }                    # runs the turn under plugin locking
#isolated_workspace?                    # skips host repository credentials
```

The first applicable provider owns the turn. Core still owns the generic chat
invocation loop, message serialization, workspace transport, and lifecycle
event ordering. An admission outcome must include its user-facing `message`;
that copy belongs to the provider that made the decision.

## `chat_payload_contributor`

The chat payload is one JSON document the chat page reads, and three of its
top-level keys belonged to plugins rather than core: `whiteboard`
(whiteboard), `preview_panels` (mockups), and `video_walkthroughs`.
Core built all of them inline, so it knew those models and their
serialization.

```ruby
.chat_payload(chat_session:, context:) # => { key => value }
.chat_payload_paths(chat_session:)     # => { key => "/api/..." }  (optional)
.chat_payload_counts(chat_session:)    # => { key => Integer }     (optional)
```

`context` carries what the host resolved for the request -- `:params`, so a
contributor can honour a query flag it owns (whiteboard only serializes
the full scene when `include_whiteboard` is present, because the scene is
large), and `:ssl`, which mockups needs for panel URLs. It is a hash so
new host context does not change every provider's signature.

Paths merge into `paths`, counts merge into `chat` -- both where the page
already reads them. Counts are returned as integers rather than merged into
core's single counts query: one indexed COUNT per contributor beats letting
plugins template SQL into a core statement. A contributor that would overwrite
a key core already set raises `ChatPayloadContributions::KeyConflict` instead
of silently winning.

## `chat_turn_finalizer`

Runs plugin-owned finalization after an agent turn and before the chat releases
its serialization lock:

```ruby
.after_chat_turn(chat_session:, user_message:, turn_succeeded:) # => void
```

`turn_succeeded` is true only after the provider completed successfully and no
stop request cancelled the turn. Finalizers that preserve workspace state may
run regardless; finalizers that publish the assistant's answer must require a
successful turn so they never expose partial output from a failure or
cancellation.

The host catches each provider failure, records an actionable system message,
and continues releasing the turn lock. The Coworkers plugin uses this hook to
commit and push Phase 1 home-branch workspace changes. A later branch-lifecycle
provider can replace that implementation without moving persistence logic into
the generic chat job.

## `workspace_tab`

### External frontend bundles

An installed plugin outside this repository may ship a prebuilt ESM frontend
without rebuilding core. Declare paths relative to the plugin root:

```ruby
frontend bundle: "dist/frontend/plugin.js", css: "dist/frontend/plugin.css"
```

Run `bin/build-plugin-frontend <plugin-dir>` in a Syrus checkout to build the
conventional `frontend/entry.tsx` entry. It emits `dist/frontend/plugin.js`,
optional `plugin.css`, and `manifest.json` containing the declaration above.
The entry registers components with `registerPluginContribution` from
`@syrus/plugin-sdk`.

The frontend host contract consists only of `react` (including
`react/jsx-runtime`), `react-dom` (including `react-dom/client`),
`@tanstack/react-query`, `i18next`, `react-i18next`, and
`@syrus/plugin-sdk`. Plugin builds must externalize these imports so the host
and plugin share one runtime instance. All other dependencies belong in the
plugin bundle. External CSS is likewise plugin-owned; core does not compile a
plugin's Tailwind classes.

Only enabled, healthy plugins are advertised or served. Asset URLs carry a
content hash and are immutable-cacheable. The browser loads external bundles
before rendering and skips a bundle that throws, leaving the rest of the app
available.

Lets a plugin add a tab to the chat sidebar's workspace panel, generalizing
what used to be a hardcoded closed union (`WorkspaceTab` in
`app/frontend/routes/chat/workspaceTabs.ts`, with a hardcoded render branch
per tab in `WorkspacePanels.tsx`).

**Design decision: declarative metadata + core glob discovery, not
plugin-owned rendering code.** Two shapes were considered for this extension
point:

- Option A — a plugin ships its own frontend rendering code, discovered by
  the frontend build from a `plugins/*/app/frontend/...` convention.
- Option B — a plugin only supplies declarative tab metadata (id, label,
  component tag) plus a fixed `renderer_type`-style dispatch, mirroring
  `:artifact_renderer`'s fixed `VALID_RENDERER_TYPES` list — rendering itself
  stays in core.

`:artifact_renderer` already answered this question one way (Option B, fixed
`renderer_type`) for a narrower problem: rendering a structured JSON payload
as one of a handful of known shapes (ERD, diff, table). A workspace tab is a
different problem — the concrete case this Epic exists to eventually migrate
is the whiteboard, a fully bespoke interactive Excalidraw canvas with its own
state, save/load, snapshotting, and fullscreen behavior. No fixed
`renderer_type` enum could stretch to cover that without either baking
whiteboard-specific rendering into core forever (defeating the point of
pluginizing it) or growing a new `renderer_type` for every future tab shape,
which is really Option A with extra ceremony.

So `:workspace_tab` follows `:admin_page`'s pattern instead (Option A, but
with the build tooling this codebase already has, not new tooling): a plugin
supplies declarative tab metadata via `Syrus::Plugin::WorkspaceTab`, and its
own React component, discovered by
`app/frontend/pluginWorkspaceTabs.tsx`'s `import.meta.glob("../../plugins/*/app/frontend/workspaceTabs/*.tsx")`
— the same `import.meta.glob` convention `app/frontend/pluginAdminPages.tsx`
already uses for admin pages. This was not new build-tooling to invent; it
was already proven for admin pages before this extension point existed.
Rendering is fully owned by the plugin's component (a real Excalidraw canvas,
in the whiteboard-migration Job this Epic sets up), while `.workspace_tabs`
metadata stays declarative so the core tab bar (id, label, ordering,
visibility) doesn't need to know anything about what's inside the tab.

Include `Syrus::Plugin::WorkspaceTab` and implement the class methods:

| Method | Signature | Description |
|---|---|---|
| `workspace_tabs` | `() → Array<Hash>` or `(chat_session) → Array<Hash>` | Tab metadata: `id` (unique across all plugins — see collision guard below; conventionally prefixed `"<plugin_name>."`, checked by `spec/lib/syrus/plugin_workspace_tab_contract_spec.rb`), `label` (fallback string), `label_key` (`"<i18n_namespace>:<key>"`), `component` (frontend component key, matching a `frontend.workspace_tabs` manifest entry), optional `order` (default `0`), optional `closable` (`true` lets the user dismiss that plugin tab for the current chat view; omitted/false keeps the tab fixed), and optional `data` for plugin-specific JSON context passed through to the frontend tab. |
| `available_for?` | `(chat_session) → bool` | Optional per-chat visibility gate. Defaults to always available. |

```ruby
class MyPlugin::WorkspaceTabs
  include Syrus::Plugin::WorkspaceTab

  def self.workspace_tabs(chat_session = nil)
    [ { id: "my_plugin.status", label: "Status", label_key: "my_plugin:tab_status",
        component: "my_plugin/StatusTab", order: 100, closable: true,
        data: { chat_id: chat_session&.id } } ]
  end

  def self.available_for?(chat_session) = chat_session.repository.present?
end

Syrus::PluginRegistry.register(
  default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
  name: "my_plugin", version: "1.0.0",
  frontend: {
    workspace_tabs: { "my_plugin/StatusTab" => "app/frontend/workspaceTabs/StatusTab.tsx" },
    i18n: [ "app/frontend/i18n/locales/*/my_plugin.json" ]
  },
  provides: { workspace_tab: MyPlugin::WorkspaceTabs }
)
```

`WorkspaceTabsPayload` resolves every enabled `:workspace_tab` provider's
`workspace_tabs` (filtered by `available_for?`, sorted by `order` then
`label`) into the chat payload's `workspace_tabs` array; `chat_payload` in
`app/controllers/concerns/chat_serialization.rb` includes it the same way it
already includes `preview_panels`. `Syrus::PluginRegistry.register` rejects a
second plugin registering a tab `id` already claimed by another plugin — the
same collision-guard pattern `:mcp_tool_set` uses for tool names — since two
tabs sharing an id would collide on the frontend's `plugin:<id>` React key
and tab-selection state.

On the frontend, `workspaceTabs.ts`'s `WorkspaceTab` union gained a
`PluginTab` variant (`` `plugin:${string}` ``, namespaced so a plugin's id
space can never collide with the fixed core tab names), the same shape
`PreviewTab` (`` `preview:${number}` ``) already established for preview
panels. `availableWorkspaceTabs()` appends one `plugin:<id>` entry per
payload `workspace_tabs` row; `WorkspacePanels.tsx` renders a tab button from
the declared `label`/`label_key` and, when active, lazily loads and mounts
the plugin's component via `pluginWorkspaceTabComponentFor`, passing the full
chat `payload` as a prop (a workspace tab renders inside one specific chat,
unlike a standalone admin route that derives its context from the URL).

**First real consumer: `whiteboard`.** The whiteboard migration (moving
the Excalidraw canvas tab, its 14 draw/move/delete/read/update/save/clear/load
MCP tools, and its REST endpoints out of core) landed as `plugins/whiteboard`,
confirming the design above end-to-end and surfacing a few things worth
recording:

- **The `Whiteboard`/`WhiteboardSnapshot` models stayed in core** (`app/models/`),
  unrenamed. `Syrus::PluginModelNamespaceChecker` only requires namespacing for
  `ApplicationRecord` subclasses that physically live under `plugins/*/app/models/`
  — a plugin is free to depend on a core model it doesn't own, same as
  `mockups`' `ChatToolSet`/`ScratchDirectory` already depend on the core
  `PreviewPanel` model. Moving the model itself (rename + table migration) was a much
  larger, riskier change for no behavioral gain here, since `chat_session.whiteboard`/
  `chat_session.whiteboard_snapshots` association method names didn't need to change.
- **Fullscreen has no core hook, and doesn't need one.** The whiteboard tab's
  "fullscreen" affordance used to be a Chat.tsx-owned layout shift (hide the
  chat column and tab bar, resize the grid). `PluginWorkspaceTabProps` only
  hands a component `payload: ChatPayload` — no fullscreen prop/callback. Since
  Option A means the plugin owns its own rendering, `WhiteboardTab.tsx` now
  implements fullscreen entirely itself: local `useState`, a `document.body`
  portal (`ReactDOM.createPortal`) covering the viewport, and its own Escape-key
  listener. No core extension-point change was needed — a plugin tab can
  already do anything a normal React component can from inside `<Suspense>`.
- **The chat payload's `whiteboard` scene field needed no extension-point
  change either.** `PluginWorkspaceTabProps.payload` is the *full* `ChatPayload`,
  so a plugin tab can already read whatever core fields it needs (here,
  `payload.whiteboard` and `payload.paths.app_whiteboard_path`, both unchanged) —
  there's no need for a separate "per-tab data channel" on the extension point.
- **The "default active tab" heuristic became an explicit, documented core→plugin
  seam.** Before the migration, `defaultWorkspaceTab()` preferred `"whiteboard"`
  as the initial tab whenever the chat already had drawn content. That heuristic
  reads `payload.whiteboard` directly, so preserving it after the tab became
  plugin-owned meant `workspaceTabs.ts` now looks up the plugin tab by
  `component === "whiteboard/WhiteboardTab"` — a literal string naming one
  specific plugin's tab, called out with a comment at its definition. This is the
  one piece of real, acknowledged coupling the migration introduced; there's no
  generic "which tab should be the default" hook on `:workspace_tab` today.
- **Found and fixed a real bug in `PluginRouteDispatch`** (`app/controllers/concerns/plugin_route_dispatch.rb`):
  every existing plugin route (`linear_source`, `syrus_dev`, `tailscale`, ...)
  happened to have no path parameters, so nobody had hit the fact that
  `request.path_parameters.merge!(route.params)` mutates the hash in place
  without invalidating Rails' separately-memoized `request.params`. Whiteboard's
  routes (`:id`, `:chat_id`) were the first plugin routes to need path params,
  which surfaced it — `params[:id]` was arriving `nil` at the controller even
  though `request.path_parameters` looked correct. Fixed by using the
  `path_parameters=` setter, which does invalidate the memo.
- **`@excalidraw/excalidraw` stays a root `package.json` dependency.** There's
  no plugin-scoped frontend dependency mechanism in this codebase (Vite
  resolves from the single root `node_modules` regardless of which plugin
  folder imports a package), so this is a known, accepted gap rather than
  something this migration solved.

## Reading plugin settings

`config_schema` declares an operator settings form. `Syrus::PluginSettings`
reads it back:

```ruby
Syrus::PluginSettings.get("tailscale", :hostname)     # stored value, else the schema default
Syrus::PluginSettings.for("tailscale").present?(:auth_key)
Syrus::PluginSettings.for("tailscale").to_h           # every declared key, resolved
```

Resolution follows the schema entry's type:

| Type | Source |
|---|---|
| `:secret_env` | `ENV[env_var]` only — never stored in or read from the database, so a secret cannot be exfiltrated through the settings API |
| `:credential` | the saved credential name or id (optionally narrowed by `credential_type:`); the admin form offers a dropdown of active credentials, listed through the `list_credentials` ecosystem capability, and rejects values that do not match one |
| anything else | the operator's saved value, else the schema's `:default` |

The admin plugin page edits every non-`:secret_env` entry (`:string`, `:integer`, `:boolean`, `:credential`), coerces and validates by type and `required:`, and records each change that alters a value in `PluginConfigAuditEvent`.

A key the schema does not declare returns `nil` rather than reading a raw
column, so a typo fails at the call site instead of silently resolving to a
stale value. Read through this rather than reaching into
`PluginRecord#config["settings"]` directly: the raw row has no defaults applied
and no secret handling.

## `search_source`

For indexed entities opened by a numeric selector on a repository tab,
declare `def self.navigation_selector = { tab: "books", param: "book_id" }`
on the source. Go to can then recognize ordinary visits to
`/repositories/42/plugin/books?book_id=7`. The selector must be a positive
entity ID. The live source must return that exact path and the tab must
be available to the viewer. Unrelated search parameters are discarded.

The search subsystem stays core -- it serves chats, jobs, epics, logs, and
browser errors, and the plugin registry has no business owning a database. But
both of its extension seams were closed: `SyrusSearchDatabaseTasks::REQUIRED_TABLE_SQL`
was a frozen constant, and `SearchController`'s `TYPES` and dispatch tables were
hardcoded, so a plugin could neither create an FTS table nor put a result in
front of anyone.

A provider declares the tables it owns:

```ruby
def self.search_tables
  { "my_plugin_fts" => <<~SQL }
    CREATE VIRTUAL TABLE IF NOT EXISTS my_plugin_fts
    USING fts5(title, body, my_thing_id UNINDEXED, user_id UNINDEXED,
               tokenize = 'porter unicode61')
  SQL
end
```

`bin/rails syrus:prepare_search` creates them alongside the built-ins. A plugin
may not redefine a built-in table; the collision is logged and ignored.

Optionally, an idempotent backfill hook. Global Search calls it after the host
plugin is enabled and after a table is created or rebuilt by
`syrus:prepare_search`, so it must be safe to run repeatedly. Without one, a
drifted table is left alone and the drift is logged, because losing rows Syrus
cannot rebuild is worse than running on a stale schema:

```ruby
def self.backfill_search_table(name) = MyPlugin::Index.rebuild!
```

The older name remains supported as an alias for the same semantics:

```ruby
def self.rebuild_search_table(name) = MyPlugin::Index.rebuild!
```

The host plugin itself uses the same provider point for maintenance backfills
of built-in search tables:

```ruby
def self.index_job(job) = MyPlugin::JobIndex.upsert(job)
def self.index_epic(epic) = MyPlugin::EpicIndex.upsert(epic)
```

To also appear in global search, a provider declares a result type:

| Method | Purpose |
|---|---|
| `.search_type` | The type name, e.g. `"my_thing"` |
| `.search_type_label` | Optional selectable type label, e.g. `"My Things"`; defaults to a humanized plural of `.search_type` |
| `.filter_subject` | The `Filters` subject its chips resolve against |
| `.row_id_key` | Which key in a row holds the record id |
| `.search_rows(query:, user:, limit:)` | Ranked rows from the FTS table |
| `.filtered_scope(ids:, tree:, user:)` | Scope used to apply FilterBar chips |
| `.result_json(row:, user:)` | The serialized result |

Plugin types sort after the built-ins, so `type_order` stays meaningful, and
they disappear when the plugin is disabled.

## `workflow_kinds`

`Workflow::TriggerKind::ENTRIES`, `Step::Kind::ENTRIES` and `Job::KINDS` were
frozen array literals, so a plugin could not describe its own workflow at all:
a subsystem with its own trigger kind, step handlers, and Job kind had to be
core by construction, whatever else it was.

```ruby
# app/services/my_plugin/workflow_kinds.rb
module MyPlugin
  class WorkflowKinds
    include Syrus::Plugin::WorkflowKinds

    def self.trigger_kinds
      [ { kind: "my_plugin_sweep", template: "MyPluginSweep", label: "Plugin sweep",
          style: "bg-amber-100 text-amber-700", retry_label: nil,
          feedback_kind: nil, runtime_role: "infrastructure" } ]
    end

    def self.step_kinds
      [ { kind: "my_plugin_run", handler: "MyPluginRun", label: "Plugin run",
          style: "bg-amber-100 text-amber-700", agentic: true,
          agent_role: AgentRole::AGENT_INSIGHT } ]
    end

    # Optional: a Job kind of the plugin's own. `infrastructure` keeps it out
    # of the operator's user-facing Job lists; `issueless` says the Job never
    # carries a GitHub issue number.
    def self.job_kinds
      [ { kind: "my_plugin_sweep", infrastructure: true, issueless: true } ]
    end

    # Optional: the WorkDefinition (retry/lock/landing policy) for the kind.
    def self.work_definitions
      [ MyPlugin::WorkDefinition ]
    end
  end
end
```

A step kind that shells out to a tool of the plugin's own declares it as
`worker_checks: [ { name: "my_tool", command: %w[my-tool --version] } ]`.
Every worker runs the command at boot as part of its environment smoke checks
(`WorkerEnvironmentSmoke`), and a worker where it fails is not chosen for the
step kind -- the step waits for a worker that passes instead of failing on one
that lacks the tool. The command must exit promptly and change nothing; it runs
like a prepare command, with the prepare environment. The Browser plugin's
visual review steps declare `playwright-mcp --version` this way. An agent
provider names its CLI the same way through the optional
`.worker_environment_check` class method (`%w[claude --version]`), which makes
every agentic step on that provider require the check `agent_cli_<provider_key>`.

Plugin step handlers declare recovery on `Syrus::Host::StepBase`. Declarations
are frozen data: they describe policy but do not execute it. A per-code rule on
a subclass narrows an inherited rule, while `recovery_for` returns
`UNDECLARED` when neither the handler, a family module, nor the base class has
declared that problem.

```ruby
module MyPlugin::PublicationStep
  extend Syrus::Host::StepBase::RecoveryDeclarations
  recovery_family

  recovers_scope :run, retryable: true, with: :retry_step
  recovery_uses :git, :github_api
end

class MyPlugin::Publish < Syrus::Host::StepBase
  include MyPlugin::PublicationStep

  recovers :branch_diverged,
           with: :branch,
           automatic: false,
           session: :fresh,
           target: :branch_head,
           guidance: :required,
           copy: { title: "Repair the published branch" }
end
```

Only `Syrus::Host::StepBase` and modules marked with `recovery_family` may use
`recovers_scope`; concrete handlers must name each code they narrow.
`recovery_uses` accepts `:git`, `:github_api`, and `:prepare`, allowing recovery
coverage to account for failures introduced by those capabilities. Keep
`copy` to frozen presentation data; do not put callables or recovery effects in
a declaration.

A plugin-owned `WorkDefinition` subclasses `WorkDefinitions::Base` and sets
`self.plugin` to the plugin name. Naming it here is both what autoloads it into
`WorkDefinitions.registry` and what takes it back out when the plugin is
disabled -- so the registry never holds a definition pointing at a trigger kind
that no longer exists.

`scope` describes what the work is about; `lock_scope` describes which shared
mutex key the WorkUnit should take. `lock_scope` defaults to `scope`, so
existing `job`, `epic`, and `repository` definitions keep their historical
serialization unless they opt out. Repository-scoped read-only sweeps should
not inherit the bare `repository:<id>` mutex, because that key also blocks
landing work. Declare `self.lock_scope = "none"` and add a plugin-specific
lock key from `lock_keys_for` when the plugin only needs to prevent duplicate
runs of its own kind, for example:

```ruby
class MyPlugin::WorkDefinition < WorkDefinitions::Base
  self.plugin = "my_plugin"
  self.kind = "my_plugin_sweep"
  self.workflow_trigger_kind = "my_plugin_sweep"
  self.runtime_role = "infrastructure"
  self.scope = "repository"
  self.lock_scope = "none"

  def lock_conflicts_enforced? = true

  def lock_keys_for(job:, member_jobs:, artifacts: {}, **)
    super.tap do |keys|
      keys << "my_plugin_sweep:repository:#{job.repository_id}" if job.repository_id.present?
    end.uniq
  end
end
```

Use the inherited `lock_scope` when the work really must exclude other work at
that subject granularity. Use a plugin-specific key for narrower duplicate
guards. Do not take the bare repository mutex for read-only synthesis,
inspection, reporting, or maintenance sweeps merely because their subject is a
repository.

Attribute hashes take the same shape as the built-in literals, so the entry
`Data` classes stay the single description of what a kind is. Every method is
optional -- contribute only trigger kinds, or only step kinds, or only a Job
kind.

**A plugin may not redefine a built-in kind.** Core keeps its own and the
collision is logged, because workflow behavior that depends on plugin load
order is worse than a rejected registration. Two plugins claiming the same new
kind is rejected the same way. A provider that raises is skipped rather than
taking the whole table down with it.

Disabling the plugin removes its kinds. The merged table is cached and keyed on
`Syrus::PluginRegistry.generation`, which is bumped by registration, reset, and
any `PluginRecord` commit -- so enable and disable take effect on the next read
with no staleness window, and hot paths like label rendering and step dispatch
do not re-merge on every call.

## Owning rows on core records

A plugin whose rows hang off a core record (test results per Run, suggestions
per Repository) used to inject the association onto the core model:

```ruby
Repository.has_many :test_identities, class_name: "TestInsights::TestIdentity",
                    dependent: :destroy
```

Don't. It makes a plugin mutate a core class, makes
`Repository.reflect_on_all_associations` depend on which gems are installed,
and cannot be undone — which is why those injections carried a
`reflect_on_association` guard. Two pieces replace it.

**Reaching the rows: a scope on the plugin's own model.**

```ruby
scope :for_repository, ->(repository) { where(repository_id: repository.id) }
```

Note the direction. A plugin can always join *upward* — its table
`belongs_to` a core one — so `TestRun.joins(run: { step: :workflow })` works.
It cannot join *downward* from a core model without the injected association,
so a query like `job.workflows.joins(steps: { runs: :test_runs })` has to be
inverted to start from the plugin's own table.

**Cleaning up: a `Syrus::DataCleanup` registration.**

```ruby
Syrus::Installer.define("test_insights:data_cleanup") do |scope|
  scope.effect("repository test identities") do
    Syrus::DataCleanup.register("Repository", "test_insights.test_identities") do |repository|
      TestInsights::TestIdentity.for_repository(repository).find_each(&:destroy)
    end
  end
end
```

Core models include `PluginDataCleanup`, which runs these in `before_destroy`
— the same point `dependent: :destroy` ran, so cleanup is inside the destroy's
transaction.

Register these **without** a `plugin:` scope, unlike every other install.
Disabling a plugin hides a feature; it does not delete the rows, and those rows
still have to go when their parent does. Enablement gates behaviour;
installation gates ownership, and cleanup is ownership. This is also why it is
not a `:domain_subscriber` — those are enabled-filtered.

## Hosting a point for other plugins

Extension points are not a fixed list in core. A plugin declares the points it
hosts, and contributions name them qualified with the host:

```ruby
# test_insights: I offer a parser point
Syrus::PluginRegistry.register(
  name: "test_insights", default_enabled: true, disableable: true,
  experimental: false, requires_syrus: nil, hosts: [ :parser ], ...
)
Syrus::PluginRegistry.providers_for("test_insights:parser")

# ruby: I contribute one
provides: { "test_insights:parser" => Ruby::RspecParser }
```

Core's own points are simply the ones the kernel hosts, and stay unqualified.

Chat search results can be decorated through the core
`:chat_identity_provider` point. A provider's
`chat_status_contributions(chat_sessions:, user:)` returns a hash keyed by chat
session id; a `badges` array in each contribution appears in global search,
chat search, and the `search_chats` agent tool. Core supplies the whole result
page in one call so providers can perform one batched lookup. Use
`Filters.register_chips(subject: :chat_message, chips: ...)` separately when
the plugin also owns a chat-only search filter; the returned teardown removes
those chips when the plugin is disabled.

Plugins can narrow which repositories contribute the automatic repository
default for a new ordinary chat through the core `:repository_filter` point.
A provider includes `Syrus::Plugin::RepositoryFilter` and implements
`.apply(scope:, user:)`, returning an `ActiveRecord::Relation` narrowed from
the supplied accessible-repository scope. Multiple providers compose in
registration order, with each receiving the preceding provider's relation.
The same point also filters the general Repositories index. It must not change
repository authorization, explicit repository selection, or repository active
state.

A qualified point resolves only while its host is **registered, enabled, and
actually declares it** — otherwise `"<plugin>:<anything>"` would silently
resolve and the declared surface would stop meaning anything. A disabled host
yields `[]` rather than raising, so asking about a disabled plugin's point is
not an error.

**A contributor must not load the host's constants.** That is the difference
between an optional hook and a hard dependency. `ruby` contributes a test
parser but must work perfectly well with `test_insights` uninstalled, so it
does not `include TestInsights::Parser` — the interface module documents the
contract and contributors duck-type it. The qualified string is deliberately a
*weak* reference: it names the host without depending on it. Declare
`optionally_depends_on: [ "<host>" ]` to record the relationship in the
dependency graph without making it required.

Core does not enforce an interface on a plugin-hosted point; its shape is the
host's business, and the host validates its own contributors at call time.

## Installation effects

Plugin contributions are *installed*, not polled for. An installer performs the
install and hands back the teardown; disabling or unloading the plugin runs
those teardowns in reverse order, so a dependent unwinds before whatever it was
built on.

```ruby
Syrus::Installer.define("kinds:trigger_kinds") do |scope|
  scope.effect("trigger_kinds") do
    entries = plugin_entries
    installed.concat(entries)
    -> { entries.each { |entry| installed.delete(entry) } }   # the teardown
  end
end
```

`Syrus::EffectScope` records the teardowns; `scope.child(label:)` nests, so a
contribution to a plugin-hosted extension point dies with either side. A
teardown that raises is logged and the rest still run — a half-disposed scope
is worse than a logged error, because the next install stacks on the remains.
Returning something that is neither callable nor `nil` raises: a silently
missing teardown is invisible until a disable fails to take effect.

### Two lifetimes, one mechanism

`Syrus::Plugin::EffectRegistry` shares the same `EffectScope` underneath but is
deliberately *not* the same lifetime, and the two should not be merged:

| | disposed when |
|---|---|
| installs (`Syrus::Installer`) | the active plugin set moves — what is installed must match what is enabled |
| lifecycle (`Callbacks#effect`) | that plugin's own `on_disable`/`on_shutdown`, or a failed `on_boot`/`on_enable` |

A lifecycle effect is registered while the plugin *runs* — `tailscale` does
`effect { HostAllowlist.clear }` after syncing an allowlist. Folding those into
the installer's scope would tear down a running daemon every time some
unrelated plugin was enabled, since that bumps the generation the installer
keys on. `Callbacks#effect` also takes a bare cleanup rather than returning one
from an install, because at those call sites the thing has already happened;
`EffectScope#add_teardown` is that shape.

`Syrus::Installer.sync!` keeps what is installed matching what is enabled. It
is a plain integer compare on `PluginRegistry.generation` — safe to call on
hot read paths. Same-process enable/disable bumps the generation directly; a
disable performed in *another* process is picked up when the plugin-record
cache expires and the enabled set turns out to have changed. That matters
because Syrus runs web pods, worker pods, MCP sidecars and `rails runner` as
separate processes, so an install performed in one cannot be disposed by an
admin click served by another.

Modelled on Cordis's `effect(execute) -> Disposable` (the kernel under DeepSeek
Harness), with one deliberate difference: Cordis is a single long-lived process
where a plugin mounts once, while ours re-applies per process when the plugin
set moves — `useEffect` with a dependency rather than a fiber mount.

## `memory_store`

The durable facts an agent carries between runs. This was `ChatMemory` plus
nine MCP tools plus seven prompt injection sites, all core, which made
"remember things" a fixed part of what Syrus is rather than a choice.

Memory stores use capability-family contract version 1. Memory is **swappable,
not merely optional**: a provider declares only the operations it supports,
core discovers those declarations, and unsupported operations use documented
safe absent values. A narrow hosted store is therefore a valid provider; it
does not need to imitate the bundled store.

```ruby
# app/services/my_plugin/store.rb
module MyPlugin
  class Store
    include Syrus::Plugin::MemoryStore

    def self.key = :my_memory
    def self.display_name = "My memory"

    # Memory context appended to an implementing agent's prompt.
    def self.prompt_context(context) = "..."

    # Pinned-context lines for a chat's system prompt, within the caller's
    # remaining byte budget.
    def self.chat_context_lines(context) = [ "  - ..." ]

    # The "how to use memory" section of the chat system prompt. The tool
    # names belong to whoever provides the tools, so the copy does too.
    def self.chat_instructions(context) = "## Memory\n..."
  end
end

syrus_plugin "my_plugin" do
  provides memory_store: "MyPlugin::Store", key: :my_memory,
    provisional: %i[prompt_context chat_context_lines chat_instructions]
end
```

The provisional prompt/chat/reviewer capabilities are `prompt_context`,
`chat_context_lines`, `chat_instructions`, and `selected_review_memories`.
The data-management capabilities are `selective_deletion` and `user_purge`.
Portable `backup_export` and `backup_import` are provisional declarations.
Core wraps exported records in the versioned, checksummed
`syrus.memory-backup` JSONL envelope and fully validates a bounded input stream
before dispatching an import. Import providers receive an enumerator of
validated portable records, an explicit `skip`, `overwrite`, or `fail`
conflict policy, and a dry-run flag. All memory-store capabilities remain
provisional while `agent_memory` is their only independent in-tree
implementation. Do not declare a capability until the provider implements its
method.

`Syrus::Host::Memory.contract_version`, `.capabilities`, and
`.capability_available?` provide discovery. Operation helpers return empty
strings/arrays, `nil`, or `false` as appropriate when unsupported or when a
provider fails. Run `it_behaves_like "a valid memory_store provider"` from
`syrus/plugin/test_kit`; boot conformance also withholds a provider that omits
a declared method or has the wrong one-context-argument signature.

The bundled `agent_memory` plugin is the full reference implementation for the
current prompt, chat, reviewer-selection, portable backup, selective-deletion,
and per-user purge surface. Portable memory backup is per-user interchange,
not a whole-instance Local Backups snapshot: credentials, database ids, audit
rows, soft-deleted entries, and other installation state are excluded. The tools
(`write_memory`, `read_memory`, `search_memories`, `list_memories`,
`delete_memory`, `publish_memory`, `unpublish_memory`,
`admin_read_memory_audit_history`) come from its own `mcp_tool_set` and
`chat_mcp_tool_set`, not from core's registry — so disabling the plugin
removes them from the advertised set rather than leaving tools that fail when
called. On the workflow surface, adversarial and visual review agents get the
read-only memory tools (`read_memory`, `search_memories`, and
`list_memories`) but do not get `write_memory` or `delete_memory`; reviewer
runs are critics, not durable memory authors.

## `domain_subscriber`

Every other extension point lets a plugin contribute behavior when core asks
for it. This one lets a plugin *observe*.

Without it, a subsystem that must react to a Job closing or a grader finishing
can only live in core, because the only mechanism is an Active Record callback
on a core model -- and a plugin monkey-patching a callback onto `Job` is not a
boundary.

```ruby
# app/services/my_plugin/subscribers.rb
module MyPlugin
  class Subscribers
    include Syrus::Plugin::DomainSubscriber

    def self.subscriptions
      { "job.closed" => :on_job_closed }
    end

    def self.on_job_closed(event)
      return unless event[:closure_reason] == "pr_merged"

      MyPlugin::Tally.record!(job_id: event[:job_id])
    end
  end
end
```

Core publishes from explicit call sites -- `Syrus::Events.publish(...)` written
where the decision is made -- rather than from model callbacks, so the catalog
is greppable rather than emergent. Core event names are declared in
`Syrus::Events::EVENTS`; plugin-specific event names are declared with the
plugin manifest's `events` DSL. Publishing an undeclared name raises.

| Event | Delivery | Payload highlights |
|---|---|---|
| `job.created`, `job.closed`, `job.approved` | async | `job_id`, `repository_id`, `kind`, `state`, `closure_reason`, `epic_id` |
| `job.state_changed` | async | the above plus `previous_state` |
| `workflow.started`, `workflow.finished` | async | `workflow_id`, `job_id`, `trigger_kind`, `state` |
| `run.finished` | async | `run_id`, `job_id`, `state` |
| `step.grader.completed` | **inline** | `run_id`, `grader_name`, `parser`, `output_path`, `workspace_path` |
| `step.command.completed` | **inline** | `run_id`, `step_kind`, `label` |
| `repository.created`, `repository.archived`, `repository.destroyed` | async | `repository_id`, `slug` |

**Delivery modes.** `:async` (the default) enqueues `DomainEventJob` onto the
subscribing plugin's `home_queue`, one job per subscriber so a slow or failing
one cannot delay the others. `:inline` runs synchronously inside the publishing
call, for subscribers that need something which will not survive the turn --
`step.grader.completed` carries a path inside a workflow workspace that is torn
down when the workflow reaches a terminal state, so a subscriber has to read it
now or not at all.

**A subscriber failure never fails the publisher.** Both modes log and continue.
Async delivery also drops the event if the plugin was disabled or went
`degraded` between publish and delivery, since a plugin that is off should not
be running behavior.

**Payloads are plain data** -- ids, strings, numbers, and nested hashes or
arrays of those, never Active Record objects. That keeps subscribers off core
model internals and lets an event survive serialization onto a queue. Events are
published from `after_*_commit` hooks, so a subscriber never observes a state
that a rollback undoes.

## `ui_slot`

Admin pages, sidebar pages, and repo-page tabs each give a plugin a whole page.
`ui_slot` gives it a section of an existing core page — a dashboard notice, a
build-cache card on the job detail page, a test-run panel on the job detail
page, or an action in a workflow card.

Without it, a feature that reads as part of a core page can only be extracted by
promoting it to its own tab, which changes the product to fit the plugin
boundary rather than the other way round.

Providers expose one method:

```ruby
# app/services/my_plugin/ui_slots.rb
module MyPlugin
  class UiSlots
    include Syrus::Plugin::UiSlot

    def self.ui_slots(slot:, context:)
      return [] unless slot == "repository.detail"
      return [] if context[:repository].archived?

      [ { id: "my_plugin.panel", component: "my_plugin/MyPanel", order: 30 } ]
    end
  end
end
```

`slot` is one of `Syrus::Plugin::UiSlot::SLOTS` — declared rather than free-form
so a typo fails loudly instead of rendering nowhere:

| Slot | Context |
|---|---|
| `dashboard.jobs.notice` | `{ user:, subject:, view:, active_smart_folder:, active_repositories_scope: }` |
| `settings.notifications` | `{ user: }` |
| `repository.detail` | `{ repository:, user: }` |
| `job.detail` | `{ job:, user: }` |
| `job.detail.tab` | `{ job:, user: }` |
| `job.workflow.actions` | `{ job:, user: }` for resolution; each rendered component also receives `workflow` from the workflow card |

Visibility is per record, like `repo_page_tab` and unlike `admin_page`: the
provider is called with the host page's context and returns `[]` to render
nothing.

Dashboard panels are cached with the stable dashboard chrome by default. Set
`cacheable: false` on a panel whose props contain counts or other rapidly
changing values; those panels are rebuilt on every chrome request. Other slots
currently ignore this hint.

Most slots render panels inline in the order returned by
`App::UiSlotsPayload`. `job.detail.tab` renders each panel as a tab, so those
panels also need `key` and either `label` or `label_key`. `job.workflow.actions`
renders inside every workflow card action row; keep contributions button-sized
and rely on the rendered `workflow` prop for per-workflow behavior.

Frontend components live in `plugins/<name>/app/frontend/ui_slots/*.tsx` (a
distinct glob from `routes/` and `repo_tabs/` so component keys cannot
collide) and are addressed as `<plugin_dir>/<Component>`. The host page fetches
the resolved panel list in its own payload — `App::UiSlotsPayload.panels_for` —
and renders it with `<PluginUiSlot panels={...} props={...} />`. A panel whose
component is missing from the bundle is skipped rather than throwing, so a
stale server-side registration cannot blank the page around it.

## `:slug_type`

Slug type providers define canonical display refs that the backend can resolve
without hardcoding every prefix at each call site. Core registers providers for
`JOB-<id>`, `EPIC-<number>`, `CHAT-<id>`, and `WF-<id>`.

Providers include `Syrus::Plugin::SlugType` and implement:

- `prefix` — the uppercase ref prefix, without the dash.
- `display_label` — human-readable type label.
- `record_for(id, user:)` — access-aware lookup. Return `nil` for both missing
  and inaccessible records so callers do not leak private details.
- `web_path(record)` — the in-app path used by `/s/:slug` and root-level
  slug redirects such as `/JOB-<id>`.
- Optional `api_preview_path(record)`, `copyable?`, `preview_available?`,
  `linkable?`, `client_path(id)`, `linkifies_generated_text?`,
  `mobile_interaction_hints`, `id_pattern`, and `type_key`.

The app bootstrap payload exposes a safe client registry derived from these
providers under `slug_refs.types`. The frontend linkifier uses that payload,
not hardcoded prefix branches, to decide whether generated text should become
a link, a copyable control, a preview trigger, or plain text. Registered
copyable refs get a copy affordance by default; a provider can opt out with
`copyable?`.

`GET /api/v1/app/slug_refs/:slug` and its `/api/v1/app/slugs/:slug` alias use
the registry to return canonical metadata for app and mobile clients. `/s/:slug`
and root-level slug refs use the same resolver for browser redirects and return
a generic 404 for unknown, malformed, missing, or inaccessible refs.

## Slug hover preview cards

Core's `SlugReferenceCard` (`app/frontend/components/SlugHoverCard.tsx`, with
`SlugHoverCard` kept as a compatibility export) renders a rich hover/click
preview popup for registered references linkified by `linkifySlugs.tsx`.
`JOB`/`EPIC`/`CHAT`/`WF` are core slug types and render core preview components
directly; plugin-owned reference kinds become linkifiable by registering the
`:slug_type` provider above. Frontend preview-card components still use file
discovery so adding a visual card does not require duplicating React component
registration data in Ruby.

Workflow previews show the workflow type and state plus a compact ordered step
list. They retain the active or literal final step, prioritize recent failures
and warnings, show no more than seven actual steps, and mark omitted ranges
with ellipses. Their step names and statuses use the same projection as the Job
workflow detail, including `warning` for accepted grader failures.

- The plugin drops its card component at
  `plugins/<name>/app/frontend/slugPreviewCards/<PREFIX>.<Component>.tsx` —
  the leading `<PREFIX>` segment (e.g. `DOC`) names the registered slug prefix
  the card decorates. The file is discovered by
  `app/frontend/pluginSlugPreviewCards.tsx`'s
  `import.meta.glob("../../plugins/*/app/frontend/slugPreviewCards/*.tsx")`,
  which parses the prefix back out of each matched path with a regex (and
  correctly ignores `*.test.tsx` siblings, since a dotted `.test` segment
  doesn't match the single-segment-then-`.tsx` shape) — the same
  `import.meta.glob` convention `pluginWorkspaceTabs.tsx`/`pluginUiSlots.tsx`
  use — so core never imports plugin code directly and the plugin stays
  physically deletable (an absent prefix just resolves to `null`, rendering
  nothing extra). Discovery no longer makes a prefix linkifiable on its own:
  the matching backend `:slug_type` provider must also be present in the
  bootstrap registry.
- `SlugReferenceCard` carries **no** plugin-specific knowledge: it receives the
  registry entry selected by `linkifySlugs.tsx` and uses
  `pluginSlugPreviewCardComponentForPrefix(prefix)` only when a registered
  non-core prefix also has a discovered preview component. Data fetching, the
  lightweight preview endpoint/payload, and the card's own loading/empty/
  inaccessible states are owned entirely by the plugin. See `design_docs.md`'s
  "Slug Hover Preview" section for the concrete example.

## `grader_failure_summarizer`

Answers "what actually failed?" for a failed grader Step, so the repair agent
that runs next gets an exact, complete list instead of whatever the grader log
excerpt happened to include.

Consulted by `Steps::GraderCollect`, once per non-passing grader Step, after
every grader in the iteration has finished. That timing is the point: by then
the grader has already announced its test output and the owning plugin has
ingested it, so a summarizer reads its own structured records rather than
re-parsing a workspace file that may not be on this machine any more. Compare
Ecosystem `grader_diagnostics`, which runs inside the grader Step itself and therefore has
to parse files.

The returned lines are stored on the workflow's `grade_log_manifest` artifact
alongside the archived log (see the grade log archive in
`workflow_steps.md`) and rendered into the repair prompt ahead of the log, in
place of the log-derived preview. Core never parses or reformats them: which
parser applies and what counts as a test case belong to the plugin that owns
test results.

Include `Syrus::Plugin::GraderFailureSummarizer` and implement the class method:

| Method | Signature | Description |
|---|---|---|
| `summarize_grader_failure` | `(grader_step:, run:, grader_name:) → Array<String>\|nil` | Return the lines to show the repair agent, or `nil`/`[]` when this summarizer has nothing to say about that grader. Must not raise. |

Parameters:

- `grader_step` — the failed grader `Step`
- `run` — that grader's latest `Run`, for looking results up by run
- `grader_name` — grader name from Step details (e.g. `"rspec"`)

Keep it short. The lines travel in the workflow's artifacts column and are
rendered into a prompt, so this is a summary rather than a second copy of the
log; core caps it at `GraderLogArchive::SUMMARY_LINE_LIMIT` lines and
`SUMMARY_MAX_BYTES` bytes. Match on `grader_name` so one grader's results do
not get reported under another's.

```ruby
class MyPlugin::GraderFailureSummarizer
  include Syrus::Plugin::GraderFailureSummarizer

  def self.summarize_grader_failure(grader_step:, run:, grader_name:)
    return [] if run.nil?

    failures = MyPlugin::Result.where(run_id: run.id, grader_name: grader_name).failed
    return [] if failures.empty?

    [ "#{failures.size} check(s) failed. Every failure is listed below." ] +
      failures.map { |failure| "#{failure.path} - #{failure.message}" }
  rescue StandardError
    []
  end
end

Syrus::PluginRegistry.register(
  default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
  name: "my-plugin", version: "1.0.0",
  provides: { grader_failure_summarizer: MyPlugin::GraderFailureSummarizer }
)
```

## Centralized per-repo plugin detection (`RepoPluginDetector`)

Every extension point that needs to know "does this plugin apply to this
repo" used to answer that question independently — `Syrus::PreviewProviderResolver`
calling `detect?` on each provider, ``detect_prepare` capability` doing the same for
language plugins, `:mcp_tool_set` with its own `.available_for?(repo)`. Steps
run the same file-existence checks over and over, once per extension point,
per Step.

`RepoPluginDetector` centralizes this into a single computation per Run.
`Steps::Prepare` calls `RepoPluginDetector.for(workspace.path)` once, right
alongside `RepoPrepPlan.for`, and stores the result as the `detected_plugins`
Workflow artifact (see `config/syrus_docs/workflow_steps.md`). It reuses the
two extension points that already implement per-repo detection instead of
inventing a third mechanism:

- Every enabled ``detect_prepare` capability` plugin's `detect?(repo_path)` (a class
  method — language/platform plugins: `ruby`, `javascript`, `java`,
  `kotlin`, `python`, `go`).
- Every enabled `:preview_provider` plugin's `detect?(repo_path)` (an
  instance method — framework plugins that don't register their own
  ``detect_prepare` capability`, such as `syrus-rails` and `django`).

The result is the union of matching plugin manifest names (e.g.
`["ruby", "syrus-rails", "javascript"]`), computed fresh every Run rather than
cached on `Repository` — a repo's language mix can change over time (a
`Gemfile` added later, a plugin newly enabled), and the checks are cheap file
existence tests either interface already implements. Only currently-enabled
plugins are considered (`Syrus::PluginRegistry.all_plugins.select(&:enabled?)`),
so disabling a plugin instance-wide removes it from the detected set even if
its files still match.

Any Step in the same Run can read the result via `workflow.detected_plugins`
(an `Array<String>`, empty if `Steps::Prepare` hasn't run yet or found no
match) instead of re-deriving its own file-existence check — the intended
audience is extension points with no natural per-repo gate of their own, such
as ``prompt_context` capability` or a repository-scoped review-criteria provider. The Job
detail page's Workflows tab renders the set as a "Detected: …" line on each
workflow card.

## `repository_content_provider`

Repository content providers answer "what does this repository contain at
this revision?" without a workspace checkout. Core reads through
`RepositoryContent` -- reading `.syrus.yml` before a workflow is built,
listing skills and preview projects, rendering a Job's source -- and never
names a provider:

```ruby
content  = RepositoryContent.for(repository, user: user)
revision = content.resolve(repository.default_branch)   # max_age: 60 by default
blob     = content.read_if_present(revision, ".syrus.yml")
blob&.text
```

The contract is VCS-neutral. A *revision* is an opaque, immutable token whose
format belongs to the VCS (a git SHA, a Mercurial changeset hash, a Subversion
`branch@rev`); a *ref* is a movable name that `resolve` turns into one. Paths
are relative to the snapshot root. Content is bytes; `Blob#text` decodes.
Everything read at a revision is cached (trees, direct directory children,
blobs up to 256 KB, and confirmed absences); a ref resolution is reused for `max_age` seconds, and
`max_age: 0` always asks the authority.

Every enabled provider that claims a repository forms a chain: `:replica`
providers (local mirrors) first, `:upstream` providers (the hosting platform's
API) after. Errors decide what happens next:

| Error | Meaning | Chain |
| --- | --- | --- |
| `RepositoryContent::NotFound` | the revision is known and the path is not in it | stops; final answer |
| `RepositoryContent::UnknownRevision` | this provider does not know the ref or revision | next provider |
| `RepositoryContent::Unsupported` | this provider cannot do that operation | next provider |
| `RepositoryContent::Truncated` | an `Unsupported` carrying a partial answer (`#partial`) | next provider; display code may show the partial answer, flagged |
| `RepositoryContent::Unavailable` | could not ask: rate limit, outage, credentials | next provider |
| any other exception | treated as `Unavailable` | next provider |

When no provider serves a repository the chain raises
`RepositoryContent::NoProvider`, an `Unavailable`, and logs an error. Callers
must never read `Unavailable` as "the file does not exist" -- that mistake once
built workflows without their grade loop during a GitHub rate limit.

Implementations include `Syrus::Plugin::RepositoryContentProvider` and define
class methods `provider_key`, `display_name`, `role` (`:upstream` or
`:replica`), `available_for?(repository)` (cheap, no network -- the disable
guard calls it for every repository), and `build(repository:, user:)`, which
returns an instance or nil. Instances implement `resolve(ref, max_age:)`,
`tree(revision_id)`, `children(revision_id, path)`, `read(revision_id, path)`, and optionally
`workspace_files(revision_id, paths:, max_bytes:, last_modified:, history_limit:)`
(a single bounded provider operation returning `blobs`, `last_modified`, and
`history_incomplete` for workspace search),
`changes(base_id, head_id, patch:)` (three-dot: what `head` introduced since
its merge base with `base`), `refs(pattern:, max_age:)`,
`relation(base_id, head_id)`, `history(base_id, head_id)`,
`tree_sha(revision_id)`, and `divergence(base_id, head_id)`. Relation
describes `head` relative to `base` as `identical`, `ahead`, `behind`, or
`diverged`. History returns a `RepositoryContent::CommitHistory` (`commits`,
newest-first, plus `merge_base_id`) for the same three-dot range `changes`
diffs; a provider that cannot list every commit raises `Truncated` carrying
what it got, the same as `changes` does for GitHub's 300-file cap. `tree_sha`
answers a commit's root tree object id -- two revisions share one exactly
when they would produce identical content, which is how the landing path
recognizes an empty merge without diffing files itself. Divergence is the
numeric form of the same comparison `relation` makes: a
`RepositoryContent::Divergence` with `ahead` (commits `head` has that `base`
does not) and `behind` (commits `base` has that `head` does not) -- GitHub
compare's `ahead_by`/`behind_by`. `git_mirror` answers it from its
already-synchronized local bare mirror (`git rev-list --left-right --count`);
`github_host` answers it from GitHub's compare API. `CommitsBehindCalculator`
is the reference caller: it asks the provider chain first and falls back to a
local `RepositoryBareClone` only when no provider can answer. Replicas
refresh movable refs within `max_age`; `max_age: 0` requests a current
authoritative answer.

Upstream providers may also answer `upstream_source(repository:, user:)` with a
`RepositoryContent::Source` (`vcs`, `url`, `username`, `password`,
`expires_at`): where the repository lives and a credential to fetch it. Core
exposes it as `RepositoryContent.upstream_source_for(repository)`, which is how
a replica stays in sync without knowing which host it mirrors. The credential
is a secret: `Source#inspect` filters it, and it must never be logged,
persisted, or embedded in a URL.

Glob patterns passed to `RepositoryContent::Reader#tree`/`#files` use one core
dialect regardless of provider (`RepositoryContent::Glob`): `*` within a
segment including dotfiles, `**/` for any depth, `dir/**` for everything
below, `{a,b}` alternatives.

The plugin disable guard blocks disabling a content provider only for active
repositories it would leave with no provider at all.

Core specs stub content with `stub_repository_content(repository, files: {...})`
(`spec/support/repository_content.rb`), never through a provider plugin, so
provider plugins stay removable.

## `execution_backend`

### Stable backend contract and conformance kit

`Execution::Backend` is a versioned extension contract. The current version is
`Execution::Backend::CONTRACT_VERSION` (`1.0`). Implementations receive one
`Execution::Request` in `#run` and return a `ProcessRunner::Result`. They must
preserve mount access modes, enforce the named network profile, translate all
resource limits, and expose the MCP daemon at the endpoint in
`SYRUS_PERSISTENT_MCP_SOCKET`. Invalid request shapes raise
`Execution::Backend::InvalidRequest`. A provider may decline work from
`.available_for?`; the router tries the next provider and ultimately falls
back to `Execution::Local`.

Closed-source and in-tree backends run the public RSpec kit like this:

```ruby
require "execution/backend_test_kit"
Execution::BackendTestKit.define_examples(
  RSpec,
  adapter: ->(example) { MyBackendContractAdapter.new(example) }
)
```

The adapter implements `run(request)` and `fallback(request)`, plus four
behavior probes: `verify_mount_semantics!`, `verify_network_profile!`,
`verify_resource_limits!`, and `mcp_round_trip(payload)`. Probes must cross the
backend's real enforcement or transport boundary; copying values out of the
request is not conformance. In particular, the MCP probe must exchange bytes
with a listening Unix-socket daemon through the endpoint the backend exposes.
The kit owns the requests, malformed-request matrix, and assertions. Run the
resulting spec with the backend's normal RSpec command. A contract-version
change means the adapter and implementation must be reviewed before upgrading
Syrus.

Plugins can provide alternate process execution backends without making core
name a specific implementation. `ProcessRunner` builds an `Execution::Request`
from the same command, environment, mounts, network profile, timeout, callbacks,
and resource limits it uses for local subprocesses. Core asks enabled
`:execution_backend` providers whether they are `available_for?(request)` and
uses the first provider that accepts; if none do, it runs the request through
`Execution::Local`.

The bundled `container_execution` plugin is the first provider. It only accepts
grader requests when the plugin is enabled, a container image is configured (or
opt-in devcontainer resolution finds an image/build declaration), a
Docker CLI/transport is reachable from the worker, and every requested bind
source has an explicit worker-path to Docker-host-path mapping. It maps the
declared mounts/network/resource limits to Docker run flags, and otherwise lets
the core fallback keep local execution working.

## `workspace_git_transport`

A narrower sibling of `repository_content_provider`, for the one thing that
extension point deliberately does not cover: `git clone`/`git fetch` itself,
which the caller is git, not Syrus reading bytes. `WorkflowWorkspace`'s
initial clone and its existing-branch refetch, and `ChatWorkspace`'s
repository attachment, resolve a transport through `WorkspaceGitTransports.for`
and try it before the hosting platform:

```ruby
transport = WorkspaceGitTransports.for(repository, user: user)
# nil when no provider is enabled/available for this repository -- go
# straight to the hosting platform, same as always.
```

In practice this is a shared mixin, not a direct call: both workspace classes
`include WorkspaceGitTransportPreference`, and reach for its two entry
points -- `clone_via_transport!` and `fetch_via_transport!` -- instead of
hand-rolling the mirror attempt plus GitHub fallback themselves. Both take a
`fallback` block that performs the actual GitHub git call and only runs when
the mirror is unavailable, stale, or fails; `clone_via_transport!` also owns
clearing the destination before every attempt (mirror or fallback), since a
failed clone can leave a non-empty directory behind that the next attempt
would otherwise refuse to write into:

```ruby
clone_via_transport!(repository:, user:, dest: path, clone_args: [ "--branch", branch, "--no-tags" ]) do
  @git.run("clone", "--branch", branch, "--no-tags", authenticated_url, path.to_s, env: @env)
end
```

Underneath, both call the lower-level `try_mirror_transport`, which resolves
the transport, runs the caller's block against `transport.url`/
`transport.env`, retries once after `transport.register!` if the first
attempt raised `GitRunner::GitError`, and returns `false` (never raises) when
neither attempt panned out. It stays public as the shared primitive both
higher-level helpers build on -- `fetch_via_transport!`'s `fallback` block is
happy to wrap `GithubAuthenticatedGit`'s own retry-on-auth-failure semantics
for the branch-refetch caller, so nothing today needs `try_mirror_transport`
directly, but it's independently unit-tested and is the seam a future caller
would use if its fallback ever doesn't fit a single block. An optional
`verify_sha:` (on both `fetch_via_transport!` and
`try_mirror_transport`) catches the case a plain "did the fetch succeed"
check would miss: the transport answers, but with an older commit than the
caller actually wanted (a mirror whose background sync hasn't caught up to a
very recent push). The wanted SHA is checked against the includer's own
`#git_object_present?` after each attempt, and only counts as a hit when it
is actually there.

Implementations include `Syrus::Plugin::WorkspaceGitTransport` and define
class methods `available_for?(repository)` (cheap, no network) and
`build(repository:, user:)`, returning an instance or nil. Instances
implement `#url` (a git URL; must never carry a credential) and, optionally,
`#env` (extra `GitRunner#run` env for that URL -- an `http.extraHeader` auth
header is the intended use, so a credential travels there instead of on the
command line) and `#register!` (best-effort: make sure the transport actually
knows about this repository yet).

Git Mirror is the only current implementation (`GitMirror::WorkspaceGitTransport`),
and it is deliberately an adapter over `ContentProvider` rather than a sibling
that repeats its machinery: `.build` wraps a `ContentProvider` instance bound
to the same repository, `#url` reads that instance's `mirror_id` to build the
mirror's own smart-HTTP route (`<endpoint>/v1/repositories/<id>`), and
`#register!` delegates straight to `ContentProvider#register!` -- the same
reactive re-registration `ContentProvider` runs on its own JSON reads, now
public so this adapter can call it directly instead of duplicating a client
and a registration call of its own. Its mirrored refspec is only
`refs/heads/*` and `refs/tags/*`, so anything outside that -- a GitHub pull
request ref, a Syrus run checkpoint ref -- is never routed through this
extension point in the first place; those call sites keep talking to the
hosting platform directly.

## Plugin lifecycle: disable, uninstall, purge

Three distinct operations, deliberately:

| | Effect | Data |
|---|---|---|
| **Disable** | Providers withheld, UI hidden, jobs and ticks skipped, routes answer `plugin_disabled` | Retained |
| **Uninstall** | Gem removed from the Gemfile; the plugin no longer registers at boot | Retained |
| **Purge** | The plugin's tables are dropped | **Destroyed** |

Disable never mutates schema, so an operator can turn a plugin off and back on
without losing anything. That is why uninstalling does not drop tables either:
removing a gem to try something is not a statement about the data.

Purge is the explicit third step. Besides the plugin's tables it removes what
other plugins hold for it outside the database: any enabled plugin providing
`purge_contributor` (class methods `purge_report(plugin_name)` -> lines to show
and `purge!(plugin_name)` -> what was removed) is asked, so purging a
container-backed plugin also removes its volumes through Plugin Runtime.

```sh
bin/rails 'plugin:data[build_cache]'    # what a purge would remove
bin/rails 'plugin:purge[build_cache]'   # drops it; asks for the plugin name to confirm
```

`Syrus::PluginPurge` derives ownership from the same rule the namespace grader
enforces -- a plugin owns the tables its own models and migrations declare, and
those names must carry its prefix. Nothing is inferred from table names alone,
and a name that fails the prefix check is skipped, so purging a plugin can
never drop a core table. It refuses to run while the plugin is still
registered: uninstall the gem and restart first, so the code that owns the data
is not about to come back.

Install and uninstall remain manual: edit the Gemfile, run Bundler, run
migrations if the plugin ships any, rebuild frontend assets when the plugin
ships JS/i18n, and restart the Rails processes so plugin engine initializers
register with the in-memory registry.
Non-disableable plugins are forced enabled. Avoid them unless there is a strong
compatibility reason: core runtime pieces should generally live in the core app,
not in the plugin registry.

Admin-page plugins should declare:

- `admin_page` provider metadata with `id`, fallback `label`, `label_key`,
  `path`, `paths`, `component`, `order`, and optionally `group_id`.
- Optional `settings:` on an admin page accepts an array or a callable returning
  entries such as `{ id: "sync-period", label_key: "example:sync.period" }`.
  The callable runs for the admin index after page authorization. Include only
  available controls. Use a stable identifier per repeated row and a safe
  `context_key` or `context` (a declared provider label or opaque record ID).
  Keep saved values, credential names and secrets out of every property.
  For a nested editor, add a concrete `path` to the entry, such as
  `/admin/example/42/edit`. It must match a declared page route in `paths`
  and pass the page’s `authorize_path` check. Only enumerate accessible records.
  If the plugin already has a primary sidebar entry, `search_only: true`
  on its admin page keeps the editor searchable without adding another menu link.
  Put the same `data-setting="sync-period"` on the rendered field row.
  For a conditional editor, `useAdminSetting()` from `@app/components/ui`
  returns the authorized destination’s `id` and navigation `key`. Reveal
  the corresponding row without submitting. Mark a portaled editor with
  `data-setting-portal={target?.id}`. Editable `config_schema` fields are
  indexed automatically. Translate their labels under
  `<plugin>:admin_config.<key>` or provide a `label_key`.
- install-time `frontend.routes` metadata mapping component keys such as
  `syrus_dev/AdminPerformance` to plugin frontend files.
- install-time `frontend.i18n` metadata listing plugin locale files.
- install-time `routes` metadata for its API route(s). No SPA route is
  needed: the host's blanket `get "*path", to: "spa#show"` route already
  serves any `/admin/*` GET, plugin-declared or not. API routes declared
  under `/api/v1/app/*` or `/api/v1/admin/*` are served by the host
  plugin-route dispatcher after concrete core routes, so plugin controllers
  can live inside the plugin engine without adding one-off host routes.
- frontend components that import shared Syrus primitives from
  `@app/components/ui` for page structure, surfaces, headings/text, forms,
  notices, tables, tool-result cards, and code/log areas instead of copying
  core page-shell, panel, button, input, table-cell, or log-surface Tailwind
  class strings into the plugin.

The `group_id` field slots the plugin's admin page into one of the core
navigation groups in the Admin sidebar. Valid values:

| `group_id` | Admin section |
|---|---|
| `operations` | Operations (Queue, Stuck, Work Units, Workflow Events, Reconciler Events, Processes) |
| `observability` | Observability (Console, Resource Admission) |
| `users_access` | Users & Access (Users, Invitations, GitHub App, Installations) |
| `system` | System (Settings, Features, Plugins) |
| `product_data` | Product Data (Scoped Chat Events, Insights) |

Omit `group_id` (or set it to `nil`) for standalone pages that should appear
ungrouped at the bottom of the sidebar below the named sections. Unrecognized
`group_id` values are also treated as ungrouped by the frontend, but installed
plugins must not declare them: the plugin admin-page contract spec rejects
admin pages whose non-blank `group_id` is not one of the valid values above.

Sidebar-page plugins should declare:

- `sidebar_page` provider metadata with `id`, fallback `label`, `label_key`,
  `path`, `paths`, `component`, `icon`, `order`, and an optional `section`.
- install-time `frontend.routes` metadata mapping component keys to plugin
  frontend files, the same way `admin_page` does.
- install-time `frontend.i18n` metadata listing plugin locale files.
- frontend components that use `@app/components/ui` for shared layout,
  surface, text, form, table, notice, tool-card, and code/log semantics.

`App::SidebarPagesPayload` (served over `GET /api/v1/app/sidebar_pages`) is
the sidebar analog of `Admin::PluginPagesPayload`: it calls
`Syrus::PluginRegistry.providers_for(:sidebar_page)` and returns each page's
metadata sorted by the declared `order`, falling back to
provider-registration order for ties. `app/frontend/routes/appChromeV2/sidebarNav.tsx`
merges those pages onto the end of `CORE_NAV_ITEMS` (the built-in primary
sidebar entries) for rendering in the primary sidebar nav; a freshly
registered plugin with `default_enabled: true` and no prior `PluginRecord`
row is treated as enabled without an operator opt-in step, same as any other
extension point.

`section` picks which nav the page joins. The default, `"primary"`, is the
main sidebar. `"settings"` puts it in the settings section's own side nav
instead, which is where a per-user, preferences-shaped page belongs — that is
how `agent_memory` owns `/memories`. Either way, the page needs no
`config/routes.rb` entry for Rails to serve it: `config/routes.rb`'s blanket
`get "*path", to: "spa#show"` route reaches any non-API, non-Rails GET path,
declared or not, so a hard reload of a page core has never heard of still
serves the shell. What still needs a `paths` entry (see above) is React's own
client-side route table, which is populated from `GET /api/v1/app/sidebar_pages`
below, not from `config/routes.rb`.

The `team_directory` plugin owns the operator directory at `/profiles` and the
per-person profile pages beneath it. Note the naming: it has nothing to do with
`Team`/`TeamMembership` authorization, which is core and unaffected by whether
this default-disabled plugin is enabled. The plugin's sidebar entry hides itself on a
single-operator instance, the same condition the core nav item used.

Built-in workflow MCP tools are core app functionality, not a plugin. Optional
or installation-specific MCP tools should be contributed through plugin
`mcp_tool_set` providers.

### Repo-page-tab plugins

`repo_page_tab` mirrors `admin_page` for the repository detail page's tab bar,
with one difference: an admin page is instance-wide, but a repository tab's
visibility can vary by repository and by user, so the provider contract is a
method, not a static attribute:

```ruby
def self.repo_page_tabs(repository:, user:)
  # return [] to hide the tab for this repository/user pair
  [
    {
      id: "git_history.git_history",
      label: "Git History",
      label_key: "git_history:nav_git_history",
      path: "/repositories/#{repository.id}/plugin/git_history",
      paths: [ "/repositories/#{repository.id}/plugin/git_history" ],
      component: "git_history/GitHistory",
      order: 40
    }
  ]
end
```

`Repositories::PluginRepoTabsPayload` calls every registered `repo_page_tab`
provider with the current `repository:` and `user: Current.user`, normalizes
the descriptors (same shape as `admin_page`: `id`, `label`, `label_key`,
`path`, `paths`, `component`, `order`, optional `badge`), and:

- Backs `GET /api/v1/app/repositories/:repository_id/plugin_tabs`, which the
  frontend route resolver (`app/frontend/pluginRepoPageTabs.tsx`, mirroring
  `pluginAdminPages.tsx`) uses to find and lazy-render the right plugin
  component for the current repository and path. Repository pages load this
  catalog independently; repository-scoped page and mutation payloads do not
  embed a `tabs` copy. A registered provider therefore appears in the shared
  tab bar automatically without per-controller wiring.

Repo-page-tab plugins should declare:

- `repo_page_tab` provider metadata implementing
  `self.repo_page_tabs(repository:, user:)`.
- install-time `frontend.routes` metadata mapping component keys such as
  `git_history/GitHistory` to plugin frontend files under
  `app/frontend/repo_tabs/` (a distinct glob convention from admin pages'
  `app/frontend/routes/` to avoid key collisions).
- install-time `frontend.i18n` metadata listing plugin locale files.
- install-time `routes` metadata for its API route(s) only (served the same
  way as admin-page plugin API routes).
- repository-tab components that import shared UI primitives from
  `@app/components/ui` rather than restyling the host repository shell, tab
  surfaces, forms, tables, notices, or log/code blocks from raw Tailwind
  utilities.

A `repo_page_tab` plugin does **not** need to hand-declare a `spa#show`
manifest route for hard-reload/direct-navigation support — the host's blanket
`get "*path", to: "spa#show"` route reaches any non-API, non-Rails GET path
regardless, so `/repositories/:id/plugin/git_history` reaches the shell
whether or not the plugin ever registered it. That wasn't always true: the
first `repo_page_tab` plugin built against this extension point
(`git_history`) shipped without a manual declaration, and the routing
mechanism of the time 404'd it instead of serving the SPA shell. The host used
to also run a narrower `repositories/:repository_id/plugin/*path` route
gating this specifically to paths a `repo_page_tab` provider's own
`repo_page_tabs(repository:, user:)` returned (via
`PluginRouteResolver.repo_page_tab_route?`); that route was retired once the
blanket wildcard existed, since the gate no longer decided anything the
wildcard didn't already serve. Real per-viewer authorization was never done at
the routing layer either way — it happens in the authenticated API calls the
SPA makes after mounting (see `SpaController`, which has no repository-level
gating).

Repo-page viewing itself (the repository detail page and its five sibling tab
endpoints) is available to both the repository owner and any
`RepositoryMembership` collaborator — see `Repository.accessible_to`.

## Adding a plugin

A plugin is **two files**: a three-line gemspec, and one Ruby file that
declares everything.

```ruby
# plugins/throughput/throughput.gemspec
require_relative "../../lib/syrus/plugin_gemspec"

Syrus.plugin_gemspec(__FILE__)
```

```ruby
# plugins/throughput/lib/throughput.rb
module Throughput
  extend Syrus::PluginApi

  syrus_plugin "throughput" do
    default_enabled true
    disableable true
    experimental false
    requires_syrus nil
    display_name "Throughput"
    category     "observability"
    description  "Delivery throughput and landing waste."

    provides repo_page_tab: "Throughput::RepoPageTabs"

    route :get, "/api/v1/app/repositories/:repository_id/throughput_metrics",
          to: "api/v1/app/repository_throughput#show"

    frontend routes: { "throughput/RepositoryThroughput" => "app/frontend/repo_tabs/RepositoryThroughput.tsx" }
  end
end
```

The four release-posture declarations are required. `default_enabled`,
`disableable`, and `experimental` must be explicit booleans; use
`requires_syrus nil` only when compatibility is intentionally unbounded.
This is a breaking contract for older external plugins: omission raises while
the manifest is built, and Syrus does not supply compatibility defaults.

Then add `gem "<name>", path: "plugins/<name>"` to the Gemfile, put your
provider classes under `plugins/<name>/app/services/<name>/`, and put specs
under `plugins/<name>/spec/`. Plugin specs live with the plugin, so removing
the plugin removes its specs — a spec under core's `spec/` that names the
plugin makes it undeletable.

There is **no `engine.rb` and no `version.rb`**. `syrus_plugin` builds the
Rails::Engine for you, which is what lets the framework rather than the plugin
decide *when* things happen. Three things follow from that, and each of them
was a bug someone had to find first:

- **Registration runs on `to_prepare`, not `after_initialize`.** `lib/` is
  autoloaded, so `Syrus::PluginRegistry` is itself replaced on every code
  reload; a plugin that registered once per boot silently vanished on the
  developer's first file save. Registration is idempotent by name.
- **Contribution classes are named as strings** (`"Throughput::RepoPageTabs"`),
  resolved at registration. A captured constant goes stale across a reload,
  and a string cannot be referenced before the plugin's autoload paths exist.
- **The extension point's interface module is included for you.** Fourteen
  plugins used to reopen their own classes at boot to
  `include Syrus::Plugin::McpToolSet` and friends, and lost that include on
  the next reload. Core already knows which interface each point requires.

The version is uniform (`Syrus::PluginApi.default_version`) because bundled
plugins ship with the app; a plugin that genuinely versions independently can
still declare `version "2.1.0"`.

`YourPlugin.enabled?` is defined for you, and means *enabled and healthy* —
a plugin whose hard dependency is disabled has its contributions withheld, so
anything else would be a lie its own tools then act on.

### Frontend UI primitives

Plugin frontend code should start from the same semantic UI surface core uses:

```tsx
import { Button, Card, Form, Input, Page, PageHeading, PanelMessage } from "@app/components/ui"
```

Use those shared primitives for routine Syrus structure: page shells,
surfaces, headings, muted text, forms, tables, notices, tool-result cards, and
code or log surfaces. As DOC-27 adds richer primitives such as `Page`,
`Section`, `Surface`, `Text`, `DataTable`, `Form`, `Notice`, `ToolCard`, and
`CodeSurface`, plugin pages should adopt them through this import path instead
of copying host Tailwind recipes like `rounded border bg-white
dark:bg-gray-900`, custom button class strings, or hand-rolled table header
styles.

Plugin-specific visuals remain plugin-owned. A plugin should still render its
own icon, logo, domain-specific chart, graph, preview canvas, editor affordance,
or specialized status visualization when that is the thing the plugin exists
to show. The boundary is that Syrus-owned layout, surface hierarchy, text
scale, form controls, tables, notices, tool cards, and code/log containers come
from core primitives; the plugin supplies the domain content inside them.

`rails generate syrus:plugin NAME --frontend` creates a small admin-page
example wired through `frontend.routes`, an `admin_page` provider, and a React
component importing `@app/components/ui`. Ruby-only plugins can omit
`--frontend` and get only the manifest skeleton.

### Effects, and the two lifetimes

Anything beyond the manifest goes in one of two blocks, named for how long it
should last:

```ruby
    # Torn down when the plugin is disabled, reinstalled when it is enabled.
    while_enabled do |scope|
      scope.effect("memory filter subject") do
        Filters.register_subject(name: :memory, model: AgentMemory::Entry, chips: FILTER_CHIPS)
      end
    end

    # Holds whether the plugin is enabled or not.
    always do |scope|
      AgentMemory::DataCleanup.install_into(scope)
    end
```

`always` exists for data ownership: disabling a plugin stops it doing work, it
does not delete the rows it already wrote, and those rows still have to go when
their owner does. Getting this wrong used to mean forgetting a `plugin:`
keyword argument on a hand-namespaced `Syrus::Installer.define` label.

`on_boot` is the escape hatch for process-level work that is not a
registration at all — `git_history` starts its bare-clone relay with it. It
runs on every `to_prepare`, so the block must be safe to re-enter, and it has
no teardown, which is exactly why it is not an effect.

Bundled plugins:

- `agy_agent` — **default-disabled** Antigravity workflow and chat provider; an
  operator enables it from Admin -> Plugins once the worker/backend image
  includes the agy CLI and a Gemini API key is available. It writes
  the Syrus sidecar into Antigravity's isolated
  `~/.gemini/config/mcp_config.json` and reads `SYRUS_AGY_MODEL` /
  `SYRUS_AGY_EFFORT` as provider configuration. Workflow and chat invocations
  require the operator's saved Gemini API key (`User#gemini_api_key`); Syrus
  passes that key through the Antigravity process environment (`GEMINI_API_KEY`
  / `GOOGLE_API_KEY`), not argv or MCP sidecar args. Workflow runs use the
  workflow-scoped `WorkflowWorkspace.agent_home_for` home, while chat turns use
  `ChatWorkspace.agent_home_for`. Both restore captured Antigravity JSONL before
  `--conversation` resume and persist conversation JSONL through
  `ProviderSession` for later resumes. Chat turns read the normal
  `syrus-chat-sidecar` / `syrus-chat-deferred-sidecar` MCP config, preserving
  essential and deferred tool tiers. Antigravity conversation ids are accepted
  only when they are path-safe; invalid ids start a fresh session and log a
  diagnostic instead of being used in a path or command argument.
- `claude_agent` / `codex_agent` — **default-disabled** workflow and chat
  providers, same as `agy_agent` and `muse_agent`: a new install ships with no
  agent provider enabled, and an operator turns one on from Admin -> Plugins
  once its credentials are configured. Existing installs that already had one
  of these plugins enabled before this default flipped keep it enabled —
  `Syrus::PluginRegistry.upsert_plugin_record!` only applies a manifest's
  `default_enabled` value to a brand-new `PluginRecord`, never to one that
  already exists.

  With every agent-provider plugin off by default, `User.agent_providers`
  (the list every `agent_provider`/`provider` column's `inclusion` validation
  checks against — `User`, `Job`, `Workflow`, `Run`, `AutoRetryAttempt`,
  `ProviderSession`, and the optional overrides on `Repository` /
  `RepositoryMembership`, all via the shared `ValidatesAgentProvider` concern)
  can legitimately be empty on a fresh install, before the first admin has
  enabled anything. That validation tolerates an empty list instead of
  rejecting the column's placeholder value outright, so signup and normal
  record creation stay unblocked during that bootstrap window; actually
  *running* an agent with no plugin enabled still fails clearly, at
  `AgentProviders.for`, once something tries to.

  Onboarding's Configure Agent modal (`app/frontend/components/ConfigureAgentModal.tsx`,
  only ever rendered from `Onboarding.tsx`) is the one place a disabled
  agent-provider plugin must still be reachable and connectable: it enumerates
  its provider tabs from `pluginAgentProviderConnectPanelProviders()` (every
  plugin with a registered `agentProviderConnectPanels/*.tsx` component),
  ordered popular-to-less-popular (claude, codex, agy, muse, then any future
  provider alphabetically), and renders each tab's `AgentProviderConnectPanel`
  regardless of that plugin's current `enabled` state. Gemini isn't an agent
  provider — it only powers walkthrough-video analysis — so it has no tab
  here; it stays configurable from Settings' credential cards. When a tab's
  connect panel reports success, the
  modal posts to `POST /api/v1/app/credentials/connect_onboarding_provider`
  (`Api::V1::App::CredentialsController#connect_onboarding_provider`), which
  resolves the one `PluginRecord` whose manifest declares `provides
  agent_provider:` for that provider key (`App::OnboardingAgentProviderPlugin`)
  and enables it through the same dependency-cascade and beta-mode checks as
  Admin -> Plugins — never an admin-supplied or client-supplied plugin name
  outside that mapping. The endpoint requires an admin whose first-run setup
  is still in progress; it 403s for non-admins and after that admin's first
  Epic has landed (`User#first_epic_landed?`, the same signal
  `AppApi::SetupStatus` uses). Settings' credential cards never call it, and
  an operator who wants to enable a provider after onboarding still uses Admin
  -> Plugins.
- `github_source` — required GitHub issue/PR polling source and source-control
  provider. It is installed as a plugin for source ownership, but is not
  disableable yet because some GitHub behavior still lives in core.
- `linear_source` — installed but disabled by default until configured.
- `discord` — installed but disabled by default until an operator connects the
  instance-owned `discord_bot` connected account (the bot token). Provides the `:platform_delivery`
  extension point (`Discord::PlatformAdapter`); see
  `config/syrus_docs/external_platforms.md` for the Gateway connector
  details.
- `syrus_dev` — installed but disabled by default. It owns Syrus-development-only
  diagnostics and internal tooling such as Admin → Performance, Admin → Design
  System, and the `read_performance_diagnostics` / `read_syrus_logs` workflow
  MCP tools. Enable it only on instances where agents or operators should
  inspect or develop Syrus's own production behavior.
- `ruby` — default-enabled. Provides Ruby-generic extension points usable by
  any Ruby project (gems, Sinatra apps, plain Ruby scripts, and Rails apps
  alike), not just Rails: ``grader_diagnostics` capability` — registers two providers,
  `Ruby::GraderAugmentor` (appends structured RSpec JSON failure details to
  the grade log when an rspec grader fails) and `Ruby::RubocopGraderAugmentor`
  (appends compact `file:line: cop_name: message` lines parsed from RuboCop's
  `--format json` output under `.syrus/rubocop-json/*.json` to the grade log
  when a `rubocop` grader fails); `:test_result_parser` (`Ruby::RspecParser` —
  parses RSpec's plain progress/documentation output), ``analyze_coverage` capability`
  (SimpleCov's `.resultset.json`), ``detect_prepare` capability` (`Gemfile` →
  `bundle install`, `prepare_priority: 10`), ``review_criteria` capability`
  (`Ruby::ReviewCriteriaProvider` — seeds a default adversarial-review
  criterion flagging new N+1 query patterns in ActiveRecord code, gated on
  the same `Gemfile` signal as ``detect_prepare` capability`), ``autofix` capability`
  (`Ruby::RubocopAutofix` — `bundle exec rubocop -a`, gated on `.rubocop.yml`
  being present), ``dependency_audit` capability` (`Ruby::BundlerAuditCommand`
  — `bundle-audit check --update`, gated on `Gemfile.lock`), and
  ``affected_tests` capability` (`Ruby::AffectedTestAnalyzer` — combines a
  `require_relative` reverse-dependency graph with the `app`/`lib` <-> `spec`
  path convention to report additional spec files a diff transitively
  affects).
- `javascript` — default-enabled. Provides ``detect_prepare` capability` for Node/JS
  (and TS) repos — identical detection applies to both, since npm/yarn/pnpm/bun
  and `package.json` don't distinguish JS from TS. Internally picks exactly one
  package-manager command in priority order: `yarn.lock` →
  `pnpm-lock.yaml` → `package-lock.json` → `package.json`
  (`prepare_priority: 20`). Also provides `:preview_provider`: detects a
  `package.json` whose `scripts` object has a `dev` or `start` key, and
  starts the preview via `PORT=<port> npm run <script>` (preferring `dev`
  over `start`). `setup_commands` reuses the same lockfile priority table as
  ``detect_prepare` capability` instead of re-implementing package-manager detection.
  `seed_command` is `nil` (no cross-ecosystem JS seeding convention) and
  `health_check_path` stays at the interface default `/` (a soft guess —
  JS has no Rails-style built-in health endpoint). Also provides
  ``grader_diagnostics` capability` (`JavaScript::EslintGraderAugmentor` — appends compact
  `file:line: ruleId: message` lines parsed from ESLint's `--format json`
  output under `.syrus/eslint-json/*.json` to the grade log when an `eslint`
  grader fails). Also provides ``review_criteria` capability`
  (`JavaScript::ReviewCriteriaProvider` — seeds a default adversarial-review
  criterion flagging newly introduced `any` types, gated on the same
  lockfile/`package.json` signal as ``detect_prepare` capability`). Also provides
  ``autofix` capability` — two providers, `JavaScript::EslintAutofix` (`npx
  eslint --fix .`, gated on an ESLint config file) and
  `JavaScript::PrettierAutofix` (`npx prettier --write .`, gated on a
  Prettier config file or `package.json`'s `prettier` key). Also provides
  ``dependency_audit` capability` (`JavaScript::DependencyAuditCommand` — picks
  `yarn audit --json`/`pnpm audit --json`/`npm audit --json` matching
  whichever of ``detect_prepare` capability`'s true lockfiles is present).
- `java` — experimental and default-disabled. Provides ``detect_prepare` capability` for generic Java/JVM
  repos, detecting Gradle files (`build.gradle`, `build.gradle.kts`,
  `settings.gradle`, `settings.gradle.kts`, `gradlew`), Maven files
  (`pom.xml`, `mvnw`, `.mvn/wrapper/maven-wrapper.properties`), and
  conventional Java source/test paths (`src/main/java`, `src/test/java`).
  Gradle projects prepare with `./gradlew --no-daemon testClasses` when the
  wrapper is present, otherwise `gradle --no-daemon testClasses`; Maven
  projects prepare with `./mvnw -B test-compile` when the wrapper is present,
  otherwise `mvn -B test-compile`. Source-only Java layouts are detectable
  but do not add a prepare command. Also provides ``prompt_context` capability`
  (`Java::PromptContext` — reminds agents to prefer project wrappers and the
  repository-declared JDK version) and ``review_criteria` capability`
  (`Java::ReviewCriteriaProvider` — seeds a default adversarial-review
  criterion flagging swallowed `InterruptedException` handling, gated on the
  same generic Java/JVM signal as ``detect_prepare` capability`).
- `kotlin` — experimental and default-disabled, depends on `java`. Provides ``detect_prepare` capability`
  for Kotlin/JVM repos, detecting `.kt`, `.kts`, Gradle Kotlin DSL files
  (`build.gradle.kts`, `settings.gradle.kts`), Kotlin JVM Gradle plugin
  declarations, and conventional Kotlin source/test paths
  (`src/main/kotlin`, `src/test/kotlin`). Concrete Gradle/Maven prepare
  commands, `.java-version`, and JVM span labels are reused from
  `Java::PrepareDetector`; `RepoPrepPlan` de-duplicates identical commands
  when Java and Kotlin both match the same Gradle/Maven project. Kotlin
  Multiplatform and Kotlin native markers are skipped so platform-specific
  plugins can own native target behavior.
  Also provides ``prompt_context` capability` (`Kotlin::PromptContext` — reminds agents
  to treat Kotlin source and Gradle Kotlin DSL as JVM signals while respecting
  repository-declared JDK/Kotlin Gradle plugin versions) and
  ``review_criteria` capability` (`Kotlin::ReviewCriteriaProvider` — seeds
  Kotlin/JVM criteria for swallowed coroutine cancellation and unsafe null
  assertions at external boundaries).
- `python` — default-enabled. Provides ``detect_prepare` capability` for Python repos,
  internally picking exactly one install command in priority order:
  `uv.lock` → `uv sync`, `poetry.lock` → `poetry install`,
  `requirements.txt` → `pip install -r requirements.txt`, else bare
  `pyproject.toml` → `pip install -e .` (`prepare_priority: 30`);
  ``grader_diagnostics` capability` (appends compact `FAILED: test_name — message` lines
  parsed from `pytest --json-report` output under `.syrus/pytest-json/*.json`
  to the grade log when a `pytest` grader fails); and a light, unconditional
  ``prompt_context` capability` reminding the agent to activate/use a virtual
  environment or dependency-manager run-prefix. Does not provide a custom
  `:test_result_parser`/``analyze_coverage` capability` — plain `pytest --junitxml=`
  output is already handled by core's `JunitXmlParser` fallback and
  `coverage xml` (Cobertura format) is already handled by
  `CoverageAnalysis::Parsers::Cobertura`, both via `.syrus.yml` wiring only.
  Also provides ``review_criteria` capability` (`Python::ReviewCriteriaProvider`
  — seeds a default adversarial-review criterion flagging missing type hints
  on new public functions, gated on the same uv/poetry/pip signal as
  ``detect_prepare` capability`). Also provides ``autofix` capability` — two providers,
  `Python::RuffFormatAutofix` (`ruff format .`, gated on a `.ruff.toml`/
  `ruff.toml` file or a `[tool.ruff]` table in `pyproject.toml`) and
  `Python::BlackAutofix` (`black .`, gated on a `[tool.black]` table in
  `pyproject.toml`). Also provides ``dependency_audit` capability`
  (`Python::DependencyAuditCommand` — `pip-audit`, gated on
  `uv.lock`/`poetry.lock`/`requirements.txt`).
- `go` — default-enabled. Provides ``detect_prepare` capability` for Go repos: `go.mod`
  → `GOWORK=off go mod download` (`prepare_priority: 40`). Does not provide a custom
  `:test_result_parser` — plain `gotestsum --junitfile=report.xml ./...`
  output is already handled by core's `JunitXmlParser` fallback, same as the
  `python` plugin's `pytest --junitxml=` case, via `.syrus.yml` wiring only.
  Does not provide a ``analyze_coverage` capability` either, but unlike Python this is a
  genuine gap: `go test -coverprofile=coverage.out` has no built-in XML/lcov
  export. Convert it instead of writing new Ruby — `gocov`+`gocov-xml` to
  Cobertura, or `gcov2lcov` to lcov — then wire the result into `.syrus.yml`'s
  `coverage.sources[].format`; see the plugin README for both command
  sequences. No `:preview_provider` — no single universal Go web-serving
  convention exists at the language level (net/http, Gin, Echo, etc. all
  differ). Also provides ``review_criteria` capability`
  (`Go::ReviewCriteriaProvider` — seeds a default adversarial-review
  criterion flagging swallowed errors (`_ = err`), gated on the same
  `go.mod` signal as ``detect_prepare` capability`). Also provides ``autofix` capability`
  (`Go::GofmtAutofix` — `gofmt -w .`, gated only on `go.mod` since gofmt has
  no configuration surface to gate on further). Also provides
  ``dependency_audit` capability` (`Go::DependencyAuditCommand` —
  `govulncheck ./...`, gated on `go.sum`).
- `syrus_rails` (registered manifest name `syrus-rails`) — installed but
  disabled by default. `depends_on: [ "ruby" ]` — its Rails-specific tooling
  builds on the Ruby-generic support the `ruby` plugin provides; enabling
  `syrus_rails` cascades to enable `ruby`. Provides only genuinely
  Rails-framework-specific extension points: `:preview_provider` (starts a
  Rails server for preview hosting; health-checks `/up` only when
  `config/routes.rb` actually maps `rails/health#show`, else falls back to
  `/`; only launches `npm run dev` when `package.json` defines a `dev`
  script), `:mcp_tool_set`, `:artifact_renderer` (schema ERD and migration
  diff renderers), and ``prompt_context` capability`. The plugin engine registers these
  providers through its manifest at boot; core does not call the plugin
  namespace directly.
- `django` — installed but disabled by default. `depends_on: [ "python" ]` —
  its Django-specific tooling builds on the Python-generic support the
  `python` plugin provides (prepare detection, pytest grader detail);
  enabling `django` cascades to enable `python`. Provides only
  `:preview_provider`: detects a Django repo via `manage.py` plus an
  importable `DJANGO_SETTINGS_MODULE` settings module, boots
  `python manage.py runserver`, migrates and optionally seeds via
  `fixtures/seed.json` (`manage.py loaddata`), and falls back to `/` for the
  health check since Django has no Rails-style built-in endpoint — repos
  without a 2xx/3xx root route should set `preview.health_check` in
  `.syrus.yml`.
- `browser` — default-enabled. Provides `:mcp_tool_set`
  (`SyrusBrowser::McpToolSet`): granular headless-browser tools
  (`browser_navigate`, `browser_click`, `browser_fill`, `browser_hover`,
  `browser_snapshot`, `browser_screenshot`, `browser_wait_for`, `browser_resize`,
  `browser_evaluate`, `browser_file_upload`, `browser_drop`, `browser_drag`,
  `browser_close`) for workflow agents, backed by a bundled `@playwright/mcp`
  stdio subprocess (Chromium ships in the worker Docker image only — see
  `Dockerfile`'s `worker-deps` stage). One browser session is spawned per Run
  and reused across every
  `browser_*` call in that Run; it is killed when the workflow step's MCP
  sidecar exits. `browser_navigate` is hard-restricted to loopback URLs
  (`SyrusBrowser::LoopbackGuard`) — an agent driving a real browser can only
  reach the worker's own `start_preview` preview, never an arbitrary network
  destination, regardless of what a prompt or a compromised target repo asks
  it to do. Also provides `:artifact_renderer` (`SyrusBrowser::ImageDiffRenderer`,
  type `visual_review_screenshot` → `:image_diff`) — `browser_screenshot`
  itself only returns image content to the agent's own context and writes a
  screenshot file, so an agent that wants a screenshot to survive as a
  durable, operator-visible artifact calls the core `submit_visual_artifact`
  MCP tool with the returned `image_path` (see
  `config/syrus_docs/typed_artifacts.md`) to persist it.
- `mockups` — default-enabled. Provides `:chat_media_source`
  (`Mockups::MediaSource`, the `preview_panel_version:` kind, the one
  source that attaches several Documents from one ref),
  `:chat_payload_contributor` (`Mockups::PayloadContributor`, the
  payload's `preview_panels` key), `:chat_prompt_injector`
  (`Mockups::PromptSection`) and `:chat_mcp_tool_set`
  (`Mockups::ChatToolSet`): `write_preview_file`/`edit_preview_file`
  (jailed to a `PreviewPanel`'s own scratch directory) plus
  `show_preview`/`close_preview`, letting a planning-mode chat agent build
  and preview an HTML/CSS/JS mockup or interactive widget page without
  touching the attached repository checkout. Unavailable in Coding Mode and
  Local Mode, which already have real Write/Edit tools. See
  `config/syrus_docs/preview_panels.md`.
- `spending_insights` — default-disabled; the first `sidebar_page` plugin.
  Provides `spending.dashboard`: label "Spending", `path`/`paths`
  `/insights/spending`, `component: "spending_insights/SpendingInsights"`,
  `icon: "spending"` (maps to `SpendingIcon` via `sidebarNav.tsx`'s
  `PLUGIN_ICONS`), `order: 60` — appended after `CORE_NAV_ITEMS`, so it
  renders at the end of the primary sidebar nav. The plugin owns the whole feature: `SpendingInsights::Payload`
  and `SpendingInsights::Filter`, the `api/v1/app/insights/spending#show`
  controller (declared as a manifest route, dispatched by the host), the
  `get_spending` chat MCP tool, the `spending_report` FilterBar subject and its
  six chips (registered via `Filters.register_subject` from `register!`), the
  `SpendingInsights.tsx` route component, and the `spending` i18n namespace.
  SmartFolders are intentionally not enabled for this surface.
  Only the SPA shell route (`config/routes.rb`'s `insights/spending`) and its
  `App.tsx` entry stay in core, because sidebar pages have no route wildcard —
  the same limitation `/admin/*` and repo-page tabs do not have.
  Disabling the plugin removes the nav entry, retires the filter subject and
  the MCP tool, and makes both the JSON endpoint and `PluginSidebarPageRoute`
  stop serving the page.
- `global_search` — default-enabled. Owns global search: the `job_fts` and
  `epic_fts` indexes (`GlobalSearch::JobIndex`, `GlobalSearch::EpicIndex`),
  their `IndexJobSearchJob` / `IndexEpicSearchJob` writers, the
  `api/v1/app/search#index` controller, and the `/search` page as a
  `sidebar_page` in the hidden section (the sidebar's search field is core
  chrome and navigates to `/search` whether or not the plugin is enabled; with
  it disabled that route stops serving). Indexing is event-driven: the plugin
  registers a `:domain_subscriber` for `job.upserted` and `epic.upserted`
  rather than core enqueuing index jobs by name. A service that changes
  something the indexed representation derives from without writing the row
  itself calls `Job#publish_upserted!` (`JobMetadataRefreshApplier` does, since
  the workflow artifact it writes feeds the indexed body).

  It **hosts** `global_search:source`, the federated extension point other
  plugins contribute a searchable type through — `test_insights` registers
  `test_identity_fts` and the `test_case` result type that way, under
  `optionally_depends_on: ["global_search"]`, so it stays healthy and merely
  loses its search type if `global_search` is removed.

  Core keeps the search *infrastructure* the plugin builds on: the search
  database and `SearchRecord`, the `indexing` queue, the
  `syrus:prepare_search` task, and `ChatMessageSearchIndex` — chat message
  search is queried directly by core chat features (`ChatSearch`, the
  `search_chats` MCP tool, `ChatSessionCleanupJob`) and is not part of this
  plugin.
- `terminal` — **default-disabled**, and deliberately so: a session is a real
  shell on the worker that owns the workspace, and the security boundary is the
  per-session token exchanged over the relay socket. Owns `Terminal::Session`
  (table `terminal_sessions`), `TerminalChannel`, `TerminalSessionJob`,
  `Terminal::Relay`, the sessions controller, and the `/terminal` SPA route.

  It reaches the UI through two extension points rather than core knowing about
  it: `:sidebar_page` for the nav entry, and the `job.workflow.actions`
  `:ui_slot` for the "Open terminal in workspace" button on each workflow card.
  The nav badge uses the sidebar page's `badge_api_path`, which core polls for
  `{"count": n}` without knowing what is being counted.

  The app plus menu uses `Terminal::WorkspaceCandidates` instead of exposing a
  flat recent-workflow list. The picker is grouped into actionable workflows,
  materialized Coding chat workspaces, and live workers, with client-side search
  across workflow/job/chat labels plus worker hostname and storage key. Workflow
  entries carry their known `worker_hostname` / `worker_storage_key` and route
  terminal startup to the corresponding live `resume-<storage-key>` queue when
  that queue exists. Worker scratch entries are labeled as scratch shells on a
  specific host/storage root and use the selected resume queue when available;
  host-only scratch routing remains best effort because Solid Queue targets
  queues, not individual hostnames. Chat entries are emitted only for retained
  workspaces whose selected directory is still present on disk, so selecting one
  does not enqueue a PTY that immediately exits on a missing `chdir`.

  Enablement replaced the old `terminal` Feature flag. A disabled plugin's
  routes return `plugin_disabled` through the normal plugin route dispatcher;
  the Action Cable channel guards itself, because Action Cable resolves a
  channel by constantizing the identifier and would otherwise reach a disabled
  plugin's channel.
- `runtime_terminal` — **default-disabled** Runtime Session adapter over the
  `terminal` plugin. It declares `depends_on ["terminal"]` and registers
  `RuntimeTerminal::Provider` as the DOC-17 `cli_tui` runtime provider.
  `runtime_start provider: "cli_tui"` creates a `Terminal::Session` for the
  Coding Mode chat owner's writable workspace, enqueues `TerminalSessionJob`,
  and records the
  `RuntimeSession`/`Terminal::Session` pairing in
  `runtime_terminal_session_links`; `runtime_stop` marks the mapped terminal
  session `outcome: "killed"` with `finished_at`. `runtime_inspect` connects
  to the mapped relay socket and returns either an authoritative semantic
  viewport (`mode: "screen"`, the default) or distinct raw output
  (`mode: "scrollback"`). Screen results include dimensions, plain visible
  lines, cursor state, generation, and optional compact style runs.
  Generation/text/change predicates, a quiet period, and a bounded timeout
  provide deterministic settling without sleeps or an input lease, while
  `runtime_input` sends stdin/keyboard/pointer/resize control frames through
  the same authenticated wire protocol the browser terminal uses, after the
  shared `RuntimeControlLease` input gate passes.

  `runtime_snapshot` and `runtime_capture_artifact` render that same locked
  screen state to a deterministic PNG using a bundled terminal font, including
  ANSI/indexed/RGB colors, styles, alternate-screen content, Unicode cell
  widths, and cursor visibility. The capture is attached through the shared
  chat-media sink, updates the Runtime Session's protected latest-frame URL,
  and carries session/generation/viewport/time plus an optional checkpoint
  label. Capabilities advertise both screenshot and log artifacts.

  The adapter intentionally does not modify `terminal_sessions` or
  `Terminal::Session`/`Terminal::Relay`/`TerminalSessionJob`. The link table is
  owned by `runtime_terminal`; an always-installed plugin data cleanup removes
  links when their parent `RuntimeSession` is destroyed, and the table does not
  add a database foreign key back into the terminal plugin's table, preserving
  the terminal plugin's own schema boundary. Capabilities advertise
  `stream: "none"`, `input: ["keyboard", "stdin", "pointer", "resize"]`,
  `inspect: ["screen", "scrollback"]`, `build: ["none"]`, and
  `artifacts: ["screenshots", "logs"]`; live streaming still uses
  the terminal plugin's existing UI path, with the Coding Mode Runtime panel
  reusing its shared xterm/`TerminalChannel` renderer against the mapped
  `Terminal::Session#id`. Because this is still a genuine shell on the worker,
  the adapter stays off by default and inherits the terminal plugin's explicit
  operator opt-in posture.
- `whiteboard` — default-enabled, and owns the whiteboard end to end:
  `Whiteboard::Board` (table `whiteboard_boards`) and
  `Whiteboard::Snapshot` (`whiteboard_snapshots`) moved out of core
  once the three chat points below existed. `ChatSession` no longer carries
  `has_one :whiteboard` / `has_many :whiteboard_snapshots`; the queries live on
  the models as `.for(chat_session)` / `.for!(chat_session)` and the cleanup is
  an `always` effect, so disabling the plugin stops the canvas being drawn on
  without deleting what was already saved.

  What is still core: the chat media panel's whiteboard section
  (`WorkspacePanels.tsx`) and the Excalidraw scene helper it shares with the
  plugin's tab. Moving those needs a chat-workspace-panel slot, which does not
  exist yet.

  Provides `:chat_media_source`
  (`Whiteboard::MediaSource`, the `snapshot:` kind, including the media
  panel's snapshot list and unsaved-canvas state),
  `:chat_payload_contributor` (`Whiteboard::PayloadContributor`, the
  payload's `whiteboard` key, its path, and its snapshot count),
  `:chat_prompt_injector` (`Whiteboard::PromptSection`),
  `:workspace_tab`
  (`Whiteboard::WorkspaceTabs`, unconditionally available) rendering the
  chat sidebar's Whiteboard tab (`plugins/whiteboard/app/frontend/workspaceTabs/WhiteboardTab.tsx`,
  a real Excalidraw canvas with its own fullscreen handling — see the
  `:workspace_tab` section above), and `:chat_mcp_tool_set`
  (`Whiteboard::ChatToolSet`, tier `:deferred`): `read_scene`, `draw_shape`,
  `draw_text`, `draw_line`, `draw_arrow`, `draw_freedraw`, `draw_frame`,
  `draw_embed`, `draw_image`, `move_element`, `delete_element`, `update_scene`,
  `save_canvas`, `clear_canvas`, `load_canvas`. Registers its own
  `/api/v1/app/chats/:id/whiteboard` and `/api/v1/app/chats/:chat_id/whiteboard_snapshots`
  routes; the underlying `Whiteboard`/`WhiteboardSnapshot` models stay in core.
- `design_docs` — default-disabled. Registers the first-party collaborative
  design document plugin. The plugin owns discovery/enablement,
  `DesignDocs::` domain models, validations, model specs, migration, JSON API
  controller, policy, serializer, create/update services, anchor marker
  parsing, inline comment services, and owner-reviewed suggestion services
  under `plugins/design_docs`. The host app loads bundled plugin migration
  paths and keeps the shared Rails schema artifact. The initial schema stores
  canonical Markdown on `DesignDocs::DesignDoc`, append-only
  `DesignDocs::DesignDocVersion` rows, n:m repository links, explicit
  private-doc collaborators, and DB-authoritative anchors, threads, comments,
  and one-range suggestions. User-facing references use `DOC-<id>`.
- `mysql_db_browser` — disabled by default (see
  `plugins/mysql_db_browser/docs/syrus_docs/mysql_db_browser.md`); the second `sidebar_page` plugin.
  `MysqlDbBrowser::SidebarPages` provides `mysql_db_browser.connections`:
  label "DB Browser", `path`/`paths` `/db_browser`,
  `component: "mysql_db_browser/MysqlConnections"`, `icon: "database"` (maps
  to `DatabaseIcon` via `sidebarNav.tsx`'s `PLUGIN_ICONS`), `order: 70`.
  Unlike `spending_insights`, its `sidebar_pages` method self-gates on both
  `MysqlDbBrowser.enabled?` (`PluginRecord.enabled` — the plugin's own
  enable/disable toggle is the feature gate, no separate `Feature` flag) and
  `Current.user&.admin?` and returns `[]` otherwise — the extension point
  itself has no per-page visibility concept, so admin-only sidebar pages must
  gate inside their own provider. `MysqlConnections.tsx` consumes the admin
  CRUD + test-connection API under `/api/v1/app/admin/mysql_connections` to
  list, add, edit, delete, and test connections; edit forms never receive a
  stored password back from the server. A "Connect" button per
  connection switches the same page into a two-pane schema explorer
  (`SchemaBrowser`/`DatabaseNode`/`TableDetail` in the same file) backed by
  `MysqlDbBrowser::SchemaInspector` and the
  `GET /api/v1/app/admin/mysql_connections/:id/schema[/…]` routes — see
  `plugins/mysql_db_browser/docs/syrus_docs/mysql_db_browser.md` for the introspection design. The
  connections list itself switches from a table to a one-column stack of
  cards below the 1024px breakpoint (`useMediaQuery`, same convention as
  `dashboard/components.tsx`'s job list) so every field stays readable
  instead of forcing horizontal scroll on a phone; row actions render as
  "Connect"/"Test"/"Edit"/"Delete" in both layouts.
- `worker_timeline` — disabled by default (see
  `plugins/worker_timeline/docs/syrus_docs/worker_timeline.md`); the third `sidebar_page` plugin.
  `WorkerTimeline::SidebarPages` provides `worker_timeline.macro`: label
  "Worker Timeline", `path` `/worker_timeline`, `paths`
  `[ "/worker_timeline", "/worker_timeline/workflow" ]`,
  `component: "worker_timeline/WorkerTimeline"`, `icon: "timeline"` (maps to
  `TimelineIcon` via `sidebarNav.tsx`'s `PLUGIN_ICONS`), `order: 80`. Like
  `mysql_db_browser`, it self-gates on both `WorkerTimeline.enabled?` and
  `Current.user&.admin?`. `WorkerTimeline.tsx` consumes
  `Api::V1::App::Admin::WorkerTimelineController`'s
  `GET /api/v1/app/admin/worker_timeline/macro` — a session-authenticated
  wrapper around the same `Timeline::MacroQuery` the bearer-token
  `/api/v1/admin/worker_timeline/macro` endpoint uses, since the plugin's
  browser SPA frontend has no API token to send. Renders one horizontal lane per worker
  hostname+pid as hand-rolled React+SVG bars, using `d3-scale` for the time
  axis and `d3-zoom`/`d3-selection` for pan/zoom, and the app-wide shared
  `FilterBar` for repository/epic/hostname/status/time-window filtering
  (default: last 3 hours, no other filters). All lanes render up front —
  no row virtualization or internal scroll container — so the page itself
  scrolls to reveal every lane. The same `paths` array also covers
  `/worker_timeline/workflow`, the per-workflow Step/Run waterfall
  drill-down (`WorkflowWaterfall.tsx`, reached by clicking a macro-view
  Workflow span), consuming
  `GET /api/v1/app/admin/worker_timeline/workflow` — a session-authenticated
  wrapper around `Timeline::WorkflowWaterfallQuery`; the header links the
  owning `JOB-<id>` and canonical `WF-<id>` slug back into the Job workflows
  tab while preserving the active SPA route prefix. It reuses the macro
  view's bar/pan-zoom/tooltip rendering primitives, though (unlike the macro
  view) it still row-virtualizes its Step lanes inside a fixed-height
  scrollable container — see
  `plugins/worker_timeline/docs/syrus_docs/worker_timeline.md`.
- `agent_activity` — default-enabled; the fourth `sidebar_page` plugin, and
  the first to pair a primary sidebar page with an admin page
  (`AgentActivity::SidebarPages` and `AgentActivity::AdminPages`): `agent_activity.mine` (`path`
  `/agent_activity`, any signed-in user, `component:
  "agent_activity/AgentActivity"`) and, only when `Current.user&.admin?`,
  `agent_activity.admin` (`path` `/admin/agent_activity`, `component:
  "agent_activity/AdminAgentActivity"`). Unlike
  `mysql_db_browser`/`worker_timeline`, this plugin has no separate feature
  gate at all — `PluginRecord.enabled` (default on) is the only toggle, and
  both pages share one component (`AgentActivityFeed.tsx`, parameterized by
  `scope: "mine" | "admin"`) rendering a live, sessions-only feed: one card
  per `Agent` with at least one `SpawnedProcess(kind: "agent")`. Workflow
  cards still represent agentic Runs, chat cards represent a whole
  `ChatSession` (multiple turns collapse by `agent_id`), and design-doc cards
  represent `DesignDocs::DesignDocAgentRun` rows; labels come from
  `Step::Kind`, `ChatSession#mode`, or design-doc context rather than
  transcript text — see `plugins/agent_activity/docs/syrus_docs/agent_activity.md`.
  `AgentActivity::SessionsQuery` backs
  `GET /api/v1/app/agent_activity/sessions` (scope `:mine`: workflow Jobs
  visible through `Job.accessible_to`/`effectively_owned_by`, self-owned chat
  sessions, and visible design docs) and
  `GET /api/v1/app/admin/agent_activity/sessions` (scope `:admin`: every
  workflow/design-doc Agent on the instance, but chat Agents remain
  self-scoped to the requesting admin, gated by
  `Api::V1::App::Admin::BaseController`'s `require_admin`). Both respond with
  the same shared-`FilterBar` `filter`/`filter_schema` shape (subject
  `:agent_activity`: `repository_id` across workflow/chat/design-doc context,
  workflow-only `job_id`, `step_kind` role enum, `agent_provider` enum,
  process-derived `status` enum, latest-process `window` date), compiled
  through the normal `Filters::Compiler` since the underlying query is a
  single `Agent` relation. `Running` means an unfinished spawned agent process;
  `Failed` means the Agent's latest spawned agent process has outcome
  `failed`. Bare `/agent_activity` and
  `/admin/agent_activity` visits default to the built-in `Running` SmartFolder;
  explicit `smart_folder_id=` means no active SmartFolder and preserves the
  all-history view. Clicking a workflow-backed card reuses the existing
  `RunTranscriptLogs` transcript rendering rather than duplicating
  `AdminTranscript.tsx`'s live-tail viewer; chat/design-doc cards currently
  render without transcript drawers. The admin surface has its own
  `GET .../sessions/:run_id/artifacts` route for workflow cards since it can
  list sessions on repositories the admin has no membership on and so can't
  reuse the ownership-scoped Jobs transcript route the operator surface uses;
  both workflow transcript routes share `App::RunArtifactsPayload.build(run:)`
  for the JSON shape so they can't drift apart — see
  `plugins/agent_activity/docs/syrus_docs/agent_activity.md`.
### Repository configuration contributions

Plugins may register `repository_configuration` providers for versioned,
namespaced `.syrus.yml` sections. Repository configuration uses this envelope:

```yaml
plugins:
  example.rules:
    version: 1
    config:
      enabled: true
```

The provider parses and validates `config`, returns an audit-safe serialized
form, defines how a root value overlays a nested project value, and can decide
whether a project is affected by changed files. Parsed values remain opaque to
core and are available from `SyrusYml::Config#plugin_configurations` and
`TargetGraph::Project#plugin_configurations`. Disabled, unavailable, and absent
providers produce explicit diagnostics and do not materialize live behavior.

### Review gate contributions

Plugins may register `review_gate` providers to insert review loops at the
stable `after_agent` workflow slot. Each definition supplies stable gate and
step-kind keys, `before`/`after` ordering constraints, an enablement resolver,
a loop budget and repair-step relationship, handler/prompt/tool providers, a
verdict artifact contract, failure policy, evidence metadata, and optional
panel capability. Ordering cycles and duplicate keys are rejected.

Initial, retry, PR/chat feedback, external-PR feedback, and coding-handoff
builders all resolve this registry instead of naming feature-specific gates.
Resolved definitions are snapshotted in the Workflow's
`review_gate_contributions` artifact. Providers are resolved again before a
later loop iteration, so disabling or reloading a plugin prevents another
plugin-owned review invocation while preserving the already-recorded repair.

## Adding a new external messaging platform

**Core platform** (built directly into `app/`; Slack is the only one left, and prefer a plugin for anything new):

1. Create a `PlatformPollingJob` subclass (e.g. `SlackPollingJob`) that implements `configured?` and `poll_once`.
2. In `poll_once`, call `InboundMessageRouter.new(...).call` for each inbound message.
3. Create a `PlatformDelivery` adapter subclass and register it: `PlatformDelivery::Registry.register("slack", SlackAdapter)`.
4. Add the platform slug to `PlatformIdentity::PLATFORMS`.
5. Keep the bot token in an instance-owned connected account, not an `AppSetting` column: declare a `connected_accounts:provider` with `authorization_kind: "token"`, a manifest-pinned `configuration.api_origins`, and a `system_service_identities` entry, `depend_on` `connected_accounts`, extend `ConnectedAccounts::SystemServiceProvider`, and reach the token only through a fixed `system_invoke` operation via `access.with_token` (see `plugins/discord/` and `plugins/telegram/`).

**Plugin platform** (a self-contained plugin gem, e.g. `plugins/discord/` or `plugins/telegram/`):

1. Create an adapter class that includes `Syrus::Plugin::PlatformDelivery` and implements `.platform_key` (e.g. `"discord"`), `#deliver(message:, platform_identity:)`, and optionally `.connector_job_class` (a `PlatformPollingJob` subclass for the plugin's inbound listener, if it has one).
2. Register it from the plugin gem's engine initializer with explicit release posture: `Syrus::PluginRegistry.register(name: "discord", version: "1.0.0", default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, provides: { platform_delivery: Discord::PlatformAdapter })`.
3. `PlatformDelivery::Registry.for`, `PlatformIdentity.available_platforms`, and boot-time connector start all pick it up automatically, respecting the plugin's `PluginRecord` enable/disable state. No core code change needed.
4. If the platform needs custom linking instructions (bot handle, DM command, etc.), also implement `.platform_config_class` on the adapter, returning a `PlatformIdentity::PlatformConfig::Base` subclass defined in the plugin gem (e.g. `Discord::PlatformConfig`, implementing `#configured?` and `#instructions(token)`). `PlatformIdentity::PlatformConfig::Base.for` consults this hook for plugin platforms; leaving it unset (or omitting the method) falls back to `PlatformIdentity::PlatformConfig::Unconfigured` (shows up in Settings, not connectable).

## Defining and implementing capability families

Core defines a family and its complete capability contracts without referring
to provider constants:

```ruby
Syrus::Plugin::Family.define(:ecosystem) do
  shape :facet
  capability :detect_prepare,
    composition: :collect,
    absent: [],
    tier: :stable,
    context: "Ecosystem::PrepareContext",
    returns: Array
end
```

Each capability must document its composition, absent result, stability tier,
context, and return shape. Facets require provider `key` and `display_name` methods; service
families additionally require `available_for?` because the host selects among
implementations.

Plugin manifests name classes as strings so inspection does not autoload them:

```ruby
provides ecosystem: "Kotlin::Ecosystem",
  implements: %i[detect_prepare],
  provisional: %i[prompt_context]
```

Several classes may be declared for the same family. Put stable capabilities
in `implements` and provisional ones in `provisional`; unknown, duplicate, or
tier-mismatched names fail manifest parsing. Registry callers use
`capability_providers(family, capability)` for ordered lazy references and
invoke a reference only at the call boundary. Inventory surfaces use
`capability_catalog`, which contains only manifest data and does not resolve
provider constants.

Providers implementing a `keyed` capability must also put their selector in
the manifest with `key:`, so selection does not load candidate classes:

```ruby
provides ecosystem: "Kotlin::Resolver", key: :kotlin, implements: %i[resolve]
```

Core constructs the context and invokes capabilities through the common
dispatcher:

```ruby
context = Syrus::Plugin::Context::RepoContext.new(repo_path:, repository:)
items = Syrus::Plugin::Dispatch.call(:ecosystem, :detect_prepare, context, timeout: 2.seconds)
```

A provider accepts the context as its only required positional argument and
reads the fields it uses:

```ruby
def self.detect_prepare(context)
  return [] unless context.repo_path.join("build.gradle.kts").exist?

  [ "./gradlew dependencies" ]
end
```

The four immutable shapes are `RepoContext` (repository checkout and config),
`WorkspaceContext` (mutable workspace, changed files, and artifact input),
`GraderContext` (grader configuration, failure evidence, and operation input),
and `JobContext` (repository and Job). `RepoContext` and `JobContext` also carry
`agent_actor` and `capability_scopes` when a delegated agent such as a coworker
runs or reviews the Job; a provider that surfaces shared records must then
honor those grants instead of the Job owner's access. Fields are additive. Do not destructure
the context or reject unknown fields; keep accepting the context and read only
the accessors the provider needs.

Ecosystem `detect_prepare` providers return an array containing one
`Syrus::Plugin::Ecosystem::PreparePlan`, or `[]` to decline. The immutable plan
holds `detected`, `commands`, `version_file`, and `span_labels`. Keep these
answers together: detection, dependency preparation, mise version-file
detection, and command-span presentation must describe one consistent view of
the repository. A plan may be present with `detected: false` when it still
contributes version-file or span-label metadata; its commands are used only
when `detected?` is true.

`dependency_audit` similarly returns a
`Syrus::Plugin::Ecosystem::DependencyAuditPlan` containing `lockfiles` and the
optional `command`. Core consults providers whose lockfile basenames match the
workspace context's changed files.

Return `nil` to decline first-claim work. Raise
`Syrus::Host::CapabilityValidationError` only for an intentional,
caller-visible configuration error. The dispatcher lets that typed error pass
without recording a provider crash. Unexpected exceptions and opt-in timeouts
are recorded in plugin health, participate in the circuit breaker, and become
the capability's neutral decline value. A keyed lookup with no matching
provider raises `Syrus::Plugin::Dispatch::MissingKey`.

The plugin test kit generates an `"a valid <family> provider"` shared example
for every definition. It checks required core methods, calls each claimed
capability with the family's context, validates the declared return shape, and
checks the absent/decline result. Pass the plugin name, provider class name,
and call and decline contexts to the shared example. The kit resolves that
exact manifest declaration and derives its complete capability list; callers
cannot omit a claimed capability. Use literal strings for the shared-example
name, `plugin:`, and `provider:` so the isolated architecture check can verify
coverage without depending on another RSpec worker's process state. Core runs
these same generated contracts for every bundled family declaration. A
capability may be marked `stable` only when at least two independent bundled
plugins implement it and the generated contract is present; otherwise it
remains `provisional`.
