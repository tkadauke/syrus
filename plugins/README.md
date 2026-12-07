# Syrus Plugins

For the complete extension-point contracts and contributor guidance, see the
[plugin-authoring reference](../docs/engineering/conventions/plugins/authoring.md).

This directory hosts bundled plugin gems. Each subdirectory is a self-contained
plugin that declares one or more extension points through `Syrus::PluginApi`.
The API builds the plugin's Rails Engine and registers the manifest with
`Syrus::PluginRegistry` on each Rails reload.

External (third-party) plugins are installed the same way as any gem: add them to
`Gemfile`, run `bundle install`, then restart the server.

Plugins have two separate states:

- **Installed** means the gem is in the bundle and the app has restarted. Ruby
  code, controllers, frontend modules, and locale files are available.
- **Enabled** means `PluginRecord.enabled` allows the registered extension
  points to be visible/usable at runtime. Disabling a plugin does not remove its
  compiled JavaScript or loaded locale strings.

## Quick start

Scaffold a new bundled plugin:

```
rails generate syrus:plugin my_plugin
```

This creates `plugins/my_plugin/` with a gemspec and a one-file
`Syrus::PluginApi` manifest. Add `--frontend` when the plugin owns an admin-page
route and should start with a semantic UI example:

```
rails generate syrus:plugin my_plugin --frontend
```

Then add a path reference to `Gemfile`:

```ruby
gem "my_plugin", path: "plugins/my_plugin"
```

## Extension points

| Key               | Interface module                      | Must implement |
|-------------------|---------------------------------------|----------------|
| `:agent_provider` | `Syrus::Plugin::AgentProvider`        | `.provider_key`, `.display_name`, `.available?`, `#invoke` |
| `:chat_provider`  | `Syrus::Plugin::ChatProvider`         | `.provider_key`, `.display_name`, `.available?`, `#invoke`; inherits `ChatProviders::Base` construction/session-capture contract |
| `:mcp_tool_set`   | `Syrus::Plugin::McpToolSet`           | `.tool_definitions`, `.available_for?`, `#handle`; optionally `.available_for_context?` and `.tool_definitions(context:)` for role-aware workflow tools |
| `:input_source`   | `Syrus::Plugin::InputSource`          | `#poll!`, `#validate_credentials!`, `#config_schema`, `#dedup_key` |
| `:admin_page`     | `Syrus::Plugin::AdminPage`            | `.admin_pages` |
| `:sidebar_page`   | `Syrus::Plugin::SidebarPage`          | `.sidebar_pages` |
| `:chat_mcp_tool_set` | `Syrus::Plugin::ChatMcpToolSet`    | `.tool_definitions(tier:)`, `.available_for?(session, tier:)`, `#handle` |
| `:chat_identity_provider` | `Syrus::Plugin::ChatIdentityProvider` | Generic identity, grouping, search ownership, historical presentation, and status contributions for plugin-owned chat participants |
| `:repository_filter` | `Syrus::Plugin::RepositoryFilter` | `.apply(scope:, user:)` returning a narrowed repository relation for general discovery surfaces |
| `:source_control_provider` | `Syrus::Plugin::SourceControlProvider` | `.provider_key`, `.display_name`, `.available_for?(repository)`, `.client_for(repository:, user:)` |
| `ecosystem` | Capability family | Language and toolchain detection, grading, review, autofix, audit, test, coverage, CI-log, and target-graph contributions |
| `:speech_to_text_provider` | `Syrus::Plugin::SpeechToTextProvider` | `.provider_key`, `.display_name`, `.available?`, `.build(user:)`; instances inherit the `ChatSpeechToText::Providers::Base` batch/streaming contract |
| `:sign_in_provider` | `Syrus::Plugin::SignInProvider` | `.provider_key`, `.display_name`, `.available?`, `.authorization_url`, `.authenticate_callback`; the host owns routes, identity linking, users, and sessions |

Agent-callable tool definitions must include an explicit
`capability_descriptor:`. Its capability and operation identifiers, plus any
`capability_aliases` and `operation_aliases` retained after a rename, are
versioned API keys. CI rejects conflicting mappings/contracts and aliases
claimed by multiple canonical identifiers; diagnostics name the provider,
surface, and tool. Pre-contract definitions retain conservative compatibility
descriptors behind a frozen per-provider CI baseline; new legacy definitions
are rejected.

`input_source` and `source_control_provider` are deliberately separate. A
source plugin can poll for new work without owning PR operations, and a
source-control provider can own branch/PR/merge operations without being a poll
source. The bundled `github_source` currently provides both and is
`disableable: true`; disabling it is blocked at runtime by
`Admin::PluginDisableGuard` while any configured input source or active
repository still uses it (see `plugins/github_source/docs/syrus_docs/github_source.md`).
Admin page providers return page metadata for admin-only pages that should live
under the Admin chrome and navigation. Use `:admin_page` for operational or
configuration surfaces such as diagnostics, plugin settings, audit views, and
administrator-only tools.

Use `:sidebar_page` for non-admin product areas that should appear in the
primary application sidebar. Sidebar pages may optionally declare a sidebar
section such as `settings`, but they are not grouped into the Admin section and
should not be used for admin-only functionality.

Admin page providers return page metadata:

```ruby
{
  id: "my_plugin.performance",
  label: "Performance",
  label_key: "my_plugin:nav_performance",
  path: "/admin/my_plugin/performance",
  paths: [ "/admin/my_plugin/performance" ],
  component: "my_plugin/AdminPerformance",
  order: 40
}
```

