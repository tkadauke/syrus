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
| Init containers: `mysql-init`, `db-prepare`, `chown-home`, `seed-mise` and the scripts they run (`files/`) | Storage classes and sizes, the worker `homeHostPath`, an existing MySQL claim |
| Env wiring the code reads: `SYRUS_ROLE`, `SOLID_QUEUE_CONFIG`, `SOLID_QUEUE_SHUTDOWN_TIMEOUT`, `DB_POOL`, `HOME`/`MISE_DATA_DIR`, service hostnames | Resource requests and limits, CPU budgets (`rspecProcesses`, `chatConcurrency`), MySQL buffer pool and redo-log sizes |
| Secret *keys* (`master_key`, `password`, `token`, ...) | Secret *names* (`secrets.*`). Values are never in values |
| MySQL server flags Syrus depends on: no binlog, slow log to a table | Replica counts, enabling preview / git mirror / MySQL / the LAN MySQL Service |
| The slow-log rotation CronJob (it exists because the Admin UI reads `mysql.slow_log`) | Image repositories and `image.tag` |
| `SYS_ADMIN` for agent sandboxing, `fsGroup`, `ndots:1` DNS | Timezone, S3 and sccache endpoints and buckets |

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

There is exactly one revision value, `image.tag`: the commit SHA every Syrus
image is tagged with (app, worker, git mirror). Continuous deploy changes
nothing else.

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
  values:
    image:
      tag: "0000000000" # {"$imagepolicy": "syrus-production:syrus:tag"}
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

The values file goes next to the `HelmRelease` as
`apps/production/syrus/helm-values.yaml`. A kustomize `configMapGenerator`
publishes it:

```yaml
configMapGenerator:
  - name: syrus-helm-values
    files:
      - values.yaml=helm-values.yaml
generatorOptions:
  disableNameSuffixHash: true
```

The same file is the `--values` input for `bin/helm-chart-check
equivalence`.

### Bumping the image tag

There are two ways, and both change only `spec.values.image.tag`:

1. **Continuous deploy commits the bump.** After the migration Job
   succeeds, the deploy commits the new SHA to the `HelmRelease` in the
   infrastructure repository and reconciles it, or patches the live
   `HelmRelease` and then commits. This is `bin/deploy`'s existing "pin
   Flux's desired image" step, aimed at the `HelmRelease` instead of the
   `apps` Kustomization's `spec.images`.
2. **Flux image automation writes the bump.** An `ImageRepository` watches
   `ghcr.io/tkadauke/syrus`. An `ImagePolicy` selects the newest tag, and an
   `ImageUpdateAutomation` rewrites the line that carries the
   `$imagepolicy` marker:

   ```yaml
   apiVersion: image.toolkit.fluxcd.io/v1beta2
   kind: ImageRepository
   metadata: {name: syrus, namespace: syrus-production}
   spec:
     image: ghcr.io/tkadauke/syrus
     interval: 5m
     secretRef: {name: ghcr-credentials}
   ---
   apiVersion: image.toolkit.fluxcd.io/v1beta2
   kind: ImagePolicy
   metadata: {name: syrus, namespace: syrus-production}
   spec:
     imageRepositoryRef: {name: syrus}
     # SHA tags carry no order; publish a sortable tag alongside
     # (for example <unix-time>-<sha>) and select on it.
     filterTags:
       pattern: '^(?P<ts>[0-9]{10})-[0-9a-f]{10}$'
       extract: '$ts'
     policy:
       numerical: {order: asc}
   ---
   apiVersion: image.toolkit.fluxcd.io/v1beta1
   kind: ImageUpdateAutomation
   metadata: {name: syrus, namespace: flux-system}
   spec:
     interval: 10m
     sourceRef: {kind: GitRepository, name: flux-system}
     git:
       checkout: {ref: {branch: main}}
       commit:
         author: {name: fluxcdbot, email: fluxcdbot@users.noreply.github.com}
       push: {branch: main}
     update: {path: ./apps/production/syrus, strategy: Setters}
   ```

   Image automation has no migration step. A new pod's `db-prepare` init
   container applies pending migrations at boot, and workers refuse to start
   (`db:abort_if_pending_migrations`) until the schema catches up. That is
   tolerable only because every release is two-version compatible. Long
   migrations, the macOS worker activation and the post-rollout
   verifications are all skipped. Prefer option 1 for production.

## Equivalence check

```bash
bin/helm-chart-check render         # helm lint + template (+ kubeconform when installed)
bin/helm-chart-check equivalence    # chart vs. the infrastructure repo's committed YAML
bin/helm-chart-check equivalence --working-tree   # ... vs. its uncommitted YAML
```

`equivalence` reads the infrastructure checkout from `SYRUS_INFRA_REPO` and
the environment values from `SYRUS_HELM_VALUES` (default
`<infra>/apps/production/syrus/helm-values.yaml`). It renders the chart and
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
2. **Render both and diff.** Add `apps/production/syrus/helm-values.yaml`.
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
5. **Point `bin/deploy` at the HelmRelease.** Suspend and resume it as well
   as (or instead of) the `apps` Kustomization, and pin `image.tag` in its
   values instead of `spec.images`. Until then a deploy still works:
   `bin/deploy` sets images on the live workloads directly. But the next
   HelmRelease upgrade reverts them to the committed `image.tag`, so commit
   the new tag after every deploy.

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

## What stays in `bin/deploy`

Helm renders and applies manifests. It cannot express the rest of a deploy:

- Building and pushing the images, including the worker toolchain image, and
  pre-pulling them onto nodes before the pod templates change.
- The migration Job, with its budgets, lock-race retry and `needs_migration?`
  probe.
- **The native macOS workers.** Publishing the signed Mac release before any
  cluster changes, activating it after migrations, and waiting for every Mac
  worker to run it. These hosts aren't Kubernetes objects.
- Suspending Flux, with the watchdog that resumes it, and suspending the
  backup CronJob during the rollout.
- Judging a surging DaemonSet rollout from its pods (`RolloutWait`), and the
  post-rollout `Verifications`.
- Ordering across clusters: staging before production, and overlapped
  pre-pulls.
