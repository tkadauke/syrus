# Deploying Syrus

## Two-version compatibility

A rolling deploy always runs two versions against one database, so every
release must be compatible with the one before it in both directions: new code
against the old schema, and old code against the new schema. Both halves have
caused production incidents here. The rule, the expand/migrate/contract
sequence, and how to read a new column defensively are in
[Rollout Compatibility](../conventions/rollout_compatibility.md).

## Draining in-flight work

A deploy never waits for work to finish, and a restart should lose as little
of it as possible. Compute workers roll with `maxSurge` and `maxUnavailable: 0`:
each node starts the new pod next to the old one, the new pod takes all new
work as soon as it is ready, and the old pod drains. On SIGTERM a SolidQueue
worker stops claiming jobs and waits `SOLID_QUEUE_SHUTDOWN_TIMEOUT` seconds for
the ones it holds (SolidQueue's own default is five seconds, which killed every
running grader on every deploy); the pod's termination grace must exceed it.
The worker's stop hook also marks its process record draining
(`Syrus::QueueDrain`), so queue liveness and routing stop treating it as a
consumer at once: work waiting on its private `worker-<hostname>` queue is
re-routed on the next reconciler pass instead of sitting until the pod exits.

The rollout counts as done once every node has a ready, non-terminating pod on
the new template. A DaemonSet's own status is not enough: Kubernetes counts a
node as updated only after its old pod is gone, so waiting on the status waits
out the whole drain, times out, and unwinds a successful deploy into a
rollback. `RolloutWait` therefore reads the pods of a surging DaemonSet, and
`Verifications` asks the newest ready pod that is not terminating, never a
draining one. Old code keeps running against the new schema for as long as a
drain lasts, which is why two-version compatibility above is not optional.

To prove a cluster drains, enqueue a few `DrainProbeJob`s (each holds a `runs`
worker thread for the given seconds), deploy, and check that every probe's
SolidQueue job finished rather than landing in the failed executions:

```bash
bin/rails runner '3.times { DrainProbeJob.perform_later(900) }'
```

## Client behavior during a rollout

The web Deployment runs `replicas=2` with `RollingUpdate(maxSurge=1,
maxUnavailable=0)`, so a ready pod exists throughout — but the ingress can
still answer `502` for the moment it keeps routing at a pod that has begun
terminating. In a browser tab that is a flicker; in an installed PWA it
replaces the app with a proxy error page the user cannot reload from, because
there is no address bar.

`app/views/pwa/service_worker.js.erb` closes that gap. It is registered from
the SPA layout and does exactly two things: it precaches
`/pwa/unavailable`, and it intercepts **navigation** requests only. When one
fails outright or returns `502`/`503`/`504`, it serves that cached page, which
polls `/up` with backoff and navigates back to the original path (remembered
in `sessionStorage` before the failure) once a backend answers.

What it deliberately does not do:

- **It caches no application assets.** A caching worker in front of digested
  Vite bundles is how a client ends up pinned to a build that no longer
  exists. Every request except a failed navigation is passed straight through.
- **It does not swallow application errors.** A `500` from Rails is the app's
  own error, not a rollover, and passes through to the app's error page; only
  gateway statuses are treated as "still coming up".
- **It is not a substitute for a graceful drain.** The fallback hides the
  symptom. Eliminating it means the ingress stopping routing at a pod before
  that pod stops accepting connections — a `preStop` drain delay on the web
  pods in the infrastructure repo.

The cache name carries the build SHA, so each deploy's worker drops the
previous cache on activate. `/service-worker.js` is served `no-cache` and
`skip_forgery_protection`, because Rails' cross-origin JavaScript protection
otherwise rejects a `.js`-format response fetched as a worker.

## Keeping deploys fast on a small build disk

The worker image is ~12GB, almost all of it the `worker-deps` toolchain stage.
Two things keep a routine code deploy from rebuilding and re-shipping it:

- **Toolchain image.** `bin/deploy` builds `worker-deps` as its own image,
  `ghcr.io/tkadauke/syrus-worker-deps:<digest>`, where the digest covers only
  the Dockerfile text that stage is built from (comments and code stages do
  not count). worker-dev is then built `FROM` it via the `WORKER_DEPS_IMAGE`
  build argument. The registry, not the build machine, is the cache: an
  unchanged digest is reused (and pulled locally only if missing), one local
  copy is kept, and the local BuildKit cache can be pruned freely. Nodes keep
  the toolchain layers they already have and pull only the code layers.
  `SYRUS_WORKER_DEPS_REFRESH=1` forces a rebuild to take newer upstream
  packages; `SYRUS_WORKER_DEPS_IMAGE=0` builds the in-file stage as before.
