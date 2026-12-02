# Plugins and extension points

`Syrus::PluginRegistry` is the single registration boundary for optional
capabilities. Core asks registries for implementations instead of referencing
bundled plugin constants. Extension points cover agent and content providers,
workflow kinds, execution backends, input sources, source control, MCP tools,
sidebars and repository tabs, runtime services, memory, search, domain events,
and other subsystem contracts.

Bundled plugins live under `plugins/<name>/`; third-party plugins are Rails
Engine gems. A plugin owns its models, migrations, services, jobs, routes,
frontend contribution, tests, and operator docs. Core may define the interface
and discover contributions, but deleting the plugin directory must not leave
core references that prevent boot.

Enablement and settings are durable, while manifests declare identity,
dependencies, extension points, and runtime services. Boot-time registration
must be deterministic and safe across reloads. Runtime subprocesses go through
`plugin_runtime` rather than being supervised from unrelated call sites.

Start with `lib/syrus/plugin_registry.rb`, `lib/syrus/plugin_api.rb`,
`lib/syrus/installer.rb`, `config/initializers/plugin_registry.rb`, and plugin
manifests under `plugins/`. Mandatory implementation and deletion-audit
rules are in [Plugin conventions](../conventions/plugins.md); operator-facing
plugin docs remain under `plugins/<name>/docs/`.

## Memory-store capabilities

The `memory_store` family is a versioned, partially implementable facet. Its
required core is provider identity (`key` and `display_name`); prompt context,
chat context and instructions, protected-review selection, selective deletion,
per-user purge, and provisional backup import/export are separately declared
capabilities. `Syrus::Memory` dispatches only declared capabilities and owns
their safe absent/failure values. Consequently, disabling a store, installing
a narrower store, or losing one operation never causes core to call an
undeclared method or pretend that a mutation succeeded.

The operation contracts remain provisional while `agent_memory` is their only
independent in-tree implementation. Core owns the versioned, checksummed
`syrus.memory-backup` JSONL envelope and validates a complete bounded stream
before passing records to a mutating provider. Providers own translation to and
from that portable record shape and may implement export, import, or neither.

`agent_memory` is the bundled reference for the complete current runtime and
portable-backup surface. Portable memory backups are per-user interchange;
they are not Local Backups recovery artifacts and cannot restore an instance,
database, credentials, audit history, or deleted records.

## Core host surface

Public plugin APIs are facades under `Syrus::Host` and declare their contract
in code with `Syrus::Host.api API_NAME, since:, summary:, members:`. The
`Syrus::Host.apis` registry is the source for tooling. Stable plugin DSL and
interface contracts are exposed through declared `Syrus::Host::*` aliases.
Every other core constant is internal by default. Rare exact exceptions live in
`Syrus::PluginHostSurface::INTENTIONAL_INTERNAL_REFERENCES` with a reason.

`bin/plugin-host-surface inventory` uses Prism to scan built-in plugin Ruby
code and reports each referenced core constant, its tier, and per-plugin
reference counts; `--json` provides the same inventory for tooling. The
plugin-boundary check rejects every non-public reference unless it has an
explicit exception. Built-in and external plugins follow the same rule.
