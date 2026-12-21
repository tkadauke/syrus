# Agent invocation contexts

Syrus gives managed workflow and chat runtimes short-lived invocation-context
tokens for read-only app API access. These are narrower than user API tokens:

- a workflow Run context may read only its own Job, Workflow, and Run records;
- a chat context may read only its own Chat record;
- neither context may enter the app API admin namespace; and
- mutating requests are denied unless they are one of the dedicated
  credential-lease operations, which apply their own authorization policy.

The boundary applies both to collection scopes and to explicit `job_id`,
`workflow_id`, `run_id`, and `chat_id` parameters. A record being visible to
the token's user does not widen the invocation context. Use the MCP permission
and confirmation flows for agent actions that need broader authority.
