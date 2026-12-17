# Container execution

The `container_execution` plugin runs grader commands (and, when
`contained_chat_execution` is on and configured, chat agent turns) in their
own containers. This runbook covers how a deployment gives it somewhere to run
them.

## Why a broker

Anything that can talk to a Docker daemon can start a privileged container
and take over the machine under it. Workers run agents with shell access, so
a worker must never hold a daemon. The execution broker
(`plugins/container_execution/container`, image
`syrus-plugin-container-execution`) holds it instead:

- The worker's backend describes a run (image, command, env, mounts, network,
  limits) and hands it to a small client, `lib/container_execution/
  exec_client.rb`, which `ProcessRunner` supervises like any command. Output,
  exit status, timeouts, silence detection and stops behave as for a local
  process.
- The broker checks the request against its policy and starts the container.
  It refuses root users, images outside the allowed prefixes, bind sources
  outside its roots (after resolving symlinks), `/proc`/`/sys`/`/dev` targets,
  unknown networks and custom seccomp profiles. It always drops every
  capability, sets `no-new-privileges`, runs an init process, and bounds the
  process count.
- When the client goes away -- a stop, a timeout, a SIGKILL -- the broker
  sees the connection close and removes the container. TERM and the other
  stop signals are forwarded first. On start, the broker removes containers a
  previous broker left behind.

The policy assumes hostile requests: an agent running locally on a worker can
read the worker's token and call the broker directly. What it can get that
way is an unprivileged container with access to the roots, which it already
has.

## Kubernetes (Helm chart)

Set `containerExecution.enabled: true`. The chart adds:

- DaemonSet `<fullname>-exec-broker`, one pod per worker node, with a
  privileged `dockerd` container and the broker. They share the daemon's
  socket inside the pod only. The daemon keeps images in
  `containerExecution.dataHostPath` on the node, and mounts the workers' home
  at `/syrus-home`, so paths are the same for workers and daemon. The
  DaemonSet never surges, because two daemons must not share a data
  directory.
- On every worker: the broker's node socket at `/run/syrus-exec`, the token
  file from Secret `secrets.containerExecution` (key `token`, 32+
  characters), and `SYRUS_CONTAINER_EXECUTION_IMAGE` set to the worker image.

Pin `containerExecution.tag` and `containerExecution.dockerImage`. The
broker's pods restart only when their own spec changes, so a normal Syrus
deploy leaves the daemon and its image cache alone. Restarting the DaemonSet
ends the runs in progress on that node.

Give the DaemonSet the same node placement as the workers
(`containerExecution.affinity` / `nodeSelector`). A worker on a node without
a broker sees it as unavailable and runs graders locally.

## Docker Compose

Start the `exec-broker` service with the `container-execution` profile and set
the variables `compose.env.example` lists. The broker uses the host's Docker,
like `plugin-runtime`, and learns where Docker keeps the data volume by
inspecting its own mounts, so no path mapping is needed.

## Rollout

1. Deploy the broker with the plugin disabled. Check
   `ruby plugins/container_execution/lib/container_execution/exec_client.rb
   --info` from a worker: it prints the broker's roots.
2. Enable the plugin. Graders run in containers wherever the broker answers
   and covers their mounts, and fall back to local execution elsewhere.
3. Compare grader outcomes and durations before relying on it.

## Not covered yet

- Workflow agent Runs (implement, review, repair) never ask for a container.
- Pinned runtime images and built devcontainers live in the worker's own
  image store, which the broker's daemon cannot see; through the broker those
  requests stay local.
- Contained chat turns need an MCP socket under the broker's roots, and core
  serves MCP on TCP loopback only.
- Worker-side resource accounting and stall diagnostics see the client, not
  the container; the container's own limits still apply.
- macOS workers have no Docker and keep running locally.
