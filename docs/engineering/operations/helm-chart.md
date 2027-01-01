# Helm chart

`deploy/helm/syrus/` packages Syrus's Kubernetes workloads: the web
Deployment, the home worker, one compute-worker DaemonSet per pool, the preview
worker, the git mirror plugin service, single-instance MySQL with its
slow-log rotation CronJob, their Services and PVCs, and optional Traefik
IngressRoutes. Rendered with production's values, it produces the same
manifests the infrastructure repository renders today. `bin/helm-chart-check
equivalence` proves that.

The infrastructure repository still renders production's manifests. This page
covers the chart, the check that keeps it honest, and the cutover from those
manifests to a Flux `HelmRelease`.

## Who owns what

The chart owns **how Syrus runs**. An environment owns **where and how big**.

| Chart (templates and `values.yaml` defaults) | Environment (its values file) |
| --- | --- |
| Workload shapes: which processes exist, their commands, container names, selectors | Hostnames: `app.host`, `app.previewBaseDomain`, ingress TLS secret |
| Probes, `preStop` hooks, update strategies, grace periods | Node placement: `affinity` / `nodeSelector` per workload and per compute pool |
| Init containers: `mysql-init`, `db-prepare`, `chown-home`, `seed-mise`, `seed-lean` and the scripts they run (`files/`, `bin/seed-lean-toolchain`) | Storage classes and sizes, the worker `homeHostPath`, an existing MySQL claim |
| Env wiring the code reads: `SYRUS_ROLE`, `SOLID_QUEUE_CONFIG`, `SOLID_QUEUE_SHUTDOWN_TIMEOUT`, `DB_POOL`, `HOME`/`MISE_DATA_DIR`, service hostnames | Resource requests and limits, CPU budgets (`rspecProcesses`, `chatConcurrency`), MySQL buffer pool and redo-log sizes |
| Secret *keys* (`master_key`, `password`, `token`, ...) | Secret *names* (`secrets.*`). Values are never in values |
| MySQL server flags Syrus depends on: no binlog, slow log to a table | Replica counts, enabling preview / git mirror / MySQL / the LAN MySQL Service |
| The slow-log rotation CronJob (it exists because the Admin UI reads `mysql.slow_log`) | Image repositories and `image.tag` |
| `SYS_ADMIN` for agent sandboxing, `fsGroup`, `ndots:1` DNS | Timezone, S3 and sccache endpoints and buckets |

**Worker AppArmor profile.** Workers run under the container runtime's default
AppArmor profile. Grader overlay checkouts mount overlayfs inside a user
namespace; if the profile refuses that `mount` (EACCES in the worker's overlay
diagnostics, as opposed to EINVAL), set `workers.appArmorProfile` -- rendered
as the worker containers' `securityContext.appArmorProfile`, so Kubernetes 1.30
or newer -- to a profile that allows it, for example
`{type: Localhost, localhostProfile: syrus-worker}`. The default is empty
(unchanged); `{type: Unconfined}` works but drops confinement. It never grants
real root.

The chart also refuses some configurations. A compute pool whose
`shutdownTimeoutSeconds` is not below its `terminationGracePeriodSeconds`
fails to render, because Kubernetes would kill the graders the pod is still
draining.

Some things stay **outside the chart**:

- **The Namespace.** The `HelmRelease` names it with `targetNamespace`.
- **Secrets.** The environment creates them with its own secret tooling.
- **The nightly `mysqldump` CronJob.** It is the infrastructure's backup
  policy, shared by every app there, and its destination is an
  infrastructure NFS share. `bin/deploy` suspends it by name
  (`MYSQL_BACKUP_CRONJOB`) whoever renders it.

Chart-owned settings are still values, so a tuning change can be tried
without a chart release. For example, the compute `updateStrategy`,
`lifecycle` and `readinessProbe`, or the home worker's grace period. Once a
setting proves itself, update its default in `values.yaml`. Don't leave it as
a permanent override in one environment.

## Values

`values.yaml` documents every key and marks it `[chart]` or `[environment]`.
`examples/production-values.yaml` has production's shape and sizing, with
placeholders for the private identifiers: hostnames, node names, LAN
addresses and the TLS secret name. This repository is public, so the real
identifiers live in the environment's own values file in the infrastructure
repository.

To enable the bundled Authelia sign-in provider, set the issuer and the name
of a Secret containing the client secret:

```yaml
oidc:
  issuer: https://auth.example.internal
  clientId: syrus
secrets:
  oidc: syrus-oidc
```

