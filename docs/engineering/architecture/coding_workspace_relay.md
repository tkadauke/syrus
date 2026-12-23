# Coding workspace relay

The coding workspace relay is a lightweight HTTP server that runs on the `chat`
queue worker and serves chat-workspace file, commit, and diff reads to web pods.
It solves the multi-pod problem: `$SYRUS_DATA_ROOT/chat-workspaces/` is on the
worker pod's local disk, so the web pod cannot read it directly. The relay uses
the same pattern as `Terminal::Relay`.

Despite the "coding" name (a holdover from when this only served Coding Mode),
the relay backs a per-chat repository checkout that both planning-mode and
Coding Mode sessions can have: `ChatWorkspace.attach_repository!` (planning
mode's `attach_repository` MCP tool, and `ChatTurnJob`'s unconditional
checkout refresh) and `ensure_coding_checkout!` (Coding Mode) both write relay
credentials through the same `write_relay_credentials!` call. See "Read-only
file browsing outside Coding Mode" below for which endpoints that unlocks.

## Architecture

The worker binds a TCP port on startup and records its `host:port` in
`chat_sessions.coding_relay_address` whenever a chat workspace checkout is
active (planning mode or Coding Mode). Web pods read that address from the DB
and proxy the four coding sidebar endpoints to the worker. Request auth is a
per-session bearer token stored in `chat_sessions.coding_relay_token`
(generated once per checkout, cleared on reclaim or cancel).

These routes are served by the relay:

| Route | Returns |
|---|---|
| `GET /workspace/files?session_id=N[&ref=<sha>]` | File tree for the live checkout or a commit |
| `GET /workspace/commits?session_id=N` | Up to 50 recent commits on the checkout branch |
| `GET /workspace/file?session_id=N&path=<rel>[&ref=<sha>]` | File content from the live checkout or a commit |
| `GET /workspace/file-preview?session_id=N&path=<rel>[&ref=<sha>]` | Bytes for an allowlisted image, SVG, or PDF preview |
| `GET /workspace/html-preview?session_id=N&path=<rel>[&ref=<sha>]` | Jailed snapshot (base64 files) of an `.html`/`.htm` file and the assets under its directory |
| `GET /workspace/diff?session_id=N&mode=<cumulative\|turn>[&ref=<sha>]` | Live checkout diff or a single-commit diff |

## Read-only file browsing outside Coding Mode

`Api::V1::App::ChatsController#coding_files` and `#coding_file` (the file-tree
and file-content endpoints) work for any chat with an attached repository,
regardless of `Feature.coding_mode_enabled?` or chat mode — they only require
`chat_session.repository` to be present. `#coding_commits` and `#coding_diff`
stay behind the `coding_mode_enabled?` gate: commit history and diffs are tied
to the writable Coding Mode checkout, not to read-only browsing.