- **Overlapped pre-pull.** Every cluster's pre-pull DaemonSet starts as soon
  as the images are pushed, so production's nodes pull while staging rolls
  out; each cluster's rollout then only waits for its own pull.

## Building the images on GitHub (`--from-github`)

A plain `bin/deploy` builds every image on the operator's machine: linux/amd64
under Rosetta emulation on a Mac, then many gigabytes pushed to GHCR over a
home uplink. `bin/deploy --from-github [SHA]` leaves the build to GitHub
Actions and does only the cluster half here.

### The workflow and its runner

`.github/workflows/deploy-images.yml` runs **on dispatch only**:
`workflow_dispatch` with a required `sha` input, the full SHA of a commit
already on `main`. Nothing builds on push; `bin/deploy --from-github` dispatches
the build of the commit it deploys, so only deployed commits are built. Both of
its jobs run on a dedicated self-hosted runner,
`runs-on: [self-hosted, linux, x64, syrus-deploy-images]`, so a deploy never
queues behind the repository's PR CI on GitHub-hosted runners. Only this
workflow names that label.

The workflow is a thin caller of the release spine `_build-app.yml` — the same
build definition releases and test builds use — asking for its backend job
only: `image_set: deploy`, `backend_arches: ["amd64"]`, `build_apps: false`
(no CLI, no desktop app, no Mac worker tarball, no signing), and
`backend_runner` set to the self-hosted runner's labels. `backend_runner` is
empty for releases and test builds, whose legs keep their hosted runners
(`ubuntu-latest` for amd64, `ubuntu-24.04-arm` for arm64). On the runner,
`bin/build-deploy-images` builds exactly the image set `bin/deploy` builds,
named by the same code in `lib/deploy`:

- `ghcr.io/tkadauke/syrus:<sha>` (Dockerfile target `app`)
- `ghcr.io/tkadauke/syrus-worker-dev:<sha>` (target `worker-dev`, `FROM` the
  toolchain image)
- `ghcr.io/tkadauke/syrus-worker-deps:<dockerfile digest>` (target
  `worker-deps`, reused while its Dockerfile text is unchanged)
- one `ghcr.io/tkadauke/syrus-plugin-<name>:<sha>` per container-backed plugin

`<sha>` is the commit's first 10 hex digits (`git rev-parse --short=10`), on
both sides: a bare `--short` grows with the object count and would name the
same commit differently on a Mac checkout and a CI clone. The build reads the
release registry cache (`syrus-backend:buildcache-amd64`) and writes its own
`<registry>:buildcache-deploy-amd64` refs, so it never evicts a release's
cache. Every image is pushed by digest and tagged only after the whole set
built and the worker image passed its native-build smoke check, so a tag
existing means the set is complete. It moves no channel tag. The digest each
tag resolves to is recorded in the `deploy-images` run artifact
(`deploy-images.json`), the `deploy_manifest` workflow output, and the run
summary. The release path builds with `--provenance=false` and attests
nothing, so there is no provenance attestation to check here either.

The self-hosted runner is a long-lived runner with a real Docker daemon
(Docker-in-Docker; the smoke check pulls and runs the worker image) and a
persistent disk. The spine's steps branch on `runner.environment` for it:

- the hosted-runner disk reclaim (`Free disk space`) is skipped; instead
  `Tidy the self-hosted Docker cache` removes stopped containers and images
  older than a week, and clears a buildx builder a crashed run left behind;
- the buildx builder has a fixed name (`syrus-persistent`) and keeps its
  BuildKit state volume between runs (`keep-state`), so the next build starts
  warm;
- `bin/build-deploy-images --keep-build-cache` drops only week-old BuildKit
  cache before the smoke check, instead of all of it as on a hosted runner;
- `Ensure Ruby for bin/build-deploy-images` installs Ruby (>= 3.1, stdlib
  only) when the runner has none.

The login (`GITHUB_TOKEN` under `packages: write`) and the registry caches are
the same as on a hosted runner.

Each commit has its own concurrency group and is never cancelled: a second
dispatch of a commit waits for the first instead of building beside it, and
builds of different commits queue for the one runner.

The runner itself is defined in the homelab infrastructure repository (a
single-replica Deployment in production: the official
`ghcr.io/actions/actions-runner` image plus a `docker:dind` sidecar, with the
Docker data root and the runner's work directory on the node's local NVMe),
registered on `tkadauke/syrus` only. Its one-time setup is below.

### What `bin/deploy --from-github` does

