# Runtime relay

Provider-neutral transport that lets a `RuntimeSessionProvider` drive resources
on a remote worker. Operator-facing setup and the plugin API live in
`config/syrus_docs/runtime_relay.md`; this page covers the design.

## Shape

```
caller (any server process) --RuntimeRelayCall row--> DB <--claims-- Hub::Link (web process) <==WebSocket/TLS==> Daemon (worker)
media subscriber (any process) <-- Solid Cable pub/sub <-- Hub::Link <== media frames == Daemon
byte reader (any process) <-- runtime_relay_chunks <-- Hub::Link <== byte frames == Daemon
```

* One daemon per worker. Identity is the worker's `WorkerStorageIdentity` key;
  the credential is a signed, expiring `Rails.application.message_verifier`
  token carrying that key (verified with the verifier's constant-time
  comparison, and the hello's `worker_key` is compared with `secure_compare`
  against the key the token authorizes, at least as strict as `Terminal::Relay`).
* The daemon dials out. `RuntimeRelay::Connection` (a dedicated Action Cable
  connection mounted at `/cable/runtime_relay`) authenticates the bearer token
  and rejects non-loopback connections that are not TLS. It is separate from
  `ApplicationCable::Connection` so a machine credential never reaches user
  channels and a user session never opens a relay.
* The daemon holds exactly one connection to exactly one web process; that
  process's `Hub::Link` (one per connection) is the only thing that talks to it.

## Why the database plus Solid Cable

The caller may be any process while the connection lives in one web process, so
calls need a cross-process path. The app already routes cross-process work this
way for Local Mode (`LocalTunnelChannel`: durable `LocalToolCall` rows, a
Solid Cable wake-up, and a polling fallback). The relay does the same:

* RPC: `RuntimeRelayCall` rows are the durable queue and the result slot. The
  caller inserts a row and broadcasts a wake-up; the owning `Link` claims
  pending rows with a compare-and-set `UPDATE`, forwards them, and writes
  results back. Callers poll the row with backoff until it is terminal or its
  deadline passes. No new infrastructure, no Redis, no queue job (a job would
  add worker latency and a queue-partitioning dependency to an interactive path).
* Presence: `RuntimeRelayDaemon` is the cross-process record of who is
  connected (`connection_id`, `last_seen_at` refreshed by the link's timer).
  A daemon unseen for 45 s counts as disconnected even if the hub never saw the
  socket close. A newer connection supersedes an older one, which closes itself.
* Media: the link publishes each frame on Solid Cable; subscribers in any process
  receive it into a `BoundedQueue` that drops the oldest frame.
* Bytes: appended to `runtime_relay_chunks` with a per-session sequence;
  only the newest 500 chunks per session are retained and readers resume from a
  cursor (`truncated` tells a reader it fell behind).

Limits: frames 4 MiB, media payload 2 MiB, byte payload 64 KiB, RPC params
256 KiB, 16 RPCs in flight per daemon, 128 queued per worker (further calls
raise `Overloaded`: backpressure), media subscriber queue 8, daemon media
outbox 32 (drop-oldest), RPC deadline at most 10 minutes.

## Wire protocol (version 1)

Every message is one JSON object `{ "v": 1, "ch": <channel>, "t": <type>, ... }`,
carried as `{ "f": "<json>" }` inside Action Cable messages. Decoding is strict
(`RuntimeRelay::Protocol`): wrong version, unknown channel/type, oversize frames
or ill-typed fields raise `Protocol::Error`, and the hub answers by closing the
link with a `protocol_error`.

| channel | type | direction | fields |
|---|---|---|---|
| ctl | hello | daemon→hub | `worker_key`, `protocol`, `hostname`, `capabilities`, `handlers`, `sessions` |
| ctl | welcome | hub→daemon | `connection_id`, `heartbeat_interval`, `max_inflight`, `protocol` |
| ctl | ping / pong | both | none |
| ctl | sessions | daemon→hub | `sessions` (owned session refs) |
| ctl | error / bye | both | `code`, `message` (`unauthorized` is fatal for the daemon) |
| rpc | request | hub→daemon | `id`, `handler`, `method`, `params`, `session`, `deadline_ms` |
| rpc | response | daemon→hub | `id`, `ok`, `result` or `error { code, message, retryable }` |
| rpc | cancel | hub→daemon | `id` |
| media | frame | daemon→hub | `session`, `codec`, `ts`, `seq`, `key` (keyframe), `data` (base64) |
| bytes | chunk | daemon→hub | `session`, `stream`, `encoding` (`text`/`base64`), `data` |

The first frame must be `hello`. Deadlines are enforced three times: the caller
stops waiting, the hub expires the row and sends `cancel`, and the daemon
aborts the handler. The daemon reconnects with exponential backoff and jitter,
reset after a successful handshake; an `unauthorized` error stops it for good.

## Placement and liveness

`RuntimeSessionProvider.worker_requirements` (optional class method) declares
the capability tokens a provider needs. `Mcp::Tools::RuntimeStartTool` chooses
a connected daemon with `RuntimeRelay::WorkerSelector` (same os/arch/toolchain/
runtime vocabulary as `WorkerCapabilities`), stores the owner in
`RuntimeSession#metadata["relay_worker_key"]` (metadata, not a column: no
provider or query needs to filter on it) and passes `relay_worker_key` to the
provider. `RuntimeSessions::LivenessReconciler` consults
`RuntimeRelay::Liveness` first, so a disconnected daemon yields inconclusive
(dead after `DEAD_AFTER`, 15 minutes) with a message instead of a hung probe.

## Test coverage and its limits

Specs run the real `Protocol`, `Hub::Link` and `Daemon` against in-process
fakes (`spec/support/runtime_relay_fake.rb`): protocol fuzzing, auth failure,
reconnect/backoff, deadlines, cross-process routing (separate threads sharing
only the database), buffer bounds and liveness. `RuntimeRelay::WebSocketConnector`
(the real TLS WebSocket client) and Action Cable's real network path are NOT
covered by the specs; verify them against a deployment. The HTTP stream
endpoint and all iOS code are out of scope.
