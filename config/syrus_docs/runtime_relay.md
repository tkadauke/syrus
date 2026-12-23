# Runtime relay

The runtime relay lets a runtime session provider drive resources on a remote
worker (for example a Mac) without core knowing anything about the provider.
One relay daemon runs per worker, dials out to Syrus, and serves provider
calls for every runtime session on that worker over a single connection.

## Operator setup

1. On the Syrus server, mint a credential bound to the worker's identity key
   (the `WorkerStorageIdentity` key, the same key the worker uses everywhere
   else): `bin/rails "runtime_relay:credential[<worker_key>]"`. Omit the key to
   mint one for the current host.
2. On the worker, export `SYRUS_RELAY_URL` (`wss://<syrus-host>/cable/runtime_relay`)
   and `SYRUS_RELAY_TOKEN`, then run `bin/rails runtime_relay:daemon`. The daemon
   reconnects with backoff, and exits (no retry) if its credential is rejected.
3. TLS is required for any non-loopback connection, on both ends: the daemon
   refuses `ws://` to a remote host and the server rejects non-TLS remote
   connections. Only loopback may use plain `ws://`.
4. Revoke a worker with `bin/rails "runtime_relay:revoke[<worker_key>]"`.

The daemon advertises the worker's `WorkerCapabilities` (os, arch, toolchain,
runtime tokens) and the handler keys that plugins registered on it.

## Placement and liveness

A runtime session provider can declare `worker_requirements` (for example
`{ "os" => "macos", "runtime" => "ios_simulator" }`). `runtime_start` then picks
a connected daemon whose worker satisfies it, preferring the session's current
worker, records that worker on the session and passes it to the provider as
`relay_worker_key`. With no matching connected worker, `runtime_start` fails
with a clear message instead of starting somewhere else.

Runtime liveness checks consult the relay before the provider: a disconnected
daemon makes the session's liveness inconclusive (it reconnects on its own) and,
after 15 minutes without a daemon, dead, with a message naming the worker.

## Plugin API

Server side, from any process (web, chat sidecar, job), via `Syrus::Host::RuntimeRelay`:

- `for_worker(key)` returns a handle with `connected?`, `capabilities`, `handlers`, `sessions`.
- `call(handler_key, method, params, session:, deadline:)` issues an RPC and
  raises `Disconnected`, `DeadlineExceeded`, `Overloaded` or `RemoteError` (with a
  structured `code` and `retryable`).
- `subscribe_media(session_ref)` yields a bounded subscription whose `next_frame`
  returns `{ "codec", "ts", "seq", "key", "data" }` (base64); a slow reader drops
  the oldest frames.
- `read_bytes(session_ref, cursor:, limit:)` returns `{ chunks:, cursor:, truncated: }`
  for the byte/text channel.

Daemon side, a plugin registers `handler_key => handler` through
`Syrus::Host::RuntimeRelayHandlers.register`. A handler responds to
`call(method, params, context)`; `context` offers `session`, `deadline_at`,
`cancelled?`, `emit_media(codec:, ts:, key:, data:)` and `emit_bytes(data)`.

The wire protocol and internals are described in
`docs/engineering/architecture/runtime-relay.md`.

## Session ownership of media and bytes

The hub accepts media frames and byte chunks only for sessions the server bound
to the sending worker: a `RuntimeSession` whose recorded relay worker matches
(use the RuntimeSession id as the session reference), or a session the server
addressed to that worker in an RPC. Frames for any other session are dropped.

## Live video stream

A session whose provider declares `capabilities.stream = "mjpeg"`, runs on a
relay worker and emits JPEG media frames gets a `stream_url` in its payload
(`GET /api/v1/app/chats/:chat_id/runtime_sessions/:id/stream`). The Runtime
panel shows it live and falls back to the latest captured frame when the stream
is unavailable. The stream ends when the session stops or fails, and is limited
to 4 viewers per session and 32 per web process (HTTP 429 beyond that).