The Secret must contain a `client_secret` key. The chart adds `OIDC_ISSUER`,
`OIDC_CLIENT_ID`, and an `OIDC_CLIENT_SECRET` Secret reference only to the web
container, which serves the sign-in and callback routes. If either
`oidc.issuer` or `secrets.oidc` is empty, it renders none of those variables
and the provider remains unavailable. The plugin is bundled and enabled by
default, so no additional plugin list or feature flag is required.

There is exactly one revision value, `image.tag`: the commit SHA every Syrus
image is tagged with (app, worker, git mirror). Continuous deploy changes
nothing else.

## Prometheus alerts

Install the Prometheus Operator CRD and configure an authenticated
[`/metrics` scrape](metrics.md) before enabling the rules. Verify that
`syrus_invariant_violations` returns series even when every count is zero.
The queries aggregate replicas and assume one Syrus installation in the
Prometheus query scope.

```yaml
prometheusRules:
  enabled: true
  labels:
    release: monitoring
  runbookBaseUrl: https://github.com/tkadauke/syrus/blob/main/docs/engineering/operations/runbooks
```

- `prometheusRules.enabled` defaults to `false`. Enabling it creates a
  `monitoring.coreos.com/v1` `PrometheusRule` in the release namespace.
- `prometheusRules.labels` defaults to `{}`. Match the Prometheus
  `ruleSelector` and ensure its `ruleNamespaceSelector` includes this namespace.
- `prometheusRules.runbookBaseUrl` defaults to the directory shown above.
  The chart appends each [runbook](README.md#alert-investigation-runbooks)
  filename to form the alert's `runbook_url`. For a fork, use its default branch.

Check the Prometheus Rules page for the six alerts. Before routing pages,
graph each expression over seven days and check continuous matches against
its hold time. Missing invariant data for 15 minutes is itself critical.

| Condition | Hold | Severity |
| --- | --- | --- |
| Open warning invariant | 30m | warning |
| Critical invariant or any violation older than two hours | 15m | critical |
| Oldest ready control-plane job over ten minutes | 15m | critical |
| Nonempty landing queue and no counter increase over three hours | 30m | warning |
| Last observed recurring success older than three schedule intervals | 30m | warning |
| No invariant count series | 15m | critical |

When changing production schedules in `config/recurring.yml`, update the
class-backed task groups in `deploy/helm/syrus/files/recurring.yaml` and
bump the chart version. Tasks need an observed success to produce a series.
If you load `config/prometheus/syrus-alert-rules.yml` separately, select
only one definition of `SyrusRecurringJobStale`. The standalone rule uses
a shorter threshold and a different severity.

## External plugins

`plugins.sync.enabled` turns on the pre-boot desired-plugin-set sync
(`SYRUS_PLUGIN_SYNC_ENABLED=1`) on every Rails container: web's `db-prepare`
init container, `syrus-web`, worker-home, every worker-compute pool and
preview. It requires `plugins.sync.manifestPublicKey`; `plugins.sync.strict`
adds `SYRUS_PLUGIN_SYNC_STRICT=1`. The sync reads the S3 variables the chart
already sets. `plugins.envFromSecrets` lists Secrets whose keys become
environment variables on the same containers (plugin configuration).

- Synced sets go to `$SYRUS_DATA_ROOT/plugin-sync`. Web containers use the
  image's `/home/rails/.syrus` (rails-owned, in the container's writable layer,
  so `db-prepare` and `syrus-web` each sync their own copy). Worker-image
  containers use `~/.syrus` with `HOME=/syrus-home`, i.e. the node's worker home
  hostPath, which `chown-home` makes writable.
- `db-prepare` runs through `/rails/bin/docker-entrypoint`, so the sync runs
  before `db:prepare` and a synced plugin's migrations apply there. Workers
  stop at boot while a migration is pending.
- **Apply changes** exits the processes and relies on the container restart
  policy. Deployments, DaemonSets and their pods restart containers
  (`restartPolicy: Always`), so compute DaemonSet pods re-sync the same way.

### Monitors dead-man switch

When the Monitors plugin is enabled, the chart can independently check that it
is still recording results:

```yaml
monitorsDeadManSwitch:
  enabled: true
  alertmanagerUrl: http://alertmanager.monitoring.svc:9093
```

The CronJob reads the credential-free, timestamp-only monitor heartbeat every
five minutes. If the newest result is older than 30 minutes (including when no
result exists), it posts a critical `SyrusMonitorsDeadMansSwitch` alert to
Alertmanager. The URL must be reachable from the release namespace.

## Install and upgrade with the Helm CLI

```bash
helm upgrade --install syrus deploy/helm/syrus \
  --namespace syrus-production \
  -f <environment>/helm-values.yaml \
  --set image.tag=<sha>
```

