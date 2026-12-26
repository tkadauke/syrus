# Agent provider probes

Admins can exercise an enabled agent provider end to end without creating a
Job. `POST /api/v1/admin/provider_probes` accepts a provider and worker OS and
returns an asynchronous probe id. Poll
`GET /api/v1/admin/provider_probes/:id` until its state is `completed`.

The result is one of `passed`, `start_failed`, `tool_not_called`,
`wrong_arguments`, `timeout`, or `provider_error`. Provider errors include a
machine-readable code. A probe uses the provider's configured credentials,
starts its real CLI path on the requested worker OS, and requires one fixed MCP
tool call with exact arguments.
