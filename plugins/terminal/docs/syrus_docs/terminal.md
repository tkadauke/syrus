# Terminal

The terminal gives operators interactive PTY access to the agent's workspace during a workflow run. It ships as the `terminal` plugin, disabled by default.

## Terminal Actions

In Terminal, **New terminal** opens the workspace picker for administrators.
A shell starts only when you select an available workspace. Escape closes
the picker. **Split pane** lets you choose another open session without
starting one. Click a pane to focus it.

For your focused live shell, **Find in terminal** selects matching output
and **Rename session** opens a name field. **Copy selection** requires
selected text and browser clipboard access. **Clear scrollback** asks for
confirmation and clears the local view, leaving the worker replay buffer
intact. **Terminate session** asks before stopping the focused shell.

Use **Remove session** to choose an ended session of yours and confirm
deletion from history. Runtime-managed shells are excluded. When a pane
disappears, a pending confirmation cannot act on the hidden shell.

## Enabling

Enable it from Admin -> Plugins, or:

```ruby
PluginRecord.find_by(name: "terminal").update(enabled: true)
```

Once enabled, a Terminal entry appears in the sidebar (badged with the number of open sessions) and admins see an "Open terminal in workspace" button on each workflow card on the Job page. Only admins can create terminal sessions. The Terminal page's plus menu opens a searchable workspace picker grouped into actionable workflows, retained coding chat workspaces, and live worker scratch targets. Disabling the plugin withholds both, and its API routes return `plugin_disabled`; the Action Cable channel rejects new subscriptions.

The plugin owns `Terminal::Session` (table `terminal_sessions`), `TerminalChannel`, `TerminalSessionJob`, `Terminal::Relay`, its controller, and the SPA route. It reaches the sidebar through `:sidebar_page` and the Job page through the `job.workflow.actions` `:ui_slot`.

## Returning to a session

In Go to… under All, search your running sessions by name or enter a session ID such as `#42`. A result opens the existing session at `/terminal?session=42`. If it has ended or you no longer have access, Terminal leaves all tabs unselected. You can choose another tab yourself. Opening `/terminal` without an ID selects the first running session.

## Architecture

The terminal relay is a TCP server that the worker-side PTY session advertises. The web container connects to it through Docker internal DNS or Kubernetes CNI networking.

### Relay address resolution

`SYRUS_TERMINAL_HOST` controls where the web container looks for the relay:

| Environment | Setting |
|---|---|
| Bare-metal / local dev | Leave blank; `Terminal::Relay` defaults to `127.0.0.1` |
| Docker Compose | Set to the worker service name (e.g., `worker`) so web reaches it via Docker DNS |
| Kubernetes | Set `SYRUS_TERMINAL_HOST` from the Downward API field `status.podIP` on worker pods; web pods connect directly over the CNI network |

Traefik and public ingress are not involved — the relay is internal only.

### Session lifecycle

- Sessions start when an operator opens the terminal panel.
- New sessions created from the picker use a server-side workspace candidate key. Workflow candidates keep the selected workflow path and, when the workflow's `worker_storage_key` has a live `resume-<storage-key>` queue, enqueue the relay job on that storage-affinity queue.
- Scratch sessions are chosen from explicit worker candidates and are labeled as `Scratch on <hostname>`. Exact hostname targeting is only guaranteed when the candidate has a live storage-affinity queue; hostname-only fallback workers enqueue on the generic `chat` queue and are labeled best-effort.
- Chat workspace candidates are only offered for active visible chats with a recorded `workspace_path`; newly created chats that have not materialized a workspace are omitted so the PTY is not started with a missing `chdir`.
- Sessions survive browser navigation; the PTY lives in the worker process until it exits or the operator kills it.
- Sessions die on worker restart or redeploy; a minute tick marks unreachable relays, or worker-started sessions that never advertise a relay, as orphaned. Queue wait time does not make a session orphan-eligible. There is no wall-clock idle timeout for a reachable session.
- Security is enforced by a per-session auth token exchanged over the relay socket after the browser's authenticated Action Cable subscription is authorized.

### Isolation model is network topology, not a firewalled protocol

The relay's isolation comes entirely from where it binds and who can route to
it — `127.0.0.1` for bare-metal/local dev, pod-internal CNI addressing for
Kubernetes — not from any access control on the relay socket itself beyond the
per-session auth token exchange above. A self-hoster who sets `hostNetwork:
true` on worker pods, opens an overly permissive security group / firewall
rule, or otherwise makes worker pod IPs reachable from outside the cluster
network exposes a live, unauthenticated-until-token-exchange shell relay
directly. There is no additional network-layer control (mTLS, IP allowlists,
etc.) enforced by the plugin itself — the deployment's network topology is the
security boundary, so misconfiguring it is equivalent to misconfiguring any
other internal-only service exposed to the wrong network.

## What operators can do

The terminal gives shell access to the workflow workspace (a shallow clone of the repository). Operators can inspect files, run commands, check git state, or debug a stuck agent. Changes made in the terminal are visible to the agent if it is still running.

## Admin API

`/api/v1/admin/terminal_sessions` gives bearer-token admin API clients the same
inspect-and-kill surface the app API gives an individual signed-in user, but
across every user — the same shape as core's `/api/v1/admin/processes`.

- `GET /api/v1/admin/terminal_sessions` — list sessions, filterable by
  `?state=running|finished`, `?user=<email substring>`, and
  `?hostname=<relay host>` (matched against the host portion of
  `relay_address`). Supports `?page`/`?per` (default 50, max 100).
- `GET /api/v1/admin/terminal_sessions/:id` — one session's detail.
- `POST /api/v1/admin/terminal_sessions/:id/kill` — kill the session. This is
  the same write path (`Terminal::KillSession`) the app API's kill/destroy
  actions use: it flips the session to finished/killed so the worker-side
  Relay's kill-poll observes it and sends `SIGTERM` to the PTY.

Session payloads add `state`, `hostname`, `age_s`, and an owning `user`
summary on top of the app API's fields; they never include `auth_token`. With
the plugin disabled, every endpoint answers `plugin_disabled` like the rest of
the plugin's routes.

## Limitations

- Workspace-backed routing depends on live worker/storage queue metadata. If the storage queue is gone, the candidate remains visible for context but falls back to generic relay scheduling.
- Sessions do not persist across worker restarts.
- The relay is not exposed through public ingress; it requires direct network access between web and worker pods/containers.
- Terminal sessions are independent PTYs, not the agent process itself. Killing a terminal session closes that shell without directly cancelling the Workflow or Chat turn.
