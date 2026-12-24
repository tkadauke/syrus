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

## Live stream endpoint

`GET /api/v1/app/chats/:chat_id/runtime_sessions/:id/stream` turns a session's
media channel into video (`RuntimeSessions::LiveStream`). It sits behind the same
auth/authorization as the other runtime session routes. Today it emits MJPEG
(`multipart/x-mixed-replace`, boundary `syrusframe`) which the panel's
`GenericVisualFrame` shows as a plain `<img>` with no frontend change; the
panel falls back to `/frame` if the stream errors.

* A session has a stream when it is active, has a `relay_worker_key`, declares
  `capabilities["stream"]` as a kind a codec serves (`"mjpeg"`) and that
  worker's daemon is connected. `RuntimeSessionPresenter` sets `stream_url` to
  the route while that holds and stops setting it when it ends (a
  provider-written `stream_url` column is still the fallback), and
  `latest_frame_url` stamping is untouched.
* Codec negotiation: the first frame's `codec` picks a `LiveStream::Codecs`
  class (`mjpeg`/`jpeg` -> `Codecs::Mjpeg`); unsupported codecs answer 415.
* Fan-out (`LiveStream::Registry`, per web process): one upstream
  `MediaBus` subscription per session feeds a bounded buffer (8 frames / 8 MiB,
  drop-oldest, restarted on each keyframe) and one bounded drop-oldest queue per
  viewer, so a slow viewer sees fewer frames and never blocks the others. A late
  joiner is seeded from the latest keyframe. Frames are never persisted.
  Caps: 4 viewers per session, 32 per process (429 beyond). The response
  holds a Puma thread per viewer, hence the caps.
* Lifecycle: the body polls the session row once a second and ends when the
  session is failed/stopped, after 30 s without a frame, after 30 min, or when a
  write raises (client gone); `close` always releases the viewer, and the last
  viewer closes the upstream subscription. The request releases its pooled DB
  connection before streaming.

### Lazy producers (stream keepalive)

A provider whose media producer is expensive defines the optional
`stream_keepalive(session_id)` hook (`Syrus::Plugin::RuntimeSessionProvider`).
The first viewer of a session's channel makes `LiveStream::Channel` call it
(off the pump thread) and it repeats every `KEEPALIVE_INTERVAL` (8 s) while
viewers remain, from whichever web process holds them. The hook starts the
producer or renews its lease on the worker; the producer stops when the lease
lapses, so "last viewer left", a web-process restart and a daemon reconnect need
no extra signalling. Worker-side, a handler marks its request context
`detach!` so the background producer is cancelled when the connection drops
rather than when the request returns, and reads `context.media_pressure` to
shed frames before the bounded outbox starts dropping. The iOS simulator uses
this for `idb video-stream` (`Ios::Simulator::VideoStreamer`).

### Adding H.264 later

Register another class in `LiveStream::Codecs::REGISTRY`; neither the relay
protocol (it already carries `codec`, `ts`, `seq`, `key`) nor the registry
changes. An `<img>` cannot show H.264, so that codec serves a binary transport
for WebCodecs/MSE (or hands off to WebRTC signalling) and uses `key` to start a
decoder at an IDR frame, which the buffer already preserves (restarts on key).
The panel would pick the renderer from `capabilities["stream"]`.

### Browser and terminal providers (design note, not implemented)

* Browser (CDP screencast): the provider's relay handler would start
  `Page.startScreencast` (JPEG), `emit_media(codec: "mjpeg", key: true, ...)` per
  frame (acking CDP frames after emit for natural backpressure), and declare
  `capabilities["stream"] = "mjpeg"`. The endpoint and panel work unchanged.
* Terminal (PTY): bytes belong on the byte channel (`emit_bytes`), not media.
  A sibling `.../stream` text/event-stream or WebSocket reader over
  `read_bytes(cursor:)` (the cursor gives late-join replay and resume) would feed
  xterm.js; `LiveStream` fan-out and caps are reusable for it.

## Source delivery

Core (`app/services/runtime_relay/source_*.rb`), generic, exposed as
`Syrus::Host::RuntimeSourceDelivery`. `PreparedWorkspaceArchive` and the grader
source snapshots were considered and not reused: they package a committed,
prepared workflow workspace through ActiveStorage, while this ships a live
working tree (dirty and untracked files) to a worker over the relay.

- `SourceTree` lists `git ls-files --cached --others --exclude-standard`, drops
  deleted files, symlinks and the denylist (`.git`, agent homes, `.syrus/`,
  build products, credential-shaped names), hashes each file and derives the
  fingerprint: SHA-256 over HEAD plus sorted `path NUL sha256 NUL exec`. The worker
  recomputes it with the same function, so the two ends cannot disagree.
  `ChatWorkspace#refresh_runtime_source!` adds it as `source_fingerprint`;
  `RuntimeStartTool` compares it (falling back to `source_revision` when absent).
- Transfer is RPC to the daemon handler `runtime_source` (`SourceHandler` over
  `SourceStore`), so it inherits worker-dialed auth, TLS and deadlines and needs no
  new route or port: `status` (fingerprint and blob digests held), `put_part`
  (content-addressed blob in <=128 KiB parts, digest-checked on completion),
  `put_manifest_part`, `commit`, `reset`, `cleanup`, `sweep`. Every call stays
  below `MAX_RPC_PARAMS_BYTES`; the cost is one RPC round trip per part, so a
  maximal first delivery is about 2,000 RPCs. No tar/zip is extracted: only regular
  files named by a validated manifest are created (no absolute paths, `..`, empty
  segments, `.git`, symlinks, file/directory conflicts), each re-verified.
- `SourceStore#commit` assembles `staging-*`, hard-links unchanged files from the
  previous tree (identity and mtime survive, keeping Xcode incremental), moves
  `.syrus/DerivedData` across, then swaps by rename; any failure removes staging and
  restores the old tree. The swap holds a per-session mutex but not against a
  concurrently running build of the same session (providers serialize builds).
- Cleanup reuses provider lifecycle: `stop_session` calls `release!`; `sweep!`
  (called on session start) passes the server's active session ids; `status` also
  expires session directories idle for a day. A crash between swap and manifest
  write is repaired by re-sending: unchanged files are re-verified by digest.

## Test coverage and its limits

Specs run the real `Protocol`, `Hub::Link` and `Daemon` against in-process
fakes (`spec/support/runtime_relay_fake.rb`): protocol fuzzing, auth failure,
reconnect/backoff, deadlines, cross-process routing (separate threads sharing
only the database), buffer bounds and liveness. `RuntimeRelay::WebSocketConnector`
(the real TLS WebSocket client) and Action Cable's real network path are NOT
covered by the specs; verify them against a deployment. The stream endpoint is
covered with a fake media source (`spec/support/runtime_live_stream_fake.rb`), not a
real Puma socket: client disconnect is simulated by a raising write. The iOS plugin's
video path is covered only with a fake driver (no real idb) and a fake relay.
Source delivery is covered against a real git working tree and a temp-directory
worker filesystem through an in-process relay peer; transfer to a real Mac worker over
the WebSocket relay and a real `xcodebuild` on delivered source were NOT exercised.
