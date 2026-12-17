# Runtime lifecycle acceptance

Runtime Sessions must have one authority for operation, lease, provider
liveness and session terminal state. A startup that outlives the MCP caller
budget has to stay fenced and pollable, reach exactly one truthful terminal
outcome, never regress from terminal to usable, and clean up its process,
port, lease and Job-owned checkout.

## The deterministic fixture

`spec/support/scripted_runtime_provider.rb` replaces wall-clock behaviour with
explicit steps:

- `start_session` blocks on a gate. The spec decides when and how it ends with
  `script.release!(:succeed | :fail | :empty | :malformed)`.
- Durable deadline, heartbeat staleness and the expiry grace are driven with
  `travel_to`. The only real time involved is the tiny caller budget the spec
  stubs through `RuntimeSessions::Operation::DEFAULT_TIMEOUT`.
- The provider resource (process, port, checkout marker file) lives in
  `script.resources`. `script.disappear!(session_id)` simulates a crash and
  `script.fail_next_stops!(n)` makes cleanup fail. `live_resources`,
  `live_ports` and `markers_present` assert deterministic cleanup.
- `snapshot` returns a sign-in DOM only while the resource is alive, so seeing
  it on a terminal session is the split-brain failure.

Use `include_context "with scripted runtime provider"`.

## The acceptance suite

`spec/services/runtime_sessions/slow_startup_acceptance_spec.rb` drives the
public `runtime_start`, `runtime_status`, `runtime_logs`, `runtime_snapshot`
and `runtime_stop` tools for a Job-owned, explicitly targeted repository. It
covers success, provider failure, durable timeout, caller cancellation,
restart reconciliation, late callback, repeated cleanup, empty and malformed
provider responses, and the exact deadline and grace boundaries. It also
asserts browser panel and `runtime_status` agree.

Do not weaken an assertion to make it pass. If a change makes a terminal
session expose provider output, or releases the fence before conclusive
terminal evidence, fix the lifecycle code.

## Production acceptance rerun (QA)

Run once startup is trustworthy, in a Job-owned coworker chat with two
repositories attached:

1. `runtime_start` with an explicit `repository_slug`. Confirm the checkout,
   repository and source/target revisions in the returned metadata.
2. If it returns `starting` with a `runtime_status` next action, poll that
   session. Do not call `runtime_start` again except to confirm reuse returns
   the same session and operation id.
3. Compare the Runtime panel and `runtime_status` at each poll; state,
   operation id and `last_error` must match.
4. After a terminal state, `runtime_snapshot` must be refused (or empty); read
   `runtime_logs` for the causal diagnostics.
5. When running, review desktop and mobile layouts, accessibility, locales
   including RTL, and stable interaction.
6. Close the Job; confirm the process, port, lease and checkout are gone.
