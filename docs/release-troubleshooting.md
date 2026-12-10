# Desktop release troubleshooting

`.github/workflows/release.yml` went red. This doc gets you from the
red X to a cause in minutes: find your error string in the triage table,
jump to the section, run the Check, apply the Fix. It covers the macOS
signing/notarization path (`CSC_LINK` + notarytool). To prove signing
without cutting a release, run a **dry-run release** (`dry_run = true`):
the build jobs are identical on a dry and a real run — they sign and stage
every artifact — and only `publish` / `publish-website` are skipped. Setup
docs live in [`releasing.md`](./releasing.md); this doc assumes setup was
once working.

The pipeline is **manually dispatched** (`workflow_dispatch`) — you pick a
`bump` (patch/minor/major, default minor) or an explicit `version`, and an
optional `dry_run`. There is no tag trigger; `prepare` computes the version by
bumping the newest tag (`desktop/package.json` stays a `0.0.0` sentinel), then
guards that the tag/release don't already exist. The build jobs
(`build-backend`, `build-cli`, `build-mac`) each produce
**staged** artifacts and push only a *versioned* backend image — never
`:latest`. Only the final `publish` job creates the tag + GitHub Release,
uploads every staged asset, and moves the image `:latest` pointer. It
does this as a **draft** release flipped live at the very end, and rolls the
draft + tag + `:latest` back on any failure (see [6.2](#62-publish-job-failures)).
If any build fails, `publish` never runs — no release, no half-shipped state.

**Before you release, check the nightly.** `test-build.yml` runs the same
build spine every night. While it is red, an open issue labelled
`nightly-build-failure` says so, and a release on that commit will fail the
same way. Fix the nightly first ([6.5](#65-the-nightly-test-build-is-the-release-gate)).

Two orientation facts before you grep:

- The mac job's heavy step is **"Build, sign, and notarize"** — it runs
  electron-builder with `--publish never`, so it signs, notarizes, and
  staples but does **not** upload anything. A separate **"Stage macOS
  artifacts"** step copies the outputs; the `publish` job uploads them
  later. A failure in `build-mac` therefore leaves the release untouched.
- electron-builder's default failure mode for bad signing config is a
  **silent skip, not an error** — the build goes green and ships an
  unsigned app. The workflow's guard and verify steps exist to catch
  this; know the skip strings anyway ([6.1](#61-green-build-unsigned-artifact)).

## 1. 60-second triage

Grep the failed run's log for the string in column one.

| Grep for | Most likely cause | Go to |
| --- | --- | --- |
| `tag vX.Y.Z already exists` / `GitHub release vX.Y.Z already exists` | computed version collides with a prior release | [2](#2-guard-failures-the-deliberate-reds) |
| `Signing secrets missing` | `CSC_LINK` / `APPLE_API_KEY_P8` absent from repo secrets, or not passed into the build module by the caller | [2](#2-guard-failures-the-deliberate-reds) |
| `no space left on device` (build-backend) | the multi-arch fat image overflowed the runner disk | [6.4](#64-build-backend-disk-and-cache) |
| `403 Forbidden` / `denied` on the buildcache ref (build-backend) | GHCR token can't write the BuildKit cache package | [6.4](#64-build-backend-disk-and-cache) |
| `Env CSC_LINK is not correct, cannot resolve` | base64 mangled (newlines, lost padding) | [3.2](#32-mangled-csc_link-or-wrong-p12-password) |
| `MAC verification failed during PKCS12 import` | wrong `CSC_KEY_PASSWORD` or corrupted p12 | [3.2](#32-mangled-csc_link-or-wrong-p12-password) |
| `not signed with a valid Developer ID certificate` | wrong cert type in `CSC_LINK` | [3.1](#31-wrong-certificate-type) |
| `errSecInternalComponent` / hang at `signing file=` | runner keychain lock / partition list | [3.3](#33-keychain-hangs-on-the-runner) |
| `status: Invalid` (notarytool) | notarization rejected — pull the developer log | [4.1](#41-invalid-verdict-pull-the-developer-log) |
| `get-task-allow` / `hardened runtime` / `secure timestamp` | entitlements / nested-binary signing | [4.2](#42-entitlements-and-hardened-runtime) |
| No output for 30+ min at the notarize phase | Apple notary backlog, not your config | [4.3](#43-hangs-and-timeouts) |
| `The staple and validate action failed! Error 65` | stapling a mutated artifact, or CDN lag | [4.4](#44-stapler-failures) |
| `The validate action failed! Error 68` / `The network connection was lost.` | Apple's CloudKit ticket lookup flaked — not your artifact | [4.4](#44-stapler-failures) |
| `Failed to staple your application with code: 68` | same CloudKit flake, but during the build's notarize step | [4.4](#44-stapler-failures) |
| `skipped macOS application code signing` | silent skip — no usable identity | [6.1](#61-green-build-unsigned-artifact) |
| `skipped macOS notarization` | silent skip — notarize creds absent | [6.1](#61-green-build-unsigned-artifact) |
| `no staged artifacts to publish` | a build job produced no assets to upload | [6.2](#62-publish-job-failures) |
| `imagetools create` failure moving `:latest` | GHCR packages-write permission / auth | [6.2](#62-publish-job-failures) |
| `denied: permission_denied: write_package` (build-backend) | `syrus-backend` package not connected to the repo — connect it (no PAT) | [6.2](#62-publish-job-failures) |
| `denied: permission_denied: read_package` / `write_package` (plugin-images) | a `syrus-plugin-*` package was first pushed by hand and is not linked to the repo | [6.5](#65-the-nightly-test-build-is-the-release-gate) |
| `unbound variable` from `setup-1` (build-backend) | a Compose service's own `environment:` replaced the shared one | [6.5](#65-the-nightly-test-build-is-the-release-gate) |
| `timed out waiting for the plugin development instance` (build-backend) | the dev container cannot boot that image; the error quotes its log | [6.5](#65-the-nightly-test-build-is-the-release-gate) |
| `Cannot find latest-mac.yml` (client logs) | broken/partial update feed | [6.3](#63-update-feed-integrity) |

Nothing matched? Decide which of the three buckets you're in via
[local reproduction](#7-reproduce-locally-to-bisect): credentials, CI
environment, or external service.

## 2. Guard failures (the deliberate reds)

Several early steps fail fast with explicit `::error` messages. These are
the workflow working as designed, not bugs:

1. **`tag vX.Y.Z already exists`** / **`GitHub release vX.Y.Z already
   exists`** (`prepare` job, "Guard: tag and release are not already
   taken") — the version `prepare` computed (from the higher of the latest
   tag and `desktop/package.json`, plus your `bump`) collides with a
   release that already shipped. This is not a re-tag problem — nothing is
   tagged until `publish`. Fix: re-dispatch with a different `bump`, or
   pass an explicit `version` override that isn't taken. (The guard is
   skipped on a dry run.)
2. **`Signing secrets missing (CSC_LINK / APPLE_API_KEY_P8). A signed build
   is required — set them as repository secrets; the caller passes them into
   this module explicitly (dry runs sign too).`**
   (`build-mac`, "Guard: signing secrets present") — the secrets were removed
   or the run happened in a context that can't see them. The usual cause of the
   second is the `workflow_call` boundary: `_build-app.yml` reads only the
   secrets it declares under `workflow_call.secrets` AND the caller lists under
   `secrets:`, so dropping either half empties all five no matter what the
   `release-signing` environment holds. Restore them (see the
   [setup checklist](./releasing.md#one-time-setup-checklist)) and re-run. A
   signed build is required on purpose — Squirrel.Mac would strand the
   installed base — and this guard fires on **dry runs too**, because a dry
   run signs everything (it only skips publishing).
The backend image is built, integration-tested, and pushed **inside CI** by
the `build-backend` matrix (amd64 on `ubuntu-latest`, arm64 on
`ubuntu-24.04-arm` — native, no QEMU). Each leg runs
`bin/publish-image $VERSION --no-push` (native single-arch build +
`bin/test-docker`) then pushes its arch by digest; `merge-backend` assembles
the `:VERSION` manifest. There is no longer any "publish the image by hand
before tagging" step. If a `build-backend` leg fails, read its
`bin/publish-image` / `bin/test-docker` output directly; if the arm64 leg
**queues forever**, the account/plan is missing `ubuntu-24.04-arm` runners. For
the infrastructure-flavored failure modes (disk exhaustion, cache-write
permission) see [6.4](#64-build-backend-disk-and-cache).

## 3. macOS signing

### 3.1 Wrong certificate type

- **Symptom (grep):** `The binary is not signed with a valid Developer ID
  certificate` — in the notarytool developer log, verdict `Invalid`.
  Signing itself succeeds, so this only surfaces after the full build +
  notarization round-trip.
- **Cause:** `CSC_LINK` holds an "Apple Development" / "Apple
  Distribution" / "Mac App Store" cert instead of **Developer ID
  Application**. Direct-distribution notarization accepts only the latter
  ([Apple forums](https://developer.apple.com/forums/thread/714156),
  [electron-builder #6094](https://github.com/electron-userland/electron-builder/issues/6094)).
- **Check:** electron-builder prints the identity it picked in its
  `signing` log line — it must start with `Developer ID Application:`. On
  an artifact: `codesign -dvv Syrus.app 2>&1 | grep Authority`. Locally,
  `bin/signing-env` warns about exactly this at build start
  (`syrus_signing_check_mac_cert_type`).
- **Fix:** Export the `Developer ID Application: <name> (<TEAMID>)` cert
  **with its private key** from Keychain Access as `.p12`, re-encode:
  `base64 -i cert.p12 | tr -d '\n'` → `CSC_LINK`. Only the account holder
  can create Developer ID certs.

### 3.2 Mangled CSC_LINK or wrong p12 password

- **Symptom (grep):** `Env CSC_LINK is not correct, cannot resolve` /
  `it doesn't look like a valid base64` — or —
  `MAC verification failed during PKCS12 import (wrong password?)`.
- **Cause:** the base64 was line-wrapped (`base64` wraps at 64/76 chars by
  default on Linux), lost its `=` padding in a copy-paste, or the password
  secret has a stray trailing newline. A `.p12` exported by OpenSSL 3 with
  modern ciphers can also defeat the runner's `security` tool
  ([#6921](https://github.com/electron-userland/electron-builder/issues/6921),
  [community discussion](https://github.com/orgs/community/discussions/179605)).
- **Check:** decode the secret value locally and interrogate it:
  `pbpaste | base64 -d > /tmp/cert.p12 && openssl pkcs12 -in /tmp/cert.p12 -noout -passin pass:<pw>`
  (add `-legacy` under OpenSSL 3 for Keychain exports). Compare
  `shasum -a 256` against your archived `.p12` — a mismatch means the
  secret got corrupted in transit, not the cert.
- **Fix:** regenerate as one line (`base64 -i cert.p12 | tr -d '\n'`), and
  re-enter `CSC_KEY_PASSWORD` avoiding `echo`-appended newlines. If
  OpenSSL opens the p12 but `security` refuses, re-export with
  `openssl pkcs12 -export -legacy` or from Keychain Access.

### 3.3 Keychain hangs on the runner

- **Symptom (grep):** `errSecInternalComponent`, or the job goes silent
  mid-signing (last line is a `signing file=...` invocation) until you
  cancel it. Reproduces only in CI — locally the keychain prompt is
  interactive.
- **Cause:** codesign is blocked on a keychain password prompt that a
  headless runner can never answer — locked keychain or the post-10.12.5
  key partition-list ACL
  ([Apple forums](https://developer.apple.com/forums/thread/666107),
  [2025 Electron writeup](https://www.codejam.info/2025/06/github-action-hanging-macos-app-code-signing.html)).
- **Check:** our workflow does *not* hand-roll a keychain — electron-builder
  manages a temporary one from `CSC_LINK`/`CSC_KEY_PASSWORD`, which
  normally sidesteps this entirely. If it hangs anyway, suspect a runner
  image change (job log header shows the image version).
- **Fix:** re-run first — this class is flaky. If it persists across a
  runner-image bump, the escape hatch is the classic six-command ephemeral
  keychain recipe ending in
  `security set-key-partition-list -S apple-tool:,apple: -s -k "$PW"`,
  but exhaust re-runs and image pinning before hand-rolling it.

## 4. macOS notarization

### 4.1 Invalid verdict: pull the developer log

- **Symptom (grep):** notarytool `status: Invalid` — usually with an empty
  `statusMessage` and nothing but "Processing complete". The reasons are
  **only** in the developer log, never in the summary
  ([notarytool man page](https://keith.github.io/xcode-man-pages/notarytool.1.html),
  [TN3147](https://developer.apple.com/documentation/technotes/tn3147-migrating-to-the-latest-notarization-tool)).
- **Check:** you don't need runner access — the notary service is
  account-scoped, and the [local signing setup](./releasing.md#signing-locally)
  gives your machine the same App Store Connect key CI uses:

  ```bash
  source <(grep -E 'APPLE_API' ~/.config/syrus/mac-signing.env | sed 's/^/export /')
  xcrun notarytool history --key ~/.config/syrus/apple-api-key.p8 \
    --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER"
  xcrun notarytool log <submission-id> --key ~/.config/syrus/apple-api-key.p8 \
    --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER" developer_log.json
  ```

  Read the `issues` array: each entry names the offending file and reason.
  (If you need the submission id from CI instead, re-run with
  `DEBUG=electron-notarize*` in the build step's env.)
- **Fix:** whatever the log says — see [4.2](#42-entitlements-and-hardened-runtime)
  for the usual suspects. **Never blind-retry an Invalid verdict**: it's
  deterministic and will fail identically until the code/config changes.
  (Contrast with [4.3](#43-hangs-and-timeouts), which is retry-first.)

### 4.2 Entitlements and hardened runtime

- **Symptom (grep, in the developer log JSON):**
  `The executable requests the com.apple.security.get-task-allow
  entitlement` / `does not have the hardened runtime enabled` /
  `The signature does not include a secure timestamp`.
- **Cause:** a debug entitlement leaked into the release, hardened runtime
  got disabled, or a new **nested binary shipped unsigned** — in this app
  that means anything new under `extraResources` (the staged Go CLI
  binaries in `resources/cli`, backend assets) or a native `.node` module
  outside the asar
  ([hardened runtime explainer](https://eclecticlight.co/2021/01/07/notarization-the-hardened-runtime/)).
- **Check:** map each issue path from the log to a file in the app. Then
  `codesign -d --entitlements :- Syrus.app` (look for `get-task-allow`)
  and `codesign -dvv` (expect `flags=0x10000(runtime)` and a `Timestamp=`
  line). Note `desktop/electron-builder.yml` already sets
  `hardenedRuntime: true` + `build/entitlements.mac.plist` — a regression
  here almost always came in with a new bundled binary.
- **Fix:** sign every listed path (electron-builder signs what it knows
  about — check nothing is excluded via `signIgnore`/asar config), keep
  `hardenedRuntime: true`, keep default timestamping.

### 4.3 Hangs and timeouts

- **Symptom:** the build step produces no output for 30–120+ minutes
  during the notarize phase; or a transient
  `Failed to notarize via notarytool ... unexpected result` that succeeds
  on plain re-run.
- **Cause:** Apple notary backlog — submissions sit "In Progress"
  server-side for hours during incidents
  ([electron/notarize #179](https://github.com/electron/notarize/issues/179),
  [Apple forums](https://developer.apple.com/forums/thread/736977),
  [tauri discussion](https://github.com/orgs/tauri-apps/discussions/8630)).
  There's no `timeout-minutes` on the job, so the GitHub default (6 h)
  is the only backstop — don't wait for it.
- **Check:** distinguish backlog from breakage from your own machine:
  `xcrun notarytool history ...` (creds as in [4.1](#41-invalid-verdict-pull-the-developer-log)).
  Submission exists and is `In Progress` → queue latency, your config is
  fine. `notarytool log` returning "Submission log is not yet available"
  confirms it (the log only exists after processing completes). Also check
  [Apple System Status](https://developer.apple.com/system-status/) →
  Developer ID Notary Service.
- **Fix:** cancel and re-run the job — the abandoned submission keeps
  processing server-side and costs nothing. Bounded retries are fine for
  this transport/queue class; they are *not* fine for `Invalid`
  ([electron/notarize #219](https://github.com/electron/notarize/issues/219)).

### 4.4 Stapler failures

- **Symptom (grep):** `The staple and validate action failed! Error 65` —
  either during the build or in our **"Verify signature, notarization, and
  update feed"** step (`xcrun stapler validate` on each `.app`). The staple
  runs against the `.app`, not the DMG container — Error 65 on a DMG is
  expected, not a failure.
- **Cause:** no ticket exists for that artifact's cdhash: notarization
  never completed / ended Invalid, the artifact was modified after
  notarization (cdhash changed), or the ticket hasn't propagated to
  Apple's CDN yet
  ([Apple forums](https://developer.apple.com/forums/thread/115670)).
- **Check:** `notarytool history` — was the submission `Accepted`? Compare
  the `.app`'s cdhash (`codesign -dvv`) against the cdhash list in the
  notary log.
- **Fix:** for CDN lag, retry `stapler validate` after 30–60 s. Otherwise
  fix the upstream notarization and re-run. Because `build-mac` uses
  `--publish never` and only STAGES its outputs, a red here leaves the
  GitHub Release untouched, so a re-run has no stale assets to collide
  with. (A failed run does upload a `mac-diagnostics-*` run artifact with
  build.log + the notary log for debugging — deliberately named OUTSIDE
  the `staged-*` namespace so publish's download glob can never attach it
  to the Release, even across re-run attempts.)

- **`Error 68` during the BUILD, not the verify step:** `Failed to staple your
  application with code: 68` / `The staple and validate action failed! Error
  68.`, raised from `@electron/notarize`'s `staple.ts` inside "Build, sign, and
  notarize". Signing and notarization both *succeeded* — notarytool's developer
  log fetches fine — and only Apple's CloudKit ticket lookup
  (`.../gk.ticket-delivery/.../records/lookup`, by the app's cdhash) failed.
  The build step retries three times, backing off 2min then 5min; a release has
  died with two 90-second-apart attempts both hitting it, which is why the wait
  is longer now. Stapling happens in electron-builder's afterSign, before the
  dmg and zip exist, so each attempt is a whole build (~4min). If all three
  fail, Apple's lookup is down for you — check
  [Apple's system status](https://www.apple.com/support/systemstatus/) and
  re-run later rather than changing anything.

- **Different symptom, same step — `Error 68`:** `The network connection was
  lost.` / `CloudKit's response is inconsistent with expections` /
  `The validate action failed! Error 68.` This is not your artifact.
  `stapler validate` (and `spctl`) look the ticket up in Apple's CloudKit, so
  they fail when that request does — with a signed, notarized, correctly
  stapled app sitting on disk. The verify step now retries both with backoff
  (5 attempts, 15s→60s), logging `::warning::` per retry, so a single hiccup no
  longer reds a release; `::error::… still failing after 5 attempts` means the
  outage lasted ~2.5 minutes and a re-run is the right move.

## 6. electron-builder generalities

### 6.1 Green build, unsigned artifact

- **Symptom (grep):** `skipped macOS application code signing` or
  `skipped macOS notarization` — the build **succeeds** and ships a
  Gatekeeper-blocked app. This is electron-builder's default behavior for
  missing/invalid signing config
  ([#4295](https://github.com/electron-userland/electron-builder/issues/4295)).
- **Cause:** no resolvable identity (wrong cert type also lands here), an
  empty env var, or `CSC_IDENTITY_AUTO_DISCOVERY=false` anywhere in the
  env — which disables signing *even when `CSC_LINK` is set*
  ([#7515](https://github.com/electron-userland/electron-builder/issues/7515)).
  The `build-mac` job never sets that variable — signing runs identically on
  dry and real releases (`dry_run` gates only `publish`, not the build) — so
  if `CSC_IDENTITY_AUTO_DISCOVERY=false` ever appears in the job env, every
  release silently unsigns. The `--publish never` flag stages instead of
  uploading; it does **not** disable signing.
- **Check:** grep every release log for `skipped` — cheap and decisive.
  The workflow's defenses are the "Guard: signing secrets present" step
  (catches *absent* secrets, not invalid ones) and the post-build verify
  step (`codesign --verify --deep --strict` + `Developer ID Application`
  grep + `stapler validate`), which is the real backstop.
- **Fix:** address whichever section above the skip reason points at.
  Note `forceCodeSigning: true` (which turns skips into hard failures,
  per [electron-builder docs](https://www.electron.build/configuration))
  is deliberately *not* in `desktop/electron-builder.yml` — it would break
  unsigned local dev builds. If adding it, inject via CLI override in the
  release workflow only.

### 6.2 Publish-job failures

The `publish` job is a **near-atomic** go-live built on a draft-release
pattern — it runs only after every build job succeeded, and it works in this
order: snapshot where `:latest` points now, create an **invisible draft**
release carrying the tag + every staged asset + generated notes, publish the
release, then move the stable image `:latest` pointers. A `Roll back on
failure` step (`if: failure()`) deletes the release + tag (`gh release delete
--cleanup-tag`) and reverts `:latest` to the snapshotted digest. Prereleases
never move `:latest`.

When `review_notes` holds the release as a draft, the Release run deliberately
does not move `:latest`. Publishing that draft in GitHub starts
`promote-release-images.yml`, which snapshots and promotes the backend and
plugin pointers, rolls them back if promotion fails, advances the `release`
tag, and deploys the website. A failure there leaves the GitHub Release public
but keeps or restores the prior `:latest`; fix the GHCR problem and re-run the
failed **Promote published release images** workflow job.

- **`no staged artifacts to publish`** ("Create the draft release" step) —
  `publish` downloads the `staged-*` upload-artifacts, `find`s every file,
  and aborts if the set is empty. This means a build job went green but
  produced nothing to stage (its `upload-artifact` steps use
  `if-no-files-found: error`, so an empty stage normally reds the build job
  first — reaching this error implies the artifacts expired or the download
  matched nothing). Because the assets go into a **draft**, an abort here
  leaves nothing visible, and the rollback step cleans up the draft + tag.
  **Check:** open each build job's "Stage …" step and its `upload-artifact`
  step; confirm `staged-cli` / `staged-mac` exist under
  the run's artifacts and haven't passed their 7-day retention. **Fix:**
  re-dispatch the whole pipeline — the builds are cheap relative to a broken
  release, and nothing was published.

- **`imagetools create` fails moving `:latest`** ("Move image :latest to the
  released version" step) — `docker buildx imagetools create -t
  ghcr.io/tkadauke/syrus-backend:latest ...:$VERSION` copies the already-pushed
  multi-arch manifest onto `:latest`. A failure here is auth/permissions on
  GHCR, not a build problem: the versioned image already exists (build-backend
  pushed it). The rollback step deletes the just-published release + tag and
  reverts `:latest` to the snapshotted digest. **Check:** the "Log in
  to GHCR" step succeeded (it uses `github.actor` + `GITHUB_TOKEN`);
  the top-level `permissions:` still grants `packages: write`; the
  `syrus-backend` package isn't locked to a different owner. **Fix:** restore the
  packages-write grant / GHCR permission and re-dispatch the pipeline. (The old
  "release already live, re-run just this move by hand" recovery no longer
  applies — the draft pattern rolls the whole attempt back instead of leaving a
  live release with a stale `:latest`.)

- **`denied: permission_denied: write_package`** (build-backend, and it would
  also break the `:latest` move) — the built-in `GITHUB_TOKEN` can't push to
  `ghcr.io/tkadauke/syrus-backend`. A user-owned GHCR package is writable by a
  repo's `GITHUB_TOKEN` only when the package is **connected** to that repo. A
  package born from a CI publish connects automatically (reinforced by the
  `org.opencontainers.image.source` LABEL in the Dockerfile), so a fresh
  `syrus-backend` should never hit this. You'd only see it if the package was
  first created *outside* CI — e.g. an early `bin/publish-image` run from a
  laptop — which is exactly how the old `syrus-local` package broke.
  **Fix (no PAT):** on the package page → *Package settings → Manage Actions
  access → Add Repository → `tkadauke/syrus` → Write*. That connects it; the
  `GITHUB_TOKEN` then pushes it, moves `:latest`, and writes `:buildcache` (all
  the same package). **Confirm first with a `dry_run`** — its build-backend runs
  the same login + cache export, so a `write_package` denial there is the early
  warning. (A classic `write:packages` PAT dropped into a `GHCR_TOKEN` secret
  would also work, but it's a broader, rotation-bound credential you don't need
  for a same-owner package — prefer connecting the package.)

### 6.3 Update feed integrity

- **Symptom (grep, in client logs):** `Cannot find latest-mac.yml in the
  latest release artifacts` (HttpError 404), blockmap 404s /
  `Cannot parse blockmap`, or sha512 checksum mismatches — a published
  release that breaks auto-update in the field.
- **Cause:** an asset was renamed/re-uploaded by hand after the ymls were
  generated — `latest-mac.yml` embeds exact file names, sizes, and sha512
  hashes
  ([#4942](https://github.com/electron-userland/electron-builder/issues/4942),
  [#3936](https://github.com/electron-userland/electron-builder/issues/3936)).
  A *published* release should no longer be missing part of its asset set on
  its own: `publish` uploads everything into an invisible **draft** and only
  flips it live once complete, and a partial/failed upload leaves that draft
  hidden and is cleaned up by the rollback step — so hand-editing after the
  fact is now the realistic way a published feed goes partial.
  The mac `zip` targets are load-bearing: dmg-only builds can't produce
  `latest-mac.yml` at all, and Squirrel.Mac installs from the zip
  ([#2137](https://github.com/electron-userland/electron-builder/issues/2137)) —
  the comment in `desktop/electron-builder.yml` saying zip is REQUIRED
  is not decorative.
- **Check:** `gh release view vX.Y.Z` and confirm the full set: the macOS zip,
  `latest-mac.yml`, `Syrus.dmg`, and every macOS `*.blockmap`. The build jobs
  verify these are present before staging (`grep -q "$VERSION-universal.zip"
  latest-mac.yml`), and `publish` uploads whatever was staged in one
  `gh release create`. The stable-named `Syrus.dmg` alias is *outside* the feed
  (website permalink only) — clobbering it is always safe.
- **Fix:** re-dispatch the pipeline so the feed is regenerated and uploaded
  as a matched set. Never hand-edit, rename, or re-upload a published asset —
  every client hash check fails against a modified file. If the ymls and
  binaries have diverged beyond repair, ship a patch release; that's cheaper
  than un-breaking a poisoned feed.

### 6.4 build-backend disk and cache

Each `build-backend` matrix leg builds ONE arch of the backend image (the mise
ruby/node/python/go toolchain — a fat image) natively; its two failure modes
are infrastructure, not code. (Per-arch native builds use less disk than the
old single-runner multi-arch fat build, but the reclaim step stays as headroom.)

- **`no space left on device`**
  - **Cause:** the fat image overflows the GitHub runner's ~14GB of free disk
    during the build.
  - **Check:** the failure appears in the Docker/buildx build step, not in
    `bin/test-docker`. The job's **"Free disk space"** step prints `before:` /
    `after:` `df -h /` lines — read them to see how much headroom the build
    actually had.
  - **Fix:** the "Free disk space" step already reclaims ~25GB of preinstalled
    SDKs (`/usr/share/dotnet`, `/opt/ghc`, `/usr/local/lib/android`, the CodeQL
    toolcache, boost, JVMs, `AGENT_TOOLSDIRECTORY`) plus a `docker image prune`
    before building — that is the fix, and it's why the build stopped hitting
    this. If it recurs (the image grew, or the runner shrank), reclaim more
    directories in that step or move `build-backend` to a larger runner.

- **`403 Forbidden` / `denied` writing the BuildKit cache**
  - **Cause:** the BuildKit registry cache ref
    (`SYRUS_DOCKER_CACHE_REF=ghcr.io/tkadauke/syrus-backend:buildcache`) must be a
    package the GHCR token can **write**. `cache-from` only *reads* it (fine as
    long as the package is public), but `cache-to` *writes* it, and needs the
    same GHCR auth as the image push. The previous default,
    `ghcr.io/tkadauke/syrus:cache`, 403'd because that package isn't writable by
    the token — hence the move to the image's own `syrus-backend` package.
  - **Check:** the `cache-to`/export line in the buildx output shows the 403
    against `ghcr.io/…:buildcache`. Because `:buildcache` is just a tag on the
    `syrus-backend` package, a 403 here is the same root cause as a
    `write_package` denial on the image push — the package isn't connected to
    the repo.
  - **Fix:** a cache-write 403 is **non-fatal** — the build proceeds cold
    (slower, but green). Restore warm caching the same way you fix the image
    push: connect the `syrus-backend` package to the repo (see the
    `write_package` entry above). No separate token needed — same package.

### 6.5 The nightly test build is the release gate

Almost every red release has been a breakage that landed on `main` days or
weeks earlier, sitting behind another one. The release found them one at a
time, and each repair round cost another full run. The nightly
`test-build.yml` runs the identical `_build-app.yml` spine, so a red nightly
is a red release on that commit. A scheduled failure opens (or comments on)
one `nightly-build-failure` issue, and the next green nightly closes it. The
CLI's Go suite also runs in `ci.yml` on every push, not only in
`bin/release-cli`.

- **Compose `unbound variable` in the setup service.** A YAML merge key is
  shallow, so a service that merges `*app` and sets its own `environment:`
  drops the shared variables. Services merge `*app-env` into their own map;
  `spec/config/compose_shared_env_spec.rb` enforces it.
- **CLI plugin dev acceptance.** `TestPluginDevDockerIntegrationReloadsFixture`
  runs in `build-backend` against the image that leg just built. It never runs
  against the published `:latest`, which would hold every CLI change back
  until the backend it needs had already shipped. In `build-cli` it skips.
- **Plugin image `permission_denied`.** GHCR lets the workflow's
  `GITHUB_TOKEN` push only to packages linked to this repository. Every
  `plugins/*/container/Dockerfile` labels its final stage with
  `org.opencontainers.image.source`, so a package created by any push is
  linked. For an existing unlinked package, connect it in the package
  settings and grant the repository write access.

## 7. Reproduce locally to bisect

The single most useful move on a confusing red run: take CI out of the
equation. Per [releasing.md](./releasing.md#signing-locally),
`bin/release-desktop` (via `bin/signing-env`) reads the same credential
names from `~/.config/syrus/mac-signing.env` +
`~/.config/syrus/apple-api-key.p8` and runs the identical electron-builder
path — signing and notarizing for real, no tag or CI minutes spent.

```bash
bin/release-desktop v0.0.0-debug --skip-tests
```

Then bisect:

| Local | CI | Conclusion |
| --- | --- | --- |
| red | red | credential/config problem (cert type, expired cert, entitlements, bad key) — fix the credential, sections 3–4 |
| green | red | CI-side: secret got mangled in transit (compare decoded-p12 `shasum` local vs. a temporary debug step), runner image changed (job log header), or Apple was backed up at that hour |
| was green, red now, no diff | — | external: [Apple System Status](https://developer.apple.com/system-status/), runner image migration, GHCR availability |

Battle scars for the local leg:

1. **Run from a clean, non-Dropbox clone.** Cloud-synced xattrs break
   codesign nondeterministically (already warned in releasing.md — it's
   real, and this repo's primary checkout lives in Dropbox).
2. `bin/signing-env` prints a wrong-cert-type warning at build start and a
   mode warning if the env files aren't `chmod 600` — read its output
   before blaming CI.
3. The notary service is account-scoped, not machine-scoped: your local
   `notarytool history` / `log` sees CI's submissions too
   ([4.1](#41-invalid-verdict-pull-the-developer-log)). That's usually
   faster than adding debug steps to the workflow.
