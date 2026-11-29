# macOS host pitfalls

Traps for anyone who changes `bin/macos-worker`, `bin/macos-runtime-env`,
`bin/install-macos-worker`, `bin/uninstall-macos-worker`,
`bin/syrus-macos-updater`, or the code paths that serve them. Each one has
bitten a production host. The scripts run on macOS only, so Linux CI does not
catch these traps; the `spec/bin/*macos*` specs do. The inventory is in
[the macOS workers map](../maps/macos-workers.md), and operations start at
[the hub](../operations/macos-workers.md).

## BSD `mv` follows a destination symlink

**Symptom:** after an install or update, `/opt/syrus/current` still points
at the old release, and a `current.next` link appears inside that release.
**Cause:** when the destination is a symlink to a directory, BSD `mv -f` moves
the source *into* that directory. **Prevention:** replace the link itself.
The installer uses `mv -h -f`, and the updater uses Ruby `File.rename`
(`activate_release`). Never write a plain `mv` onto `current`.

## `/var` is `/private/var`

**Symptom:** the updater prunes the release it just activated, which leaves
`current` dangling. Separately, Claude resume finds no transcripts for
workspaces under `/var/lib/syrus`. **Cause:** `pwd -P` and the OS-reported
cwd resolve `/var` to `/private/var`, while `find` and stored paths keep the
unresolved prefix, so equality checks never match. **Prevention:** compare
paths only after resolving both sides. See `prune_releases` in
`bin/syrus-macos-updater`, `ClaudeAgent::SessionPaths.encoded_project`, and
`ImmutableSourceCheckout`.

## bash 3.2 and empty arrays under `set -u`

**Symptom:** every `curl` in the updater aborts with
`CURL_AUTH_ARGS[@]: unbound variable`. **Cause:** macOS ships bash 3.2, where
expanding an empty array under `set -u` is an error. Bash 4.4+ on Linux
accepts it, so specs run on Linux miss it. **Prevention:** expand optional
arrays as `${ARR[@]+"${ARR[@]}"}`, and test the empty case.

## Bundler rewriting a root-owned lockfile

**Symptom:** `bundle install` fails during activation while trying to write
`Gemfile.lock`. **Cause:** a Bundler newer than the lockfile's `BUNDLED WITH`
rewrites the lockfile, and the release tree is root-owned. **Prevention:**
every install runs with `BUNDLE_FROZEN=true` (installer and updater).

## Precompiled native gems on a frozen install

**Symptom:** a frozen `bundle install` fails on an arm64 Mac for a gem that
installs fine on Linux. **Cause:** the precompiled darwin build does not
support the pinned Ruby, and frozen mode refuses to fall back to the source
gem. **Prevention:** mark the gem `force_ruby_platform: true` in the
`Gemfile`, as was done for `bcrypt_pbkdf`.

## Anything from Homebrew or `/usr/local`

**Symptom:** after an unrelated `brew upgrade`, the worker's Ruby, Node, or
`mysql2` fails to load. **Cause:** Homebrew is shared with every account on
the host and upgrades its libraries in place. **Prevention:** resolve
everything through `bin/macos-runtime-env`. Keep the plist `PATH` at
`/usr/bin:/bin:/usr/sbin:/sbin`, and keep the `images` gem group out of the
Mac bundle (`BUNDLE_WITHOUT=images`): Active Storage's engine config loads
`ruby-vips` on every Rails boot whenever the gem is in the bundle, so an
environment switch cannot keep libvips out. A new
native dependency gets a pin in `config/macos_worker_toolchain.env` with a
SHA-256, never a `brew install`. `bin/macos-worker-check` fails if `PATH`
contains Homebrew.

## Running release code as root before it is verified

**Symptom:** none, until someone uploads a malicious release. **Cause:** the
updater runs as root, so sourcing a helper from the downloaded tree, or
executing its pin file, would run unverified code. **Prevention:** the updater
sources its own installed `macos-runtime-env`.
`syrus_macos_toolchain_value` *parses* `config/macos_worker_toolchain.env`
rather than sourcing it. Signature verification comes before anything else
touches the artifact.

## Holding a deploy's release behind the drain directive

**Symptom:** a deploy times out waiting for every Mac, and the updaters log
nothing new. **Cause:** Syrus always sends a `drain` directive, and its state
is `none` for an immediate release. An updater that treated any directive as
a hold never updated. **Prevention:** hold only while the drain state is
something other than `none` or `updating` and has not been forced
(`extract_metadata` in the updater). Keep `enabled` true for
`rollout: immediate` (`MacosWorkerUpdatesController#desired_payload`).

## Trusting `GIT_SHA` from the env file

**Symptom:** a host reports a revision it is not running, so the skew guard
either idles a current host or admits a stale one. **Cause:** an env-file
`GIT_SHA` from an earlier manual install outlived the releases.
**Prevention:** `bin/macos-worker` takes the revision from the release's
`GIT_SHA` file and ignores the env value.

## Building the release from `HEAD` during a deploy

**Symptom:** the Mac release carries a different commit from the cluster.
**Cause:** another session committed while the deploy was running.
**Prevention:** the deploy passes `SYRUS_RELEASE_GIT_REF=<deploy sha>` to
`bin/release-macos-worker`, which then packages from git, not from the working
tree.

## Tunnelling the database through `kubectl port-forward`

