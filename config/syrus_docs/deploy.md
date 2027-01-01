# Deploy

Deploy lets a repository configure a shell command Syrus can run to actually deploy the target application — not a preview, a real deployment. It is modeled as a first-class Workflow (`trigger_kind: "deploy"`) rather than a bespoke side-model, so it gets retry-from-failed-step, Run transcripts, the admin repair toolkit, and workspace cleanup for free.

## Configuration

`deploy:` in the target repository's `.syrus.yml`:

```yaml
deploy:
  mode: manual              # or continuous — default manual
  run: "bin/deploy"         # required
  allow_unapproved: false   # default false
  min_interval_minutes: 15  # optional; throttles continuous and repository-level deploys
  capabilities:             # optional, where the deploy runs
    os: macos
```

| Field | Required | Default | Notes |
|---|---|---|---|
| `run` | yes | — | Shell command that performs the deploy |
| `mode` | no | `manual` | `manual` or `continuous` |
| `allow_unapproved` | no | `false` | Allow deploying a Job that hasn't been approved |
| `min_interval_minutes` | no | — | Positive integer; throttles auto-triggered continuous deploys and repository-level deploy requests (not the Job-level manual Deploy action) |
| `trigger` | no | `[syrus_landing]` | What starts a `continuous` deploy: `syrus_landing` (a Job landed by Syrus), `push` (the default branch advanced by a commit Syrus didn't land), or both. A single value or a list. See "Deploying pushes made outside Syrus" |
| `timeout_minutes` | no | `15` | Positive integer; the deploy command is killed (recorded as `timed_out`) after this many minutes |
| `capabilities` | no | — | `os` only, same shape as `project.capabilities` (e.g. `capabilities: { os: macos }`). Places the deploy Workflow on a matching worker, overriding the Job's own placement for that Workflow only; implementation and graders keep the Job's placement. Omit to keep the Job's placement. |

Omitting `deploy:` disables the feature for the repository — the same safe default `formatters:`/`generated:` use. See [`syrus_yml.md`](syrus_yml.md#deploy) for how this fits alongside the rest of the `.syrus.yml` schema, including why it is independent of `deployment_stages`' read-only tag tracking.

## Typed deploys

Instead of `run:`, a `deploy:` block can name a plugin-provided `type:`. The plugin expands the type's own keys into an ordered list of shell commands plus data: the placement the deploy needs (for example `os: macos`), a timeout, the credential-store handles it needs, and files it writes for collection. Syrus joins the commands, in order, into a single strict (`set -euo pipefail`) bash script and stores it as the deploy's `run`, so everything below about the `deploy` step applies unchanged. `run:` cannot be combined with `type:`. An unknown type, or keys the plugin rejects, is a `.syrus.yml` parse error naming the type.

What a typed deploy declares is applied when it runs:

- **Placement.** The deploy Workflow is placed on a worker with the capabilities the type declares (for example `os: macos`), for both manual and continuous deploys; an untyped deploy keeps the Job's own placement.
- **Timeout.** The type's timeout replaces the fixed 15-minute default for the deploy command.
- **Credentials.** Each credential-store handle the type names is resolved when the step runs, as the deploy Run, so scope, revocation and the `credential.exec` opt-in on the credential are enforced and every use is audited. A credential must allow the `workflow` surface and the `credential.exec` tool. Values are delivered as environment variables or as a `0600` file whose path is the variable's value (removed after the command), are scrubbed from the Job log, and are never stored. When the type names the endpoint a secret is sent to, a credential restricted to URL prefixes is checked against that endpoint; a URL-restricted credential the type names no endpoint for is denied. If a handle cannot be resolved the step fails naming the variable.
- **Environment.** The type's non-secret variables are set, plus `SYRUS_DEPLOY_BRANCH` (the default branch), `SYRUS_DEPLOY_SHA` (the deployed sha, for continuous deploys), `SYRUS_DEPLOY_CI_URL` (the deploy Workflow link) and `SYRUS_DEPLOY_PREVIOUS_SHA` (the previous successful deploy's sha).
- **Outputs.** Files the type declares are read from the workspace after the command succeeds and recorded as the Workflow's `deploy_outputs` artifact; http(s) release URLs are shown as links on the deploy Job. The outputs of the previous successful deploy of the repository are exposed to the next one as `SYRUS_DEPLOY_PREVIOUS_OUTPUT_<NAME>`, which is how a type remembers state (such as a channel key) without per-repository storage.

### `type: ios_beta` (iOS plugin)

Builds signed iOS and/or macOS archives after every landing and ships them to a Zealot instance (ad hoc, iOS only) or to TestFlight. `zealot_ios` is the previous name of this type and stays as an alias, so existing `.syrus.yml` files keep parsing; it behaves exactly like `ios_beta` with `destination: zealot`.

```yaml
deploy:
  mode: continuous
  type: ios_beta
  destination: testflight         # zealot (default) | testflight
  platforms: [ios, macos]         # default [ios]
  project: App/project.yml        # XcodeGen spec (.yml/.yaml) or an .xcodeproj; or use workspace:
  scheme: DesignWall
  testflight_groups: [Internal]   # optional, testflight only
  bundle_id_suffix: .alpha        # optional
  display_name_suffix: " α"       # optional
  channel_key: abc123             # optional, zealot only; omit and Zealot creates the app on first upload
  configuration: Release          # optional, default Release
  build_settings:                 # optional extra NAME: value pairs passed to archive
    SWIFT_ACTIVE_COMPILATION_CONDITIONS: "$(inherited) TESTFLIGHT_BETA"
  build_number: commit_count      # optional: commit_count (default) | project
  expected_bundle_id: com.example.app  # optional; fail before archiving on a mismatch
  before:                         # optional repository commands run before the archive
    - Scripts/check-pack-pins.sh
```

Common to both destinations: `xcodegen generate` (spec projects only); a build number equal to the commit count of the deployed sha (shared by all platforms); and `xcodebuild archive` for Release with `DEVELOPMENT_TEAM`, `CURRENT_PROJECT_VERSION` and automatic signing, for `generic/platform=iOS` and/or `generic/platform=macOS`. Signing uses `-allowProvisioningUpdates` with an App Store Connect API key, so the worker needs no signing keychain. DerivedData lives in `.syrus/DerivedData` and outputs in `build/syrus/`.

**`destination: zealot`** (default; today's behaviour, iOS only): `xcodebuild -exportArchive` with `method: release-testing`, then `POST /api/apps/upload` to Zealot with the `.ipa`, `release_type=adhoc`, `branch`, `git_commit`, a changelog of commit subjects, and `ci_url`. Listing `macos` in `platforms` is a parse error, because Mac builds have no ad-hoc distribution.

**`destination: testflight`**: for each platform, `-exportArchive` with `method: app-store-connect`, `destination: upload`, `manageAppVersionAndBuildNumber: false` and `uploadSymbols: true`, authenticated with the same App Store Connect key. iOS and macOS are separate TestFlight platforms under one app record and share the build number. The app record must already exist in App Store Connect (Apple's API cannot create one): the deploy checks for it by the archive's bundle ID before uploading and fails naming that bundle ID if it is missing. If `testflight_groups` is set, the named internal groups must exist (checked before upload), and once Apple finishes processing the build is added to them through the App Store Connect API. The wait for processing is bounded (30 minutes, and never past the deploy timeout); if it is not done in time the deploy still succeeds and logs "uploaded, still processing", and the build is not added to groups. Archiving and uploading all platforms happens before any waiting.

The plugin settings (Admin → Plugins → iOS) hold the Apple team ID, credential-store handles (names or ids, never values) for the App Store Connect `.p8` key, key ID and issuer ID, and, for Zealot, the base URL and API token handle. Secrets never appear in `.syrus.yml`, the expanded script, or the Job log. The expansion declares `os: macos` and a 60-minute timeout.

**App contract for the suffixes.** The plugin passes `BUNDLE_ID_SUFFIX` and `DISPLAY_NAME_SUFFIX` to `xcodebuild` as build settings. The app must reference them, for example `PRODUCT_BUNDLE_IDENTIFIER: com.example.app$(BUNDLE_ID_SUFFIX)` for the app **and every extension**, `INFOPLIST_KEY_CFBundleDisplayName: App$(DISPLAY_NAME_SUFFIX)`, and App Group / keychain-group entitlements such as `group.com.example.app$(BUNDLE_ID_SUFFIX)`. Targets that do not use the variables are not renamed.

**Build options.**

- `configuration` (default `Release`) is the archive configuration.
- `build_settings` adds `NAME: value` pairs to the archive. Values are passed literally (`$(inherited)` reaches Xcode unexpanded). Naming a setting the plugin owns is a parse error: `DEVELOPMENT_TEAM`, `CODE_SIGN_STYLE`, `CURRENT_PROJECT_VERSION` while `build_number` is `commit_count`, and the suffix variables when their suffix is configured.
- `build_number: project` keeps the number in the project file: Syrus reads the resolved `CURRENT_PROJECT_VERSION` and passes nothing to the archive. Use it when the app already controls its App Store Connect build numbers, because the commit count would jump past them and can never come back down.
- `expected_bundle_id` resolves `PRODUCT_BUNDLE_IDENTIFIER` with `xcodebuild -showBuildSettings` for the scheme, configuration, `iphoneos` SDK and the same suffix and `build_settings` the archive uses, and fails before archiving if it differs.
- `before` lists repository commands run in the workspace after project generation and before the archive, in the same `set -euo pipefail` shell. A non-zero exit fails the deploy before anything is archived or uploaded.

**Two ways to build a test copy.** Use `bundle_id_suffix` / `display_name_suffix` for simple apps whose targets read `$(BUNDLE_ID_SUFFIX)`. Use a named variant `scheme` (a separate target with its own bundle ID, scheme and configuration) for apps with an iCloud container (which can never be renamed or deleted), App Groups, a Firebase config, StoreKit products or other per-ID services; leave the suffixes unset there.

**Outputs.** Zealot: the release URL is collected as `zealot_release_url` and the channel key as `zealot_channel_key` (reused by the next deploy when `channel_key` is not set, so no per-app Zealot setup is needed); the upload uses `SYRUS_DEPLOY_BRANCH`, `SYRUS_DEPLOY_CI_URL` and `SYRUS_DEPLOY_PREVIOUS_SHA` (changelog lower bound; default: the last 20 commits). TestFlight: one link per platform, `testflight_url_ios` and `testflight_url_macos`, pointing at the App Store Connect build page, or at the app's TestFlight page while the build is still processing. All outputs are shown as links on the deploy Job. Each credential handle must name a credential-store credential that allows the `workflow` surface and the `credential.exec` tool. The Zealot token is sent only to `<Zealot base URL>/api/apps/upload`, so it may be restricted to the Zealot host's URL prefix.

## Deploy credentials

A deploy command often needs secrets that must not live in the repository (an App Store Connect API key, an upload token). Name credential-store handles under `deploy.credentials` and Syrus leases them for the deploy command only, using the same declaration shape as a script's `credentials:`:

```yaml
deploy:
  run: bin/deploy
  credentials:
    - name: upload-token
      credential: internal-store-token
      type: credential_store.generic
      env: UPLOAD_TOKEN          # value exported as $UPLOAD_TOKEN
    - name: asc-key
      credential: asc-api-key
      type: credential_store.generic
      file_env: ASC_KEY_PATH     # path to a temporary 0600 file, exported as $ASC_KEY_PATH
      target:
        host: appstoreconnect.apple.com
```

Each item takes exactly one of `env` or `file_env`, plus optional `purpose`, `tool` (default `credential.exec`) and `target`. The credential must opt in to the raw wrapper (`credential.exec` in its allowed tools) and allow the `workflow` surface; scope, type and target constraints are enforced as for `syrus credential exec`, and each lease appears in the credential store's audit trail. A credential that is out of scope, revoked, or of the wrong type fails the deploy step before the command runs, with the broker's reason. Leased values are exposed only to the deploy command and are scrubbed from the Job log, the `deploy_failure` artifact and its output tail. Requires the Credential Store plugin.

## The `deploy` Workflow

The `deploy` Workflow is a short, entirely non-agentic chain:

```
prepare → deploy
```

`prepare` is the same deterministic setup step every other chain uses — it runs `.syrus.yml`'s `prepare:` commands (or auto-detects) so the deploy command runs against an installed workspace. `deploy` then runs `.syrus.yml`'s `deploy.run` command.

Like `prepare`, the deploy step streams output into the Job log, applies a per-command timeout, and tags its subprocess so it shows up in `/admin/processes` like every other spawned subprocess.

Unlike `prepare`, there is no auto-detected fallback for a deploy command — there's nothing sensible to guess. A missing `.syrus.yml`, an absent `deploy:` block, an unparsable config, or a failing `run` command are all hard failures: the step fails and the Workflow fails, the same as any other required step. Repair semantics default to `:operator_review` (the non-agentic default), not `:deterministic_idempotent` — a deploy command isn't guaranteed safe to blindly auto-retry the way `prepare`/`format`/grader commands are, so a failure surfaces for an operator to look at rather than auto-retrying.

The `deploy` trigger kind participates in the standard retry/lock/landing policy machinery like every other first-class Workflow.

## Redeploying a closed Job

GitHub deletes a PR's branch shortly after merge, so the workflow workspace (which normally clones and checks out the Job's branch) cannot set up a workspace for a `deploy` Workflow on an already-landed Job by branch name alone. Syrus special-cases this: when the target Job is closed with a landed commit **and** the Workflow's trigger kind is `deploy`, it clones the repository's default branch and checks out the landed commit directly instead of fetching or creating a branch — the same approach post-land previews use. This fallback is scoped narrowly to `deploy` Workflows; every other trigger_kind still targets an open/approved Job with a live branch and is unaffected.

A `deploy` Workflow launched on a Job that hasn't landed yet (still open, with a live branch) is unaffected by this fallback and clones/checks out the Job's branch as normal.

## Manually triggering a deploy

A Job's detail page shows a **Deploy** control next to **Preview**, inside the same panel. It is visible whenever the repository has a `deploy:` block configured and the Job is deployable — `implemented`, `approved`, `landing`, or `closed` with a `landed_sha` (the same "resolvable revision" shape `previewable?` uses; see "Redeploying a closed Job" above for how the closed case checks out the right commit). Clicking it shows the latest deploy Workflow's state (queued/running/succeeded/failed/cancelled) and links to it in the Workflows tab; it polls while a deploy is in flight the same way the Preview control polls its own environment, since a Workflow's own state-change events only refresh the Workflows tab's query, not this panel.

The same action is available over the API: `POST /api/v1/app/jobs/:job_id/deploy` launches a `deploy` Workflow; `GET /api/v1/app/jobs/:job_id/deploy` returns the latest deploy Workflow's status. The same deployability check gates both: a Job with no resolvable revision (still triaging, queued, running, coding, or closed without a `landed_sha`) is rejected with `422 validation_failed`.

### Approval gate

Deploying an unapproved Job is forbidden by default — `403 forbidden` unless the Job is `approved?` or the repository's `.syrus.yml` sets `deploy.allow_unapproved: true` (read from the default branch's `.syrus.yml`). This is separate authorization logic from Preview, which has no approval gate at all — previewing an implemented-but-unapproved Job is fine, since it doesn't touch anything outside Syrus's own preview infrastructure; deploying does, so it defaults to approved-only.

Only one deploy Workflow may be queued or running per Job at a time — a second `POST` while one is active returns `409 conflict` rather than piling deploys up behind Solid Queue's per-Job concurrency limit.

## Continuous deploy

Setting `deploy.mode: continuous` auto-triggers a deploy of the repository's default-branch HEAD every time a Job lands, without any manual click. It reuses the debounce pattern main-branch health checks use.

### Trigger point

Auto-merge, the merge train, and external-PR merges each trigger the continuous-deploy check once a Job (or, for a merge train, an Epic's children) has actually landed on the default branch. The check re-reads the repository's `.syrus.yml` and, only when `deploy.mode == "continuous"`, enqueues a deploy-admission job. A repository without `deploy:` configured, or with `mode: manual` (the default), never enqueues anything — landing a Job costs nothing extra unless continuous deploy is opted into.

### Deploy admission

The admission job does the actual gating, mirroring main-branch health-check debouncing:

- Admission checks for one repository are serialized, so only one runs at a time. This covers only the (fast) admission check, not the deploy Workflow's runtime.
- **Concurrency guard**: if a deploy Workflow is already `queued` or `running` for the repository, this run is a no-op. It does not reschedule — a fresh trigger is not needed here because every subsequent landing independently triggers the check again, and by the time a later merge lands (if one does), the earlier deploy has typically already settled.
- **Throttle guard**: if `deploy.min_interval_minutes` is configured and less time has elapsed since the most recent deploy Workflow finished for this repository than that interval, the trigger is **rescheduled** for the earliest allowed time — never silently dropped. A burst of merges inside the throttle window therefore produces exactly one deploy of the latest HEAD once the window opens: the check that runs at that instant resolves the default branch's *current* HEAD, so any commits that landed in between are included.
- **Launch**: otherwise, admission creates a synthetic anchor Job (kind `deploy`, no issue number — the same shape as the main-branch health-check anchor Job), resolves the default branch's current HEAD sha, and launches the `deploy` Workflow pinned to that sha. The workspace detaches HEAD at that exact commit, so the deploy command runs against the resolved commit even if the default branch advances again before the workspace clones.
- **Anchor Job closure**: the anchor Job is closed when the deploy Workflow finishes, regardless of outcome, since the pass/fail detail lives on the Workflow/Run, not the Job. A manual deploy's ordinary Job is never closed this way. Like main-branch health-check anchor Jobs, the anchor Job is hidden from the operator dashboard and other Job pickers.

### Deploying pushes made outside Syrus

For repositories with their own landing automation (a script that rebases and pushes straight to the default branch, with no pull request and no Syrus Job), opt in to push-triggered deploys:

```yaml
deploy:
  run: bin/deploy
  mode: continuous
  trigger: [syrus_landing, push]   # default [syrus_landing]
```

With `push` enabled, an advance of the default branch starts the same deploy admission described above (concurrency guard, `min_interval_minutes` throttle, synthetic anchor Job, pinned sha). Syrus notices the push two ways:

- **GitHub `push` webhook** (optional). Set `SYRUS_GITHUB_WEBHOOK_SECRET` on the Syrus server and point a repository webhook at `POST /webhooks/github` (content type `application/json`, `push` events). Each delivery's `X-Hub-Signature-256` is verified against the secret; without the secret the endpoint is disabled. Only pushes to the repository's default branch count.
- **Polling fallback.** Every five minutes Syrus compares the default-branch head of each `push`-enabled repository with the last head it saw, so repositories that send no webhook still deploy.

A burst of pushes inside the throttle window produces one deploy of the latest head. Pushes made by Syrus's own landings need no special handling: the landing already requested a deploy, and admission never starts a second deploy while one is active or for a sha that was already deployed, so a landing in a `push`-enabled repository still produces exactly one deploy.

### Requesting a deploy without a Job

A script can ask for a deploy explicitly, for example at the end of a land script:

```
POST /api/v1/app/repositories/:id/deploy      # optional JSON body: { "sha": "<commit>" }
syrus deploy OWNER/REPO [--sha <commit>]
```

`sha` defaults to the default branch's current head. The request needs write access to the repository and a `deploy:` block (any `mode`) on the default branch (`422 validation_failed` otherwise, and for a malformed sha). It returns `202 accepted` once queued and goes through the same admission as a continuous deploy: the concurrency guard, the `min_interval_minutes` throttle (a throttled request is rescheduled with its sha, not dropped) and the synthetic anchor Job. No existing Job is needed and no Job approval applies.

A manually-triggered deploy (see above) is unaffected by any of this — it always targets the ordinary Job it was launched on and is never subject to the concurrency/throttle checks here, which only gate the synthetic continuous-deploy anchor Job.


For Syrus maintainer rollout procedures, see
[`deploying-syrus.md`](../../docs/engineering/operations/deploying-syrus.md).

# Server and user time zones

`SYRUS_TIME_ZONE` selects the server's IANA time zone. Boot resolution is an
explicit `SYRUS_TIME_ZONE`, then a valid process `TZ`, then `Etc/UTC`. An
invalid explicit value aborts boot with a configuration error; an invalid
ambient `TZ` is ignored. Set the variable consistently for local/macOS launch
agents, Docker Compose, every k3s/Kubernetes process, and generic cloud process
groups. Never infer it from a host, cluster, IP address, or cloud region.

Rails calendar operations use the resolved server zone. Active Record and all
MySQL sessions continue storing instants in UTC. Each user separately has an
IANA zone and an `automatic` or `manual` mode. Authenticated browsers report
`Intl.DateTimeFormat().resolvedOptions().timeZone`; reports update automatic
users as they travel and never move manual overrides. This state is independent
from approval-delivery quiet hours, whose existing zone and behavior are not
changed. Admin Overview shows process `TZ`, the Rails zone, resolution source,
and database UTC policy separately.

Calendar-relative UI (including chat day dividers and date groups) uses the
user zone; elapsed durations still compare UTC instants. Operational absolute
times such as schedules and wakeups show one zoned value when the user and
server zones match, or explicitly labeled user and server values when they
differ. The underlying HTML `time` value remains an ISO-8601 instant.

Interactive chat agents receive one captured instant rendered in UTC, the
server zone, and the user's zone (with identical zones collapsed). Relative
calendar language defaults to the user zone. Recurring schedules continue to
use their stored zone, while newly created schedules default to the server
zone unless the operator names another one. Ordinary workflow workers do not
receive this interactive time context. User-facing spending date filters,
daily buckets, coworker daily memory, and journaling boundaries use the user's
zone; persisted instants and database sessions remain UTC.

## Helm: external plugins

On the Helm chart, set `plugins.sync.enabled=true` and
`plugins.sync.manifestPublicKey` (the base64 Ed25519 public key from
`bin/rails plugin_manifest:keygen`; rendering fails without it) to turn on the
pre-boot plugin sync (`SYRUS_PLUGIN_SYNC_ENABLED=1`) on every Rails container,
including the `db-prepare` init container so plugin migrations run before
`db:prepare`. `plugins.sync.strict=true` sets `SYRUS_PLUGIN_SYNC_STRICT=1`. List
Secrets in `plugins.envFromSecrets` to expose their keys (for example a plugin's
base URL and token) as environment variables on those same containers. Synced
sets live under `$SYRUS_DATA_ROOT/plugin-sync`.

If sync fails, strict mode stops startup. Otherwise the process reports the
sync error in **Admin → Plugins** and keeps its last good set, or starts
without synced plugins if none is available. Check the startup log, correct
the cause and restart to retry the published revision.

## Helm alerts for stuck Syrus work

With Prometheus Operator installed and Prometheus scraping Syrus `/metrics`,
set `prometheusRules.enabled: true` in your Helm values. It defaults to
`false`. Set `prometheusRules.labels` to match your Prometheus rule selector.
Check that Prometheus lists all six Syrus alerts and forwards them to Alertmanager.

To have Alertmanager Investigations open read-only Jobs, register the
`tkadauke/syrus` repository in Syrus, enable the plugin under Admin > Plugins,
configure its Alertmanager URL and add the following entry to `allowed_runbooks`.

```text
tkadauke/syrus:docs/engineering/operations/runbooks
```

For a fork, set `prometheusRules.runbookBaseUrl` to the GitHub directory on
its default branch and adjust the registered repository and allowlist entry
to match. Only runbooks with `autonomous-investigation: true` can start a
Job. The invariant and control-plane alerts opt in. Operators investigate
missing metrics, stalled landings and stale recurring jobs manually.