1. checks the tree is clean and the commit is on GitHub (an unpushed commit
   has no build);
2. finds the newest Deploy images run named after that commit:
   - **none:** dispatches one —
     `gh workflow run deploy-images.yml --repo tkadauke/syrus --ref main -f sha=<full sha>`
     — exactly once, then waits for GitHub to list it;
   - **succeeded:** reuses it at once, without building anything;
   - **queued or in progress:** waits for it, printing its link and state;
   - **failed or cancelled:** stops the deploy at once with the run's link and
     `gh run rerun <id> --repo tkadauke/syrus --failed`. It never retriggers a
     failed build itself; once a rerun or a new dispatch exists, the next
     deploy waits for that one, since the newest run wins.

   The wait is bounded by `GITHUB_IMAGES_TIMEOUT` (default 60m) and polls
   every `GITHUB_IMAGES_POLL_INTERVAL` (default 20s); a run that never appears
   times out with the dispatch command;
3. downloads the run's manifest and requires it to name this commit, this tag,
   linux/amd64 and exactly the image set this checkout deploys;
4. asks the registry what every `<registry>:<sha>` resolves to and requires
   the digest GitHub recorded — the pins that follow name those tags;
5. retags `:deployed` to those digests in the registry (a manifest write; no
   layer is uploaded), as a local build's push does. A deploy never moves
   `:latest`: the plugin repositories are shared with public releases, and
   docker-compose.yml and install.sh pull their `:latest`;
6. runs every cluster step unchanged: the Mac worker release, pre-pull,
   migrations, Flux and live pins, rollout waits, verifications, release
   tags, and the Mac worker wait. `SYRUS_APP_HOST` is still required for the
   Mac workers.

Nothing is built or pushed from the deploy machine, and nothing is written
inside the checkout (the manifest is downloaded to a temporary directory), so
it is safe from the dedicated deploy worktree. The eager-load probe still
runs when the deployed commit is the checkout's HEAD and is skipped when an
explicit SHA names another commit. `--dry-run` with `--from-github` asks
GitHub and the registry once, does not wait, and records the dispatch (when
the commit has no run) and the `:deployed` retags in the command stream.
`--from-github` cannot be combined with `--skip-build`, `--build-only` or
`--build-locally`.

### Making it the default

**Building locally stays the default.** Once the runner has carried real
deploys, the operator flips the default by setting `SYRUS_DEPLOY_FROM_GITHUB=1`
in the deploy machine's environment (for example in the shell profile the
deploy runs from). A plain `bin/deploy` then deploys HEAD's GitHub-built
images, exactly as `bin/deploy --from-github` does; an explicit
`--from-github SHA` still names another commit. The local build remains the
fallback for a GitHub outage or a broken runner: `bin/deploy --build-locally`
builds here whatever the switch says, and `--skip-build` and `--build-only`
are local modes too. Unset the variable (or set it to `0`) to go back.
`bin/deploy-legacy` knows neither the switch nor `--build-locally`.

### Expected timings

Estimates; the first runs will tell. The dispatch is picked up by the idle
runner within seconds — no hosted-runner queue. With the toolchain image
unchanged and a warm local cache, the build is roughly 5–10 minutes of native
amd64 work plus the layer upload to GHCR from the homelab uplink (only the
layers that changed; the toolchain image is reused). A toolchain change, a
cold cache (a new runner node or a wiped cache directory) or the first build
after setup is closer to 25–35 minutes. A commit that was already built is
reused in seconds. The cluster half takes as long as it always has.

### One-time setup

**The runner.** It needs a registration credential the infrastructure
repository does not hold: a **fine-grained personal access token** with
resource owner `tkadauke`, repository access *Only select repositories:
`tkadauke/syrus`*, and the single repository permission
**Administration: Read and write** (the minimum GitHub accepts for minting
repository runner registration tokens; *Metadata: Read* is added
automatically). The runner exchanges it for a one-hour registration token on
every start and unsets it before any job runs. Store it as:

```sh
KUBECONFIG=~/.kube/config-production kubectl create secret generic \
  syrus-deploy-runner-github -n syrus-deploy-runner-production \
  --from-literal=token=<the PAT>
```

(the namespace exists once Flux has applied the runner). Then check
**Settings → Actions → Runners** on `tkadauke/syrus`: the runner
`syrus-deploy-runner` appears idle with the label `syrus-deploy-images`.
Repository-level self-hosted runners need no further switch on a personal
repository; if **Settings → Actions → General** limits which actions may run,
`actions/*` and `docker/*` must stay allowed.

