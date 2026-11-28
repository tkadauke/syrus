---
title: Troubleshooting
description: Common issues and how to debug them.
---

# Troubleshooting

Start from the Job page when you can. It shows the Workflow, each Step,
each Run, the live transcript, and the diff Syrus captured.

## A Run stays queued with host admission deferred

The queued-Run banner reports the admission reason, deferral count and start
time. For `host_resource_semaphore_busy`, it also shows whether compute units,
memory reservations, or measured memory reached the host budget. An idle worker
always admits one Run unless its health sample reports critical memory, disk,
or CPU pressure. Memory diagnostics include measured usage, active and candidate
reservations, the effective budget, and whether the candidate reservation came
from command-attributed evidence or a conservative fallback.

An immutable-source distributed grader rejected for critical local pressure or
a full host resource guard can move immediately to another live,
capability-compatible worker with healthy headroom. The banner diagnostics
identify the rejecting worker, alternatives considered, and the selected
routing decision. Reroutes use a hostname-specific queue, so they remain
worker-specific even when multiple workers share storage. If all eligible
workers are pressured, Syrus schedules a
bounded backoff rather than repeatedly bouncing the grader between workers.

Fresh installs leave soft admission control disabled, so Docker Compose needs
no CPU, memory-reservation, or staggering tuning by default. The guidance below
applies when an admin has enabled admission control for a shared instance.

In Docker Compose, `SYRUS_WORKER_CPU_LIMIT` determines host compute capacity and
the capacity-unit fallback used by agentic and grader Runs. Deterministic
compute such as `prepare` uses command-attributed memory evidence when available
and otherwise a fallback bounded at 1 GiB, so lowering CPU parallelism does not
make every prepare reserve most of the host's memory. Set the variable to the
CPU budget actually available to the worker. Increase Docker Desktop's memory
setting when measured or command-attributed demand is genuinely close to the
limit; repeated bounded-fallback decisions indicate that more command profile
samples would improve the estimate.

## A Workflow waits with `worker_environment_check_failed`

Every worker checks at startup, and about every 15 minutes after, that its
toolchain works: the workflow data root supports `flock`, hardlinks and rename
and has free space, temp space is writable, `git` and the CLIs a step needs
start, a C extension compiles, mysql2 can find a usable MySQL client, and the
browser tools and agent CLIs start. A worker that failed a check stops taking
the steps that need it instead of starting them and failing; a repository whose
`Gemfile.lock` has mysql2, for example, is kept off a worker without a working
MySQL client. When no live worker passes, the Workflow waits with
`no_capable_worker` and the reason `worker_environment_check_failed`, and
starts on its own once a worker's next check passes.

The admission details and worker health name each failed check with its
reason. Fix the toolchain on the worker, then run
`bin/rails syrus:worker_environment_smoke` there (or
`bin/worker-environment-smoke` without Rails) to confirm before waiting for the
next periodic check.

## A chat turn remains active after a worker dies

Syrus reconciles chat turns whose worker process disappears. A turn lost when
Solid Queue prunes a dead worker is retried with bounded backoff; a turn whose
job failed normally is marked failed instead, clearing the active-turn state.
The retry re-runs the same logical turn without adding a duplicate user
message and resumes provider state when it was persisted before the crash.

While a turn remains active, the chat page also reduces its fallback polling
rate from every 3 seconds to every 10 seconds and eventually every 30 seconds.
This limits browser and server load if worker-death detection itself is
delayed.

## The poller never picks up my issue

Syrus polls GitHub issues about every five minutes, so first wait one poll
cycle unless you used **Poll now** or delegated the issue from Syrus.

Check these in order:

1. The repository is registered in Syrus under the same owner/name as
   the GitHub repo.
2. Repository polling is enabled.
3. The GitHub issue is open. Syrus ignores closed issues and pull
   requests during issue ingestion.
4. The issue has the repository's trigger label. The default is `syrus`,
   but each repo can use a different label.
5. The issue does not have `syrus-skip`.
6. If the issue should attach to an Epic, it uses the explicit
   `<!-- syrus-epic: #123 -->` marker comment. Visible `Epic: #123` prose is
   ignored for routing. The target must be an Epic ingested from a GitHub issue
   for the same user; operator-created, Linear-origin, and other-user targets
   remain unattached and leave an `epic_marker_ignored` activity with the reason.