`label` is the fallback. `label_key` should resolve from a plugin locale file,
and `component` must match an installed frontend route module key.

A plugin can register any combination of extension points in a single call:

```ruby
module MyPlugin
  extend Syrus::PluginApi

  syrus_plugin "my_plugin" do
    display_name "My Plugin"
    category     "tooling"
    author       "Your Name"
    description  "One-or-two sentence summary shown in the settings UI."
    homepage     "https://github.com/example/my_plugin"

    frontend routes: { "my_plugin/AdminPerformance" => "app/frontend/routes/AdminPerformance.tsx" },
             i18n: [ "app/frontend/i18n/locales/*/my_plugin.json" ]

    route :get, "/api/v1/app/admin/my_plugin/performance",
          to: "api/v1/app/admin/performance#show"

    provides agent_provider:           "MyPlugin::AgentProvider",
             chat_provider:            "MyPlugin::ChatProvider",
             mcp_tool_set:             "MyPlugin::McpToolSet",
             admin_page:               "MyPlugin::AdminPages",
             source_control_provider:  "MyPlugin::SourceControl"
  end
end
```

`syrus_plugin` resolves contribution class names on registration, validates that
each provided class includes the corresponding interface module, and raises
`Syrus::PluginRegistry::RegistrationError` if not. It also upserts a
`PluginRecord` row so the operator can enable/disable the plugin without
touching the Gemfile (see below).

## Frontend and i18n

Plugin frontend code lives under `plugins/<name>/app/frontend`. The host Vite
build includes these files and discovers admin route components from
`plugins/*/app/frontend/routes/*.tsx`. A component file must default-export the
React component and is addressed as `<plugin>/<ComponentName>`.

Plugin frontend code should import host frontend APIs through `@app/*`, e.g.
`@app/hooks/useT`, instead of long relative paths. For UI, start from
`@app/components/ui`:

```tsx
import { Button, Card, Form, Input, Page, PageHeading, PanelMessage } from "@app/components/ui"
```

Use shared primitives for page shells, surfaces, text, tables, forms, notices,
tool cards, and code/log surfaces. Plugin-specific icons, logos, charts,
preview canvases, and domain rendering stay plugin-owned; the shared layout,
surface, form, and table semantics come from core.

Plugin locale files live under
`plugins/<name>/app/frontend/i18n/locales/<locale>/<namespace>.json` and are
merged into i18next whenever the plugin is installed. This does not depend on
the plugin being enabled.

External plugin bundles declare the same files through `frontend.i18n`. Keep
English, German, and Latin files in parity; English is the runtime fallback
when another locale is missing or cannot be fetched. All contributed React UI
is isolated by the host plugin error boundary, which reports the plugin name
and offers reload after render or lazy-import failures.

Plugin Rails controllers can live under `plugins/<name>/app/controllers` and
inherit the host controller base classes. The host owns auth namespaces. Plugin
route metadata declares installed API/SPA routes: `/api/v1/app/*` and
`/api/v1/admin/*` metadata routes are served by the host plugin-route dispatcher
after concrete core routes, while `/admin/*` SPA metadata routes are accepted by
the SPA fallback. Runtime enable/disable checks happen in the controller or
extension point lookup.

## Install / uninstall flow

**Install:** `bundle add syrus_enterprise_x && bin/rails db:migrate && restart`

**Uninstall:** remove the gem from `Gemfile`, run `bundle install`, restart. The
registry is populated at boot time only, so removing the gem removes the extension
point implementations automatically.

## Enable / disable a plugin

`PluginRecord` is an ActiveRecord model backed by the `plugin_records` table.
Each registered plugin gets a row automatically on first boot. The manifest can
set `default_enabled:`, `disableable:`, and `category:`; existing enabled state
is preserved across restarts.

- **Disabling** (`PluginRecord#enabled = false`) takes effect immediately for new
  requests — `providers_for` re-queries the DB. The gem itself remains in memory
  until restart.
- **Re-enabling** a previously disabled installed plugin also takes effect
  immediately for new requests because the engine has already registered its
  providers in the current process.
- **Installing or removing** a plugin still requires changing the Gemfile,
  running Bundler, rebuilding frontend assets when applicable, and restarting
  Rails so the engine initializer runs or disappears.
- **Non-disableable** plugins are forced enabled. Avoid this for ordinary core
  runtime functionality; core behavior should generally live in the host app,
  with plugins used for capabilities that can genuinely be plugged out.

```ruby
PluginRecord.find_by!(name: "claude_agent").update!(enabled: false)
```

Bundled `syrus_dev` is disabled by default and owns Syrus-development-only
diagnostics, including the Performance admin page and the
`read_performance_diagnostics` / `read_syrus_logs` workflow MCP tools. Coworkers
may also receive those two tools through the plugin-declared
`syrus_dev.read_diagnostics` grant; ordinary operator chats do not.

## Querying the registry

```ruby
Syrus::PluginRegistry.all_plugins          # → [Syrus::Plugin::Manifest, ...]
Syrus::Plugin::ServiceProvider.providers(:agent_provider)  # → [Class, ...]

# Manifest now carries enabled state:
manifest = Syrus::PluginRegistry.all_plugins.first
manifest.enabled?   # → true / false
manifest.description
manifest.homepage
manifest.icon_url   # nil when not provided
```

## Testing plugins

Call `Syrus::PluginRegistry.reset!` in `around` blocks to isolate registry state
between examples:

```ruby
around do |ex|
  Syrus::PluginRegistry.reset!
  ex.run
  Syrus::PluginRegistry.reset!
end
```
