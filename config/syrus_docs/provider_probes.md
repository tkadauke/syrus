# Provider probes

A provider probe checks that an agent provider really works on a worker: it starts the
provider the way a Run does, gives it one tiny fixed prompt, and requires it to call one MCP tool
with given arguments. It answers "can this provider start and use tools on that
OS right now?" without creating a Job, Workflow, Step or Run. Monitors uses it
through an `http` step with `poll`; any admin API client can use it.

## API

Both endpoints need an admin user's API token.

- `POST /api/v1/admin/provider_probes` with `provider` (an installed agent
  provider key such as `claude`, `codex`, `muse` or `agy`) and `worker_os`
  (`linux` or `macos`). It returns `202` with the probe `id` and `status:
  "queued"`. It returns `422` for an unknown provider, an unsupported OS, or an
  OS no live worker serves (`no_capable_worker`).
- `GET /api/v1/admin/provider_probes/:id` returns `status` (`queued`,
  `running` or `completed`) and, once completed, the typed `result`, its `code`
  and `details`.

The probe runs under the requesting admin's own credentials for that provider,
on a worker that serves the requested OS.

## Results

| `result` | Meaning | `code` |
|---|---|---|
| `passed` | The tool was called with exactly the required arguments | none |
| `start_failed` | The provider could not start: its CLI or MCP server did not start, or it is not configured for the user | `process_start_failed`, `mcp_sidecar_failed`, `provider_not_configured` or `command_not_started` |
| `tool_not_called` | The provider ran cleanly but never called the tool | none |
| `wrong_arguments` | The tool was called, but not with the required arguments | none |
| `timeout` | The provider run timed out, or no worker finished the probe in ten minutes | `deadline_exceeded` when no worker finished it |
| `provider_error` | The provider reported a failure after starting | The provider's failure code, for example `provider_auth_expired`, `provider_usage_limit`, `provider_transient`, `probe_unsupported` or `probe_crashed` |

Results come from the provider's structured outcome (outcome code, exit status,
timeout flag) and from the tool calls the probe's own MCP server recorded. They
never come from the text a provider printed.

## Writing a provider that offers a probe

An agent provider plugin implements `probe(request, workspace_path:, user:,
runner:, log_sink:, provider_account:)` and returns a
`Syrus::Host::ProviderProbes::Outcome`. Most providers call
`Syrus::Host::ProviderProbes.run_one_shot(self, request, ...)`, which runs the
provider's own `invoke_one_shot` with the request's prompt and MCP server. A
provider that returns nothing reports `provider_error` with `probe_unsupported`.