7. The user's GitHub token is present and can read the repository.
8. The GitHub credential is not currently rate-limited. Syrus delays
   autonomous repository polls until GitHub's reset time when quota is
   exhausted.
9. If the issue was labeled during downtime or another ingestion gap and was
   not edited afterward, wait for the repository's full reconcile window. The
   default is 24 hours and admins can tune it with
   `repository_full_poll_interval_hours`.
10. A worker is running the default queue, where
   `PollAllRepositoriesJob` and `PollRepositoryJob` run.

To force a quick check from the UI, open the repository in Syrus and use
the GitHub issues panel to delegate the issue. That adds the configured
trigger label through the same GitHub token Syrus will later use.

See [Issue Authoring](/docs/issue-authoring) for the complete label, Epic,
dependency, and pending-reference contract.

In Kubernetes, check the worker logs:

```bash
kubectl -n <namespace> logs deployment/syrus-worker -c syrus-worker --tail=300
```

In Docker Compose:

```bash
docker compose logs --tail=300 worker
```

## The agent never handles my failing CI check

Syrus reacts to completed GitHub Check Runs on PRs that belong to open
Syrus Jobs. It does not react to arbitrary PRs unless they are attached
to a Syrus Job.

Check:

1. The PR was opened by Syrus or is associated with an open Syrus Job.
2. The failing CI provider reports GitHub Checks for the PR head SHA.
3. The check run is completed with a failed conclusion such as `failure`,
   `timed_out`, `action_required`, `cancelled`, or `stale`.
4. The user's GitHub token can read check runs.
5. The Job has not already hit the rolling CI failure cap: three
   `ci_failure` Workflows per 24 hours.
6. If the base is not known healthy, at least one named check fails only on
   the PR. Syrus waits when every failure is inherited from the base or it has
   no base failure evidence to compare.

If the token lacks Checks read access, PR-comment handling may still
work while CI-failure handling logs a permission warning.

## The agent ran but produced no diff

This usually means one of three things:

- The prompt did not ask for a concrete repository change.
- The agent decided no change was appropriate.
- The agent could not install dependencies, run tests, or write files in
  the workspace.

Open the Run transcript. Look for the last tool calls and the final
answer. If the agent spent most of the run discovering how to install the
project, add a `.syrus.yml` `prepare` section:

```yaml
prepare:
  - npm ci
  - npm test -- --runInBand
```

If the Workflow fails at the `prepare` Step, the agent has not started
yet. Open the prepare Step details to see the failed setup command, its
working directory, exit status, and the final output tail from the
installer or setup command.

For cron Jobs, no diff can be a successful result. Scheduled prompts
should explicitly say what counts as "nothing to do" so the agent can
close cleanly instead of inventing work.

## `syrus checkout` failed in a post-checkout hook

Post-checkout hooks run after the CLI has already switched to the Syrus
branch. When a `.syrus.yml` `hooks.post_checkout` command exits non-zero,
the CLI prints the failed command and exit code, then stops.

Check the command output first. Most failures are local environment
issues: missing dependencies, a database that is not running, a failed
migration, or a package-manager lockfile problem. Rerun the printed
command from the repository root after fixing the local issue.

To inspect the branch without running hooks, bypass them for one
checkout:

```bash
syrus checkout --no-hooks JOB-123
```

The checkout is not rolled back when a hook fails. If you bypass hooks,
run any required local setup manually before testing the branch.

## PR creation failed

Common causes:

- The GitHub token cannot push to the repository.
- The default branch configured in Syrus does not exist.
- Branch protection or organization policy blocks branch creation or
  pushes from the token.
- A branch with the same Syrus branch name already exists and is not in
  the state Syrus expects.
- The agent produced no diff, so there was no PR to open.

Check the `pr_open` Step transcript first. Syrus logs the Git command and
GitHub API error there. Also verify that the token-bearing push URL is
constructed only at push time; do not paste raw logs containing tokens
into chat or tickets.

## How do I read the transcript?

The Job page renders each Run's transcript inline. The full transcript
viewer parses retained Claude and Codex session JSONL into assistant
messages, tool calls, tool results, and system events where possible.
If the provider session is missing or truncated, Syrus includes the
Run's `JobLog` rows as fallback transcript events.

Admins also get a full transcript viewer:

```text
/admin/runs/<run_id>/transcript
/admin/runs/<run_id>/transcript/download
```

The inline transcript is stored as `JobLog` rows. Provider JSONL
transcripts may be retained for debugging while failed or cancelled runs
are still useful to inspect. Succeeded transcripts may be pruned.