Run the database migration **before** you change `image.tag`. Use the same
image and the same `db:prepare` that `bin/deploy` runs (see
[migrations](#migrations-are-a-deploy-step-not-a-hook)). Use `helm diff`,
or `helm template` diffed against `kubectl get -o yaml`, to review an
upgrade first.

Don't pass `--wait` for an upgrade that rolls the compute DaemonSets. A
compute pod drains for up to its grace period (an hour), and Helm's
DaemonSet readiness waits for that drain to finish. `bin/deploy`'s
`RolloutWait` reads the surging pods instead.

## Migrations are a deploy step, not a hook

The chart has no `pre-upgrade` migration Job, on purpose. `bin/deploy` runs
migrations as a separate step: a one-shot `syrus-db-prepare-*` Job that runs
the new image and must complete before any workload moves to the new SHA
([Deploying Syrus](deploying-syrus.md#syrus-kubernetes-rollout-ordering)).
A Helm hook can't keep the guarantees that step provides:

- **Separate budgets.** `MIGRATION_START_TIMEOUT` and `MIGRATION_RUN_TIMEOUT`
  give pod startup and applying migrations their own limits, with progress
  logged as it runs. A hook shares the release's single `--timeout`. One
  shared clock has already rolled back a correct, slow data migration.
- **Never killing a running migration.** When a hook times out, Helm marks
  the release failed. Remediation or `hook-delete-policy` then deletes the
  Job, which sends SIGTERM to Rails mid-`ALTER`. `bin/deploy` won't delete a
  migration Job whose pod is still running.
- **Resolving the advisory-lock race.** `bin/deploy` retries
  `ConcurrentMigrationError` and probes `needs_migration?` on the new image,
  so a migration that another process already applied counts as success. A
  hook fails the release instead.
- **Ordering across more than one cluster.** Activating the macOS workers
  happens between migrations and the pod rollout. That is outside any one
  release.

The web pod's `db-prepare` init container stays. It runs `db:prepare` at
every boot, so a pod started against a fresh database brings the schema up,
and it is a no-op when the schema is current. It doesn't replace the
explicit step: it runs per replica and races the deploy's Job for the lock,
and `bin/deploy` already handles that race.

## Consuming it from Flux

The infrastructure repository adds a source for this repository, a
`HelmRelease`, and a values ConfigMap. The YAML below uses the API versions
of the production Flux install (helm-controller v0.36, so `HelmRelease`
`v2beta1`).

```yaml
apiVersion: source.toolkit.fluxcd.io/v1
kind: GitRepository
metadata:
  name: syrus
  namespace: syrus-production
spec:
  interval: 5m
  url: https://github.com/tkadauke/syrus
  ref:
    branch: main
  # Only the chart: other commits don't produce a new artifact.
  ignore: |
    /*
    !/deploy/helm/syrus/
---
apiVersion: helm.toolkit.fluxcd.io/v2beta1
kind: HelmRelease
metadata:
  name: syrus
  namespace: syrus-production
spec:
  interval: 10m
  releaseName: syrus
  targetNamespace: syrus-production
  chart:
    spec:
      chart: deploy/helm/syrus
      sourceRef:
        kind: GitRepository
        name: syrus
      # Upgrade only when Chart.yaml's version changes, so chart changes ship
      # deliberately rather than with every commit to main.
      reconcileStrategy: ChartVersion
  valuesFrom:
    - kind: ConfigMap
      name: syrus-helm-values
      valuesKey: values.yaml
    # image.tag only. bin/deploy writes this ConfigMap; the infrastructure
    # repository never commits it. Do not set image.tag in spec.values,
    # which would override it.
    - kind: ConfigMap
      name: syrus-image-tag
      valuesKey: values.yaml
  install:
    disableWait: true
    remediation:
      retries: 0
  upgrade:
    # Compute DaemonSets drain for up to an hour; bin/deploy's RolloutWait
    # judges a rollout, Helm's DaemonSet wait would time out on the drain.
    disableWait: true
    # A failed upgrade is not rolled back automatically: whether an older
    # image is safe depends on the schema it now runs against.
    remediation:
      retries: 0
```

The values file lives beside the generated directory, as
`apps/production/syrus-helm-values.yaml`, because the infrastructure
repository's renderer deletes any file in `apps/production/syrus/` it did not
write. The production config reads it and emits it as ConfigMap
`syrus-helm-values` (key `values.yaml`).

The same file is the `--values` input for `bin/helm-chart-check
equivalence`.

### Bumping the image tag

`bin/deploy` owns `image.tag`. Where the namespace has a `HelmRelease`
(`HELM_RELEASE`, default `syrus`), each cluster rollout:

1. Claims the image ConfigMap and installs a watchdog Job before atomically
   claiming and suspending the `HelmRelease` alongside the `apps`
   Kustomization. The watchdog restores the last accepted tag and resumes the
   release if the deploy dies. A later deploy's claim fences older cleanup and
   watchdog writes.
2. Writes the new SHA to ConfigMap `syrus-image-tag`
   (`HELM_IMAGE_VALUES_CONFIGMAP`) and records the previous one.
3. Migrates and pins the live workloads as before.
4. Resumes the release and requests a reconcile. helm-controller upgrades to
   the tag that is already running, so no pod changes.

A failed deploy restores the last tag whose rollout completed before resuming;
it never snapshots another in-progress deploy's tag as its rollback target.
Suspension matters because helm-controller upgrades whenever the chart or
values change: a chart release landing on main mid-deploy would otherwise
write the old tag back into every workload while pods are being replaced.

Nothing about a deploy commits to the infrastructure repository. A namespace
without a `HelmRelease` is left alone, so the same deploy serves clusters on
either path.

## Equivalence check

```bash
bin/helm-chart-check render         # helm lint + template (+ kubeconform when installed)
bin/helm-chart-check equivalence    # chart vs. the infrastructure repo's committed YAML
bin/helm-chart-check equivalence --working-tree   # ... vs. its uncommitted YAML
```

`equivalence` reads the infrastructure checkout from `SYRUS_INFRA_REPO` and
the environment values from `SYRUS_HELM_VALUES` (default
`<infra>/apps/production/syrus-helm-values.yaml`). It renders the chart and
compares both sides as data: map key order is ignored, list order is not.
Apart from the documented differences below, the output must be identical.
Each difference is a named rule in `lib/deploy/helm_chart_equivalence.rb`,
so a new difference has to be written down there before it can pass.

- `out_of_chart`: the Namespace, Secrets and the backup CronJob stay in the
  infrastructure repository.
- `flux_image_tag`: the reference's images are untagged, and Flux sets the
  tag through the Kustomization's `spec.images`. The chart sets it from
  `image.tag`.
- `rails_secrets`: `RAILS_MASTER_KEY` and `SECRET_KEY_BASE` are inline
  literals in the reference. The chart reads them from the `rails` Secret.
- `helm_labels`: every top-level object gets the standard Helm labels, plus
  `app: syrus` where it had none. Pod template labels and selectors are
  unchanged, so adopting the objects restarts nothing.
- `keep_pvcs`: PVCs that the chart creates carry
  `helm.sh/resource-policy: keep`, so `helm uninstall` never deletes data.

`spec/deploy/helm_chart_spec.rb` has three layers. The comparison rules
always run. The render checks run when `helm` is on `PATH`. The equivalence
check runs only when the infrastructure checkout and its values file are
present, and is skipped cleanly otherwise.

The worker image also ships the Lean toolchain the formal models pin, still
compressed under `/opt/lean`. Each worker-image pod's `seed-lean` init
container runs `bin/seed-lean-toolchain`, which unpacks it into
`/syrus-home/.elan` once per node and toolchain (about 3 GB) and only checks
after that, so the `formal` grader never downloads Lean. The default
`containerExecution.readOnlyPaths` mounts that directory read-only into
containerized graders.

The worker toolchain image (the Dockerfile's `worker-deps` stage) ships
pinned, checksummed `helm` and `kubeconform` binaries plus the Kubernetes JSON
schemas for the kinds the chart renders, at `/opt/kubeconform/schemas`. With
that directory present, `render` and the spec validate offline against it; set
`SYRUS_KUBECONFORM_SCHEMA_DIR` to use another directory. Without it,
kubeconform falls back to its online catalog. The `helm-chart` grader in
`.syrus.yml` runs `bin/helm-chart-check render` whenever `deploy/helm/**`,
the check script, or its library changes. It fails, rather than skips, when
either tool is missing. If the chart starts rendering a new core kind, add
that kind's schema (name and checksum) to the Dockerfile layer;
`helm_chart_spec.rb` fails until you do.

## Cutover

1. **Make the old manifests chart-shaped.** In the infrastructure repository,
   move `RAILS_MASTER_KEY` and `SECRET_KEY_BASE` into a `syrus-rails` Secret
   (keys `master_key`, `secret_key_base`) and reference it. On every
   chart-owned object, add:
   - the label `app.kubernetes.io/managed-by: Helm`;
   - the annotations `meta.helm.sh/release-name: syrus` and
     `meta.helm.sh/release-namespace: syrus-production` (the adoption
     metadata Helm requires);
   - the annotation `kustomize.toolkit.fluxcd.io/prune: disabled`, so
     removing an object from the Kustomization in step 3 doesn't delete it.

   Let Flux apply this commit. The Rails key move changes the pod templates,
   so it rolls every Rails pod once, like an ordinary deploy.
2. **Render both and diff.** Add `apps/production/syrus-helm-values.yaml`.
   Run `bin/helm-chart-check equivalence --working-tree --tag <live sha>` and
   expect identical output. `<live sha>` is the tag that is running now
   (`kubectl -n syrus-production get deploy syrus-web -o
   jsonpath='{..image}'`). Any reported difference would become a change to
   a live object at adoption.
3. **Switch Flux.** In a single commit, remove the chart-owned resources
   from `apps/production/syrus/kustomization.yaml`. Keep the Namespace,
   Secrets and backup CronJob. In the same commit, add the `GitRepository`,
   `HelmRelease` and values ConfigMap above, with `image.tag` set to the live
   SHA. Flux stops managing the objects but doesn't prune them, and
   helm-controller installs release `syrus` by adopting them.
4. **Verify.**
   - `flux get helmreleases -n syrus-production` is Ready.
   - `helm -n syrus-production history syrus` shows revision 1, deployed.
   - Each workload's `metadata.generation` is unchanged, so adoption rolled
     no pod.
   - `/up` answers, workers heartbeat, and the queues drain.
5. **Deploy as usual.** `bin/deploy` finds the `HelmRelease` and pins
   `syrus-image-tag` (see [Bumping the image tag](#bumping-the-image-tag)).
   Create that ConfigMap with the live SHA in step 3, before the
   `HelmRelease` exists, or its first reconcile has no tag and fails.

Remove the `prune: disabled` annotations and Helm metadata from the
infrastructure repository's Python sources once its copies of the objects
are gone.

## Rollback

**Through Flux.** Revert the commit that bumped `image.tag`, or set the
previous SHA. helm-controller upgrades to a new revision with the old values.
This is the normal path, because a plain `helm rollback` is undone at the
next reconcile unless the `HelmRelease` is suspended first.

**With the Helm CLI** (when Flux is suspended or not in use):

```bash
helm -n syrus-production history syrus
helm -n syrus-production rollback syrus <revision>
```

Either way, a rollback changes manifests only. It never reverses
migrations, so the older image runs against the newer schema. That is safe
exactly when the release being left was two-version compatible
([Rollout Compatibility](../conventions/rollout_compatibility.md)). After a
contract or destructive migration, fix forward instead. The chart's PVCs
carry `helm.sh/resource-policy: keep`, and the MySQL volume is an existing
claim, so no rollback or uninstall can delete data.

## Continuous deployment

The homelab clusters no longer deploy through `bin/deploy`; it refuses to roll
out unless `SYRUS_DEPLOY_LEGACY=1` is set, for emergencies with the clusters'
image automation suspended first. Every commit on main now goes through this
chain:

1. **Images.** `.github/workflows/cluster-images.yml` builds `syrus-backend`
   (web and workers run the one image) and the plugin images into the home
   registry. Each carries its commit as the `org.opencontainers.image.revision`
   label and is tagged `<sha10>` and `v<UTC time>-<sha10>`.
2. **Staging.** Flux image automation commits the newest tag into staging's
   HelmRelease values, and Helm upgrades the release.
3. **Promotion.** After staging has run a build healthily for five minutes, the
   homelab's deploy tagger adds `prod-<tag>`. Production's image policy takes
   only `prod-` tags.
4. **Migrations.** The web pods' `db-prepare` init container applies them. With
   one surge pod and none unavailable, one new pod migrates while the old
   replicas keep serving. Worker pods on the new image wait at
   `db:abort_if_pending_migrations` until the schema is there.
5. **macOS workers.** With `macosWorkerRelease.enabled`, the chart renders a
   Job (`templates/macos-worker-release.yaml`, `bin/publish-macos-worker-release`)
   that waits for the migrations, builds and signs the source artifact at the
   image's commit, and activates it. From then on a Mac worker on another
   revision takes no new work until its updater has installed the release.
   Enable it only in the environment Mac workers connect to.

Step 4 is weaker than the old explicit migration Job in one way: the init
container has no separate time budget and no retry when another process holds
the migration lock. The budget isn't needed, since nothing kills the init
container mid-migration; if it fails, the new pod doesn't start and the old
replicas keep serving.