Practically, this means a planning-mode chat with an attached repository gets
a read-only **Files** workspace tab (`readOnlyFilesTabVisible` in
`app/frontend/routes/chat/utils.ts`) showing the file tree and file content —
no Diff sub-tab, no commit selector — as soon as the underlying checkout
exists and has produced relay credentials (via the `attach_repository` MCP
tool or `ChatTurnJob`'s automatic checkout refresh). Before that, the panel
shows the same "relay unavailable, refresh queued" state Coding Mode's panel
shows while its checkout is still warming up. A Coding Mode chat with an
active checkout still gets the full read/write-adjacent panel (`Files` +
`Diff` tabs, commit selector) via `codingFilesTabVisible`.

Text files open as raw source. Markdown additionally offers a sanitized
**Rendered** view and always resets to **Raw** when the file or ref changes.
Allowlisted raster images, SVG, and PDF open directly as rendered resources;
their authenticated response is signature-inspected, uses an exact content
type and `X-Content-Type-Options: nosniff`. Images use a sandbox CSP; PDFs use
the browser's isolated native PDF viewer with scripts and subresources denied.
Other text formats remain raw-only. `.html`/`.htm` also open as raw source
(`preview_kind: "html"`) with an opt-in **Preview** (see "HTML previews"
below). SVG is loaded as an image
resource and PDF uses a native viewer frame, so repository content is never
inserted as active application-origin markup. Chats with a restricted workspace
read policy do not expose binary preview bytes.

## HTML previews

`POST /api/v1/app/chats/:id/coding_html_preview?path=&ref=&mode=` turns a
checked-in HTML file into a snapshot served by the shared preview engine (see
[preview panels](preview-panels.md#repository-html-previews)). The web pod asks
the relay for `/workspace/html-preview`, which
`ChatWorkspace#html_preview_bundle` answers from the checkout:

- The **preview root** is the entry file's own directory. Only files beneath it
  are bundled, entry first, then assets shallowest-first.
- With `ref` (a commit SHA) the bundle is read from git objects at that commit
  and the revision is the full SHA. Without it the live checkout is read
  (tracked and untracked-but-not-ignored files) and the revision is
  `live-<head>+<content digest>`, so any edit changes it.
- Symlinks, submodules, dot-segments, `node_modules`/`.git`/`.syrus`,
  credential-named files, ignored files (live ignore rules, or the `.gitignore` files committed at the selected commit) and anything the chat's
  workspace read policy denies are left out, not followed.
- Caps (`ChatWorkspace::PREVIEW_MAX_*`): 200 files, 2 MB per file, 8 MB total.
  An oversized entry is a 413; oversized assets are skipped (`skipped`), and
  hitting the count/byte cap sets `truncated`. `ChatHtmlPreview` re-checks every
  limit and path on the web side.
- Unreachable relay: the endpoint answers `relay_unavailable` like the other
  coding endpoints and queues a relay refresh.

The mode is the signed-in user's: an explicit `mode` override, else their
`RepositoryPreviewPreference` for the chat's repository. A default of `ask`
with no override answers `409 preview_mode_required` before the relay is
touched. Nothing from the repository (`.syrus.yml`, file contents) feeds this.

## Configuration

### `SYRUS_WORKSPACE_RELAY_PORT`

The TCP port the relay listens on (default `9283`). Set this on the worker if the
default port conflicts with something already running on the host.

### `SYRUS_TERMINAL_HOST`

The hostname or IP that the web container uses to reach the worker relay. The
coding relay reuses the same env var as the terminal relay:

| Environment | Setting |
|---|---|
| Bare-metal / local dev | Leave blank; relay defaults to `127.0.0.1` |
| Docker Compose | Set to the worker service name (e.g. `worker`) |
| Kubernetes | Set from the Downward API field `status.podIP` on worker pods |

### `SYRUS_ROLE=worker`

The relay only starts when `SYRUS_ROLE=worker` is set on the worker process.
This is already set in the Docker image's worker command (`./bin/jobs`) and in
`Procfile.dev`. If you run a custom worker entry point, ensure this env var is
present.

## Relay lifecycle

- The relay starts once when the worker process boots (via `config/initializers/chat_workspace_relay.rb`).
- `coding_relay_address` and `coding_relay_token` are written to `chat_sessions`
  when `ensure_coding_checkout!` runs and the relay is up.
- Both columns are cleared on `reclaim_coding_checkout!` or `cancel_coding_checkout!`.
- The chat payload exposes `coding_relay_ready: true` once the relay address is
  recorded, so the UI can show a loading state while the relay warms up.

## Relay refresh routing (`workspace_storage_key`)

`chat_sessions.coding_relay_address`/`coding_relay_token` are opportunistic:
they only get written by whichever worker most recently confirmed the
checkout on local disk (`ChatWorkspace#write_relay_credentials!`, called from
`ensure_root!`, `attach_repository!`, `ensure_coding_checkout!`, and
`refresh_relay_credentials!`), and `ChatsController` clears both columns on any
transient relay connection failure (worker restart, pod reschedule, a brief
network blip — not just an actually-missing checkout). `ChatCodingRelayRefreshJob`
is the repair path for that cleared state.

That same `write_relay_credentials!` call also stamps
`chat_sessions.workspace_storage_key` with `WorkerStorageIdentity.key` — the
identity of the worker whose local disk holds the checkout. When
`ChatsController#schedule_coding_relay_refresh!` enqueues the refresh job, it
routes it onto that worker's own `resume-<workspace_storage_key>` queue
(the same storage-affinity mechanism `RunJob` uses for retry-from-failed-step)
instead of the plain `chat` queue, so the refresh lands on the worker that can
actually see the checkout. A chat session with no `workspace_storage_key` yet
(no checkout has ever been confirmed anywhere) falls back to the plain `chat`
queue — there is nothing to route to.

`ChatCodingRelayRefreshJob` and `ChatWorkspace#refresh_relay_credentials!`
never re-clone: the checkout may hold uncommitted agent work, and a silent
re-clone would destroy it. If the job is correctly routed to the worker that
recorded the checkout and the checkout is still missing there (genuinely
lost — wiped disk, evicted PVC), it logs an error identifying the chat session
and worker, clears the (already-stale) relay credentials, and stamps
`coding_checkout_prepare_status: "workspace_lost"` with a `coding_checkout_prepare_failure`
message instead of silently no-opping. A chat landing on a worker other than
the one recorded in `workspace_storage_key` (should not happen given the
routing above, but is not treated as proof of loss) logs a warning and leaves
the session untouched.

Each outage gets one automatically queued refresh attempt per chat checkout.
The job records queued, running, succeeded, or failed state and only marks the
attempt successful after an authenticated file-tree read-back proves the new
relay identity is serving that checkout. While that bounded attempt runs, the
workspace panel presents recovery as expected control flow rather than a
browser API error. A terminal failure preserves its timing and diagnostic
message on the chat session and requires an explicit panel retry; retrying does
not replace, reset, or re-clone the checkout.

## Pre-turn checkout and prep visibility

`ChatTurnJob` calls `ChatWorkspace.ensure_coding_checkout!` before building the
Coding Mode prompt. That method creates the writable checkout on first use,
restores a reclaimed checkout when needed, and enqueues `ChatWorkspacePrepareJob`
asynchronous repository prep after creation or restoration. The agent does not
need to initialize the workspace manually; its first step should be normal
inspection/editing inside the reported checkout path.

After an operator accepts `submit_coding_changes`, `CodingHandoffConfirmJob`
captures the current committed HEAD to the immutable handoff branch and starts
the `coding_handoff` workflow. After both steps succeed, the chat checkout stays
at the submitted HEAD so the operator and agent can continue iterating from the
same committed state. The next continuous `submit_coding_changes` uses that
prior submitted HEAD as its stack base and records a `JobDependency` on the
prior handoff Job. Capture failures likewise leave the checkout untouched, so
local work remains available for recovery.

`reset_workspace` is the explicit fresh-main escape hatch. With
`confirm_discard: true`, it resets the checkout to `origin/<default_branch>`,
removes untracked and ignored files, clears the uncommitted-work flag, records
the Coding Mode submit lineage as fresh-main, and enqueues prep again. The next
handoff from that reset checkout starts a new independent stack.

`chat_sessions` stores the latest prep snapshot in
`coding_checkout_prepare_status`, `coding_checkout_prepare_started_at`,
`coding_checkout_prepare_finished_at`, and `coding_checkout_prepare_failure`.
The Coding Mode prompt and chat environment snapshot report the checkout path,
current branch/ref, default branch, and prep status (`queued`, `running`,
`succeeded`, `failed`, or `unknown`). Ordinary Coding Mode turns can still see
and recover from setup failures, but coding Chat Goal continuations wait until
the checkout exists and prep has reached `succeeded`. If prep fails while a goal
continuation is waiting, Syrus records a readiness system event instead of
waking the agent into a half-prepared checkout.

## Multi-worker note

The chat queue must run on exactly one worker pod. Chat workspaces are on local
disk and the relay address recorded in the DB points to that pod. Do not put the
`chat` queue on multiple pods or scale it past one replica. See [Multi-worker architecture](multi-worker.md)
for the full constraint. `workspace_storage_key` routing (above) makes relay
*refresh* resilient to that constraint being violated — a scaled-out `chat`
queue no longer strands the refresh on a pod without the checkout — but it does
not make the rest of Coding Mode (checkout creation, prep, `ChatTurnJob`) safe
to run across more than one `chat`-queue replica; the single-pod requirement
still applies there.