**Symptom:** queries hang forever, MCP tool calls time out, and then Syrus
declares the worker dead and discards in-flight work. **Cause:** a
port-forward relays every connection over one API-server stream that stalls
and drops connections without resetting the local socket. **Prevention:**
connect directly (see
[network requirements](../operations/macos-worker-host.md#network-requirements)).
The installer and uninstaller remove the retired tunnel services, and
`bin/macos-worker` bounds every DB socket operation (`DB_*_TIMEOUT`) so a dead
connection fails instead of hanging.

## A shutdown budget longer than launchd's

**Symptom:** updates SIGKILL in-flight Runs. **Cause:** launchd kills a job
that is still running at `ExitTimeOut`. **Prevention:** keep
`SOLID_QUEUE_SHUTDOWN_TIMEOUT` (3540, in `bin/macos-worker`) below the worker
plist's `ExitTimeOut` (3600), and change both together.

## Running the services as `Background` launchd jobs

**Symptom:** whenever another account builds on the host, the worker's
heartbeats lapse and updates take many minutes to unpack a release. **Cause:**
launchd runs `ProcessType` `Background` jobs at the lowest CPU priority with
throttled disk I/O, below any interactive build. **Prevention:** both plists
in `config/launchd/` use `Standard`; `spec/bin/macos_worker_spec.rb` guards
it. Plist changes reach a host only through `bin/install-macos-worker` (see
[when to rerun the installer](../operations/macos-worker-host.md#install)).

## A Bundler setting in the shared config outranking the environment

**Symptom:** `mysql2` fails to link (`library 'zstd' not found`), or builds
against Homebrew's MySQL client although `BUNDLE_BUILD__MYSQL2` names the
private one. **Cause:** Bundler ranks the local config
(`$BUNDLE_APP_CONFIG/config`, here `/opt/syrus/shared/bundle-config/config`)
above environment variables, and older setups wrote a Homebrew
`build.mysql2` there. **Prevention:** the installer and the updater both run
`bundle config unset --local build.mysql2` before `bundle install`. Pass new
Bundler settings through `syrus_macos_bundle_env`, never `bundle config
--local`.

## Unchecked steps in the updater

**Symptom:** the updater reports a release as activated, and the worker then
crash-loops with `Could not find <gems> in locally installed gems`.
**Cause:** `run_once` runs as an `if` condition, where bash ignores
`set -e`, so a failed `bundle install` did not stop the activation.
**Prevention:** every step in `bin/syrus-macos-updater`'s `run_once` and
`prepare_release` checks its own status and returns; a failed preparation
reports `failed` and leaves `current` on the old release.
`spec/bin/syrus_macos_updater_spec.rb` guards it.

## Full Chromium under a launchd daemon

**Symptom:** `playwright-mcp` starts, but every navigation hangs, and with
`DEBUG=pw:browser` Chromium logs `bootstrap_look_up ... MachPortRendezvousServer:
Permission denied`, `dock_plist is not an NSDictionary`, and `Network service
crashed` in a loop. **Cause:** full Chromium is a GUI app whose helper
processes need a login session's Mach bootstrap; the worker is a system-domain
launchd daemon (`SessionCreate` and `launchctl asuser` do not help).
**Prevention:** Mac workers install only Playwright's headless shell
(`playwright install --only-shell chromium`) and point
`SYRUS_BROWSER_EXECUTABLE_PATH` at it. Test browser changes in the daemon
context, not with `sudo -u` from an SSH session.

## Job builds falling back to Homebrew's `mysql_config`

**Symptom:** a workflow's `prepare` fails in `bundle install` with `Using
mysql_config at /opt/homebrew/opt/mysql-client/bin/mysql_config` and `library
'zstd' not found`. **Cause:** workflow steps get only `PATH` (and a few
other variables) from the worker, not its `BUNDLE_BUILD__MYSQL2`, and
mysql2's extconf falls back to hard-coded Homebrew locations when `PATH` has
no `mysql_config`. **Prevention:** `syrus_macos_runtime_path` includes the
pinned MySQL client's `bin`, which holds only `mysql_config`.

## The updater's report keeping a Mac worker looking live

**Symptom:** a Mac worker's published capabilities or environment checks are
hours old (`capability_diagnostics.environment_smoke.observed_at`), it records
almost no host-health samples, yet `last_heartbeat_at` is always fresh.
**Cause:** the updater's status report used to set `last_heartbeat_at` every
minute, and the worker's heartbeat writes only when that column is a tick
old, so the worker almost never published; a dead worker looked live, too.
**Prevention:** the report endpoint leaves `last_heartbeat_at` to the worker
(it seeds it only on a row that has none). On a Mac, judge liveness by the
worker's own fields, never by the updater's `observed_at`.

## Spawning subprocesses in Solid Queue's supervisor

**Symptom:** a command run from the supervisor process (the heartbeat thread)
fails with `undefined method 'exitstatus' for nil`, now logged as `reaped by
another waiter`. **Cause:** Solid Queue's fork supervisor reaps every exited
child with `waitpid2(-1)`, so it can reap a child before Ruby's own waiter
does. **Prevention:** do not spawn from the supervisor; the environment
checks run in a forked child (`WorkerEnvironmentSmoke.compute_in_child`).

## Simulators left booted after a Run

**Symptom:** the worker account holds hundreds of processes and tens of
gigabytes long after its last Run; `xcrun simctl list devices booted` (as the
worker, with `HOME=/var/lib/syrus`) shows a device. **Cause:** `xcodebuild
test` boots the simulator it needs and leaves it running, and a Run cannot
shut down its own: Runs on a host share the worker account's devices.
**Prevention:** `IosSimulatorReapJob` (every 10 minutes, on each simulator
host's `worker-<hostname>` queue) shuts down booted devices once the host has
had no work for `IosSimulatorReaper::IDLE_AFTER`. To clear one by hand, run
`xcrun simctl shutdown all` as the worker account; never kill its processes.

Return to the [pitfalls index](README.md).