**Package access.** The workflow needs no repository secrets: it pushes with
`GITHUB_TOKEN` under `packages: write`. That token can only push to a package
that grants this repository write access, and the deploy packages were first
created from a Mac with a personal token. For each of `syrus`,
`syrus-worker-dev` and `syrus-worker-deps` (and any `syrus-plugin-*` package
not already written by the test-build workflow), open the package's settings
on GitHub, **Manage Actions access**, add `tkadauke/syrus`, and give it the
**Write** role.

**The deploy machine.** `gh` must be installed and logged in
(`gh auth status`) with access to the repository's runs and artifacts, and
with permission to run workflows (`gh auth login`'s default `repo` scope
covers it; a fine-grained token needs *Actions: Read and write*) — the deploy
dispatches the build. The GHCR token `bin/deploy` already reads
(`~/.config/syrus/ghcr-token`) is still used to read digests and move
`:deployed`.

## macOS workers

Every deploy that includes production also updates the native macOS workers:
it publishes the signed Mac worker release before touching a cluster,
activates it right after production's migrations, and waits for every live
Mac worker to run it. A Mac worker that does not catch up fails the deploy
without rolling the cluster back; until it updates it takes no work. The
phase is described in
[macOS worker updates](macos_worker_updates.md#every-deploy-updates-the-mac-workers);
everything else about Mac hosts starts at the
[macOS workers hub](macos-workers.md).

## Syrus Kubernetes rollout ordering

`bin/deploy` is a Ruby program. It loads no Rails -- it runs on an operator's
machine, against a cluster, before the image it is deploying exists -- and its
implementation lives in `lib/deploy/`, one file per phase, with
`lib/deploy/cluster_rollout.rb` holding the order a rollout runs in.

`bin/deploy --dry-run` changes nothing and prints the sequence of commands a
deploy would run, one `DRYRUN <command>` per line. Reads still execute, because
almost everything the deploy does is derived from live cluster state, and a dry
run that could not read would describe a deploy against a cluster it never
looked at. `DRY_RUN_STREAM=path` captures the stream to a file for diffing.

The previous Bash implementation is kept as `bin/deploy-legacy`. It takes the
same flags, including `--dry-run`, so the two can be compared rather than
trusted, and it is the fallback if the Ruby one is ever in doubt.

Syrus's own `bin/deploy` applies database migrations as an explicit
pre-rollout step. After images are built and pushed, and after Flux is
suspended/image overrides are pinned, the script creates a one-shot
`syrus-db-prepare-*` Kubernetes Job from the `syrus-web` deployment's runtime
environment. That Job runs the newly built app image with `./bin/rails
db:prepare` and must complete before any live workload is pointed at the new
SHA -- the web, worker, preview, and plugin service workloads alike.

Workloads are discovered by image rather than named in the script: every
container (init containers included) of a Deployment, DaemonSet, or StatefulSet
whose image repository is one Syrus publishes is pinned to the deploy's SHA, at
whatever tag or digest it currently runs. Changing the image is the only
rollout trigger; `bin/deploy` never issues a `kubectl rollout restart`, because
Flux strips the imperative annotation when it resumes and would replace every
pod a second time.

While that work runs, a cluster-side watchdog guarantees that Flux is resumed
if the deploy process exits before its cleanup runs. By default,
`FLUX_SUSPEND_TTL` is derived separately for each cluster from the enabled
pre-pull timeout, both migration budgets, discovered core and plugin rollout
targets, one additional rollout window, and `FLUX_SUSPEND_SLACK` (default
`5m`). Operators may set `FLUX_SUSPEND_TTL` to a fixed number of seconds, but
`bin/deploy` warns when that override is shorter than the computed budget.

This deliberately trades "new code against the old schema" for "old code
against the new schema" during the rollout. That is the safe direction only
when migrations are backward compatible with the currently running release:
add columns/tables/indexes first, keep old readers and writers working, and
land destructive or contract migrations only after the old code is no longer
running.

The web deployment *also* runs `db:prepare`, in its own `db-prepare`
initContainer, on every replica at every boot. Rails serializes migrations with
a MySQL advisory lock, so the pre-rollout Job and a web pod that happens to be
starting at the same moment -- a Flux reconcile mid-deploy, an eviction, a
crash-restart, or both replicas booting together -- race for it, and the loser
aborts with `ActiveRecord::ConcurrentMigrationError`. Losing that race means
another process is already applying the same migrations, so `bin/deploy` deletes
the Job and retries: `DB_PREPARE_ATTEMPTS` attempts (default `4`), waiting
`DB_PREPARE_RETRY_DELAY` seconds (default `20`) between them. Only that specific
error is retried -- a migration that genuinely failed stops the deploy on the
first attempt, and the failure message distinguishes a Job that failed from one
that ran out of its budget.

Before each retry, and before giving up, `bin/deploy` asks whether the work is
still outstanding at all: `db_prepare_satisfied` runs a short Job on
`${REGISTRY}:${SHA}` that exits zero when `needs_migration?` is false. The
process that won the lock runs the same migrations from the same image, so by
the time the loser is told "another migration is running" the schema may
already be where this deploy wants it, and continuing is correct. The probe
runs on the image being deployed rather than against a live web pod on purpose:
a running pod answers from the old image's `db/migrate`, which cannot contain
this release's migrations, and would report "nothing pending" for a database
that is genuinely behind.

That check exists because its absence cost a production deploy. Every attempt
lost the race to a web pod's `db-prepare` initContainer, the Job exhausted its
attempts, and `bin/deploy` rolled the image overrides back -- while the
migration had already been applied successfully by the pod that won.

### Warm web boot and worker liveness

A web container's entrypoint runs `./bin/rails db:prepare
syrus:schema_cache:dump` before Puma: in the same Rails process that just
migrated, it dumps Active Record's schema cache (`db/schema_cache.yml`,
`db/<name>_schema_cache.yml`) from the live databases, and
`config/initializers/schema_cache_warmup.rb` defines every cached model's
attribute methods before Puma binds. A new pod therefore answers `/up` only
once warm, instead of spending its first requests on lazy per-model `SCHEMA`
queries. The dump cannot be baked into the image -- the build has no MySQL, and
a SQLite-derived cache would carry the wrong column metadata. Rails' schema
version check stays on, so a dump older than the database (a migration applied
by a newer pod, a reused container filesystem) is ignored and lazy loading takes
over. Neither step can fail the boot, and readiness never queries the database.

Worker pods' `bin/healthcheck` liveness probe counts only heartbeats from this
pod's own SolidQueue processes (matched on hostname, which SolidQueue records as
the pod name), so one wedged pod is restarted even while other workers
heartbeat. A container younger than `HEALTHCHECK_STARTUP_GRACE_SECONDS`
(default 120) passes without a heartbeat while its supervisor registers, and an
unreachable queue database still passes: killing workers cannot fix MySQL.

### Two migration budgets, not one

Getting a migration pod running and applying migrations are separately
budgeted, because they fail for unrelated reasons and on unrelated timescales:

- `MIGRATION_START_TIMEOUT` (default `5m`) covers scheduling the pod, pulling
  the image and booting Rails. A container state that will never resolve on its
  own -- `ImagePullBackOff`, `CreateContainerConfigError`, an unschedulable pod
  -- fails the deploy immediately with the reason, instead of being waited out.
- `MIGRATION_RUN_TIMEOUT` (default `30m`) covers applying the migrations, which
  is legitimately long: Syrus has shipped single data migrations that rewrote
  tens of thousands of rows. While it runs, `bin/deploy` reports elapsed time
  and the migration Job's latest log line every 30 seconds, so a slow migration
  and a wedged one do not look alike.

`DB_PREPARE_TIMEOUT` is still honoured and sets the migration run budget, which
is what raising it has always been used for. Both accept seconds or a compound
duration such as `1h30m`. The Job's own `activeDeadlineSeconds` is derived from
the sum of both budgets, so Kubernetes never kills a migration before
`bin/deploy` decides to.

A single shared budget is what made this worth separating: one ten-minute clock
covering both phases failed a production deploy -- and rolled it back -- over a
data migration that was running correctly and would have finished.

### An interrupted deploy never kills a running migration

Deleting a Kubernetes Job propagates to its pod, which means SIGTERM to Rails
in the middle of whatever it is applying: a half-finished `ALTER`, a backfill
stopped at an arbitrary row. So `bin/deploy` will not delete a migration Job
whose pod is still running, on any path -- a failure elsewhere in the deploy,
`SIGTERM`, or Ctrl-C. It reports that it left the Job alone and prints the
`kubectl logs -f` command to watch it:

```
⚠ left migration job/syrus-db-prepare-… in place: it is still applying
  migrations — watch it with `kubectl logs -f -n syrus-production job/…`,
  and deploy again once it finishes
```

A Job that has finished is deleted as usual; only an active one is spared.

Worker containers also check `db:abort_if_pending_migrations` before starting
`bin/jobs`. In a normal deploy that check is already satisfied by the
pre-rollout Job. If a worker is started against a database that is still behind
the image, it exits loudly before it can claim Solid Queue work.