For deployment logs, use the platform:

```bash
# Docker Compose
docker compose logs -f worker
docker compose logs -f web

# Kubernetes
kubectl -n <namespace> logs -f deployment/syrus-worker -c syrus-worker
kubectl -n <namespace> logs -f deployment/syrus-web -c syrus-web
```

The transcript you usually want is in the Syrus UI, not raw container
stdout.

## How do I cancel a Job?

Open the Job and click **Cancel & close**. Syrus cancels any active Runs
and closes the Job thread. Follow-up polling for PR comments and CI
failures stops for that Job.

If you want to stop one active Run but keep the Job open for a retry, use
the Run-level stop action on the Job page.

For PR-level opt-out, add the `syrus-stop` label to the PR. The next PR
poll closes the Job with reason `syrus_stop`.

## How do I retry a failed Workflow?

Use the failed Workflow's retry action when it is available. Syrus
reopens the failed Workflow and failed Step, creates a new Run, and
continues from the same workspace.

Use **Run again** when you want a fresh follow-up Workflow on the same
Job and branch. Add replay context if the previous attempt failed for a
specific reason.

If the workspace has already been cleaned up, retry-in-place is no longer
available. Use Run again or start over.

Retry, Start over and Reset Job differ: Retry continues from the existing
branch; Start over closes the Job as replaced and creates a new Job; Reset Job
(failed Jobs only) keeps the same Job and its history but discards the PR,
branch, checkpoints and workflows and restarts on the current base.

## MySQL connection issues

In production, Syrus uses separate Rails database roles for primary,
cache, queue, and cable. In small deployments these can point at the
same MySQL server, but the environment variables still need to be
available to both web and worker processes.

Check:

- `DB_HOST` resolves from inside the container or pod.
- `SYRUS_DATABASE_PASSWORD` is present.
- The three `ACTIVE_RECORD_ENCRYPTION_*` keys are present, or
  `RAILS_MASTER_KEY` is present for a deploy that keeps those keys in
  Rails credentials. Processes that touch encrypted credentials need one
  stable source of encryption keys.
- MySQL is accepting connections from the web and worker network.
- Migrations have run for primary, cache, queue, and cable databases.

In Docker Compose, the most common mistake is starting the web container
before MySQL is healthy. Restart the web and worker after the database is
ready:

```bash
docker compose restart web worker
```

In Kubernetes, exec into the web pod and run a Rails database check:

```bash
kubectl -n <namespace> exec deploy/syrus-web -- bin/rails runner 'puts ActiveRecord::Base.connection.select_value("select 1")'
```

If `db:prepare` reports errors for cache, queue, or cable while the
primary database migrated, fix the missing database role instead of
assuming the app is fully prepared.

Fresh production installs use MySQL migrations from zero. The
development/test `db/schema.rb` is a SQLite dump and is not the source
of truth for production database initialization.

## Scheduled tasks are not firing

Check:

1. The task is not archived.
2. The task state is `scheduled`, not `paused`, `auto_paused`, or
   `fired`.
3. The owning user's **Pause scheduling** setting is off.
4. The cron expression fires at most once per hour, is interpreted in
   UTC, and produces a future scheduled time.
5. The previous scheduled PR is not still open when
   `pr_pileup_policy` is `skip`.
6. The default queue worker is running `PollScheduledTasksJob`.

If the task repeatedly failed, Syrus may auto-pause it after the
configured failure threshold. Unpause the task after fixing the underlying
prompt, credentials, or repository problem.

## The agent burned through my Anthropic or OpenAI credits

First stop the active work: cancel the Job or stop the active Run.

Then reduce future exposure:

- Lower **Max turns** under **Agent Settings**. The default is `200`.
- Keep scheduled tasks on `skip` pileup unless parallel scheduled PRs are
  intentional.
- Avoid broad prompts like "clean up the repo." Ask for a bounded file,
  failing test, warning, or subsystem.
- Add `.syrus.yml` prepare commands so the agent does not spend turns
  rediscovering dependency setup.
- Disable repository polling while you investigate noisy triggers.

Repo-level and account-level dollar budgets are roadmap work. Until they
ship, max-turns, cancellation, prompt scope, and scheduled-task policy
are the practical controls.

## Tailscale isn't connecting

Tailscale runs in its own privileged container, started by Plugin Runtime,
not the worker. Most connection problems come down to one of these:

1. **The plugin is disabled, or has no auth key.** Enable it from
   **Admin → Plugins** and set `auth_key` (`TS_AUTHKEY`) under its config.
   With no auth key, Syrus never asks for a container at all — check
   **Admin → Plugin Services** for an `error` state on the `tailscale` row
   and read its message.
2. **`plugin-runtime` itself is down or unreachable (missing runtime).**
   Tailscale's container can only be started by the runtime manager. On
   Docker Compose, confirm the `plugin-runtime` service is up:

   ```bash
   docker compose ps plugin-runtime
   docker compose logs --tail=200 plugin-runtime
   ```

   **Admin → Plugin Services** shows `unavailable` for every service,
   including `tailscale`, when the manager can't be reached — that is a
   different problem from the Tailscale container being unhealthy (next
   item), so check the state field rather than assuming.
3. **The container is running but unhealthy.** `Admin → Plugin Services`
   shows `unhealthy` past the health-check grace period. Use that page's
   **Logs** panel on the `tailscale` row, or:

   ```bash
   docker compose logs -f plugin-runtime   # the manager's view of the container
   ```

   Then **Restart** it from the same page. A stale or revoked auth key is
   the most common cause — rotate it in `auth_key` and restart.
4. **The daemon is up but not connected.** `/admin/tailscale` shows
   `daemon_running: true, connected: false`. This usually means
   `tailscale up` is still authenticating, or the auth key was revoked —
   check the container logs (previous item) for the actual `tailscaled`
   error.
5. **Kubernetes / external installs.** The runtime manager never runs
   under Kubernetes, so Tailscale is always deployed externally there —
   you run the privileged workload yourself and point Syrus at it with
   `SYRUS_PLUGIN_SERVICE_TAILSCALE_URL`. `Admin → Plugin Services` is
   read-only in this mode; there is nothing for Syrus to start, stop, or
   restart.

See the [Features](/docs/features#tailscale) page for the full picture and
`GET /api/v1/app/admin/tailscale/status` for the machine-readable status
payload.

## An admin action failed or still shows old data

Admin mutation errors are shown next to the control that failed. Maintenance
tasks, user controls, operator-console settings, and Work Unit visibility also
refresh their data after a failure, which is especially useful when another
operator changed the same record first.

The Processes page refreshes automatically while processes are active and
asks for confirmation before sending `SIGKILL`. GitHub App installation
refreshes show that synchronization was queued, then poll briefly for the new
sync result. If either action reports a conflict, use the refreshed row or
status before retrying.

## The data volume is filling up

Syrus warns in the UI when the worker data volume (`SYRUS_DATA_ROOT`) is
nearly full. On single-host Docker installs, that volume shares its disk
with Docker's own image store, so the space is often consumed by old,
unused Docker images rather than by Syrus data — superseded Syrus backend
images left behind by updates are the most common culprit. The desktop
app cleans those up automatically once an updated backend is confirmed
healthy, keeping only the image the last update replaced, for up to seven
days, as a rollback. Images from other sources still accumulate.

Check Docker's image store first:

```bash
docker image prune -a
```

Caution: that removes **all** images not used by a container, not just
Syrus ones.

If the image store isn't the problem, inspect retained workflow
workspaces under `$SYRUS_DATA_ROOT/workflows` and clean up workspaces
left by finished Workflows. If cleanup is not enough, resize the data
volume before clone, prepare, or landing jobs start failing.

Active Workflows recover automatically when their owning worker or workspace
storage is lost. Syrus reconstructs the checkout from a verified source
snapshot, durable branch, or published agent checkpoint and resumes the
grader collector when that is safe. A recovery source must match the latest
successful code-changing step exactly; valid but older snapshots are rejected,
and stranded immutable graders are requeued before their collector. Resumed
Runs go back to the worker that rebuilt the checkout, and a review step fetches
the commits it reviews from published checkpoints when the rebuilt checkout
lacks them, rerunning in place rather than redoing the implementation. If the
exact implementation cannot be reconstructed without replaying mutable work,
Syrus fails the attempt as a retryable infrastructure failure and starts a
fresh Workflow automatically; the Job should not remain indefinitely running
behind the lost workspace. The failed Run remains the causal failed Step in the
workflow graph, while downstream Steps that never started appear as cancelled.
For manual recovery, use **Retry implementation** to create a fresh Workflow;
an in-place **Retry failed step** is intentionally unavailable because the old
workspace cannot be resumed safely.
