# iOS plugin

The `ios` plugin (`plugins/ios/`) defines typed grader patterns for iOS and
Swift work that runs on native macOS workers. It does not add iOS-specific
routing branches. Each generated grader is an ordinary `.syrus.yml` grader
with execution `capabilities`, timeout metadata, and artifact metadata, so the
same worker-placement model can serve other platform toolchains later.

## Xcode simulator tests

Use `type: xcodebuild` for common `xcodebuild test` or build validation. The
grader requires exactly one of `workspace:` or `project:`, requires `scheme:`,
defaults the simulator destination to `platform=iOS Simulator,name=iPhone
16,OS=latest`, and writes isolated build products under the workspace:

```yaml
grade:
  - type: xcodebuild
    workspace: MobileApp.xcworkspace
    scheme: MobileApp
    destination: "platform=iOS Simulator,name=iPhone 16,OS=latest"
    derived_data_path: .syrus/DerivedData/mobile
    result_bundle_path: build/syrus/MobileApp.xcresult
    compilation_cache: true
    compilation_cache_retention_days: 21
    junit_output: build/syrus/junit/mobile.xml
    timeout_minutes: 45
```

The command removes the configured result bundle before running because
`xcodebuild` refuses to overwrite an existing `.xcresult`. It passes
`CODE_SIGNING_ALLOWED=NO` and `CODE_SIGNING_REQUIRED=NO` for ordinary simulator
tests. If a repository needs signing, keep Keychain/provisioning setup in the
macOS worker runbook and repository-owned scripts; do not put secrets in
`.syrus.yml`.

The typed grader leaves Xcode's native compilation cache disabled by default.
Enable the Build Cache plugin and set `compilation_cache: true` to opt in.
Syrus probes the selected Xcode and
Swift compiler with a short timeout before enabling it; an older, unsupported,
or unhealthy toolchain runs the same build without caching. A native CAS error
also causes one uncached retry. This is not the `build_cache` plugin's sccache
integration and its diagnostics are reported separately.

The cache lives under
`$SYRUS_XCODE_COMPILATION_CACHE_ROOT` (default
`$SYRUS_DATA_ROOT/cache/xcode-compilation`, with `/var/lib/syrus` as the data
root fallback) rather than DerivedData or a Workflow checkout.
Toolchain-specific weekly generations allow concurrent Xcode builds
to use CAS's native concurrency while old, inactive generations are removed
after `compilation_cache_retention_days` (21 by default, configurable from 1
through 90). The generated diagnostic log reports whether caching was enabled,
unsupported, disabled, or retried, the effective path, and Xcode's native
hit/miss remarks.

Reuse is host-local. Cache keys remain sensitive to the Xcode/Swift toolchain,
SDK, build settings, inputs, and—in toolchains without suitable prefix
mapping—absolute checkout paths. Syrus does not claim reuse across different
Mac workers and does not persist or share whole DerivedData directories.

Use `-workspace` when the app has a workspace (especially with CocoaPods or
Swift packages that generate one) and `-project` only for project-only apps.
Always name the scheme explicitly and choose a simulator destination available
on the Mac worker pool; keep `OS=latest` only when the fleet is kept current.
If a formatter emits JUnit XML, write it to a stable path such as
`build/syrus/junit/ios-tests.xml` and declare it as the grader's `junit_output`.

## Swift Package Manager

Use `type: swiftpm` for Swift Package Manager validation on the same macOS
worker pool:

```yaml
prepare:
  - swift package resolve

grade:
  - type: swiftpm
    package_path: Packages/Shared
    build_path: .syrus/DerivedData/shared
    action: test
    timeout_minutes: 20
```

Set `action: build` when the target should compile only. `build_path` is
isolated per run by default, matching the Xcode DerivedData isolation pattern.

For a repository-root `Package.swift`, the plugin's prepare detector can
auto-detect `swift package resolve`. Xcode dependency resolution should stay
explicit because `xcodebuild -resolvePackageDependencies` needs the same
workspace/project and scheme choices as the grader.

## Capabilities and artifacts

Both grader types default to:

```yaml
capabilities:
  os: macos
  arch: arm64
  toolchain: xcode
  runtime: ios_simulator
```

The generated metadata records the `.xcresult` bundle, DerivedData/SwiftPM
build directory, and a distinct Xcode compilation-cache diagnostic log as
artifacts. If the command or wrapper emits JUnit XML, set
`junit_output:` so normal test-result ingestion and target health signals can
consume structured results. Leave it unset when the command only emits
`xcodebuild` logs and an `.xcresult` bundle.

## Planning iOS implementation work

An iOS implementation proposal should declare macOS placement explicitly:

```json
{
  "planned_execution": {
    "project_label": "iOS App",
    "target_label": "//apps/ios:test",
    "capabilities": {
      "os": ["macos"],
      "arch": ["arm64"],
      "toolchain": ["xcode"],
      "runtime": ["ios_simulator"]
    }
  }
}
```

Use the same primary placement for mixed iOS/backend work when the agent must
edit and test the iOS app in the same attempt. Backend graders can retain their
own Linux target requirements.

## Typed deploy: `ios_beta`

The plugin also contributes the `ios_beta` deploy type (`zealot_ios` remains as an alias), which builds signed archives on a macOS worker and ships them either to a Zealot instance as an ad-hoc iOS `.ipa` (`destination: zealot`, the default) or to TestFlight for iOS and macOS (`destination: testflight`, with `platforms: [ios, macos]` and optional `testflight_groups`). See "Typed deploys" in the Deploy documentation for the `.syrus.yml` keys, the `$(BUNDLE_ID_SUFFIX)` / `$(DISPLAY_NAME_SUFFIX)` contract apps must follow, and the plugin settings (Apple team ID, credential-store handles for the App Store Connect key, plus the Zealot base URL and token handle for Zealot).

## Simulator driver and worker setup

The iOS plugin controls simulators on macOS workers through
`simctl` (lifecycle, install, launch, logs) and `idb` (touch/text/button
input, accessibility tree, screenshots, video). No change to the app under test
is needed.

Set up a Mac worker:

1. Install Xcode and a simulator runtime; check `xcrun simctl list runtimes`.
2. Install `idb_companion` (`brew tap facebook/fb && brew install idb-companion`)
   and the client (`pipx install fb-idb`).
3. Put both on the worker's `PATH` and verify `idb --version` and
   `idb_companion --version`.

A worker with both tools advertises `toolchain: idb` and
`toolchain: idb_companion`, and records their versions in its capability
diagnostics. Work that needs them can require those toolchains.

## Simulator visual review

Add an explicit target to the root `.syrus.yml`. Use a repository-relative
project path, a shared app scheme, and launch arguments your app understands.
This example assumes `-ui` opens a predictable Home screen.

```yaml
visual_review:
  enabled: true
  targets:
    - name: App
      provider: ios_simulator
      build:
        project: App.xcodeproj
        scheme: App
      launch:
        args: ["-ui"]
      captures: ["Home"]
```

Each review creates a blank simulator with the selected device’s hardware
type and OS. The relay reserves names beginning with `Syrus-Review-` and
deletes the review device on teardown. Update the Mac relay before using
this feature. If it cannot create a private simulator, startup fails.
Keep project and workspace paths inside the delivered tree. Absolute
paths, parent traversal and symlinks leading outside the tree are rejected.
Set the container in `project` or `workspace` and omit it from `build.args`.

Syrus sends the working tree to a connected Mac relay, builds and installs
the app, then launches the built bundle on that Mac. Make sure the Xcode
project is present in the delivered source. A missing eligible relay or
failed setup stops the review before the reviewer starts.

The reviewer uses `runtime_inspect` for the accessibility tree and
`runtime_snapshot` for an intermediate image. At Home, call
`runtime_capture_artifact` with `checkpoint_label: "Home"` to save the PNG
in the Job’s Visual review evidence. The host running the review tools needs
libvips and the `images` bundle group to decode screenshots. The Mac relay
doesn't need them. An unreadable PNG returns an error and saves no evidence.
Check the result before reporting the checkpoint as captured.

## iOS Simulator runtime sessions

The plugin registers the `ios_simulator` runtime session provider ("iOS
Simulator"), so the Runtime panel and the `runtime_*` tools can drive a
simulator on a Mac worker. `runtime_start` selects it automatically for a
repository with an `.xcodeproj` or `.xcworkspace` (at the root or one level
down) or a `Package.swift` declaring an `.iOSApplication` product (built by scheme, no container); pass `provider: ios_simulator` to
choose it explicitly.

Placement: the session runs on a connected runtime relay daemon whose worker
advertises `os: macos`, `runtime: ios_simulator` and `toolchain: [idb, idb_companion]`
(see the Runtime relay documentation for starting the daemon on the Mac). With
no such worker connected, `runtime_start` fails with a message naming the
requirement.

Source delivery: the Mac does not need to share a filesystem with Syrus. When
the session starts, and again before every `runtime_build_or_reload`, Syrus sends the
session's working tree to the worker over the relay and the build runs in that
worker-local copy (the build tool result reports `source` with the delivered
fingerprint and how many bytes had to be sent). The shipped tree is the current
working tree, not just `HEAD`: tracked files at their current content (uncommitted
edits included, deleted files omitted) plus untracked files that git does not
ignore. After the first delivery only changed files travel, unchanged files keep
their identity on the worker, and the worker-local `DerivedData` is kept, so
rebuilds stay incremental. Limits: at most 256 MB in total, 64 MB per file and
20,000 files, within a 5 minute delivery deadline; a larger tree fails the
start or build with a `source_too_large` error (add large generated or vendored
directories to `.gitignore`). Never shipped: `.git`, `.syrus/` (including
`DerivedData`), `.claude/`, `.codex/`, `.muse/`, build products (`DerivedData`,
a top-level `.build/`), symlinks, and credential-shaped files (`.env` and
`.env.*`, `*.pem`, `*.key`, `*.p8`, `*.p12`, `id_rsa*`, `id_ed25519*`, `.netrc`,
`credentials.json`); `.syrus.yml` is shipped. Stopping the session removes its
worker-local source and `DerivedData`; leftovers from sessions that vanished
(daemon restart, crash) are swept when another session starts on that worker
and after a day of inactivity. Changes made on the Mac are never synced back.

Chat sessions exclude review devices from selection, even by UDID. Chat starts serialize
device selection, boot, and a worker-local claim, so sessions may share a
booted device without both claiming its boot. A chat stop never shuts a shared simulator
down because a separate Run may be using the same worker device; the host-idle
reaper checks both active Runs and runtime sessions before shutdown. A
pre-booted simulator's companion stops only after the final claim is released.

What each tool does:

- `runtime_start`: picks and boots a device (options `device_name`, `os_version`,
  `udid`; by default the destination of the repository's `type: xcodebuild`
  grader, else the newest iOS device), starts its `idb_companion`, and records
  the UDID on the session. A device that was already booted is reused and is
  left running when the session stops.
- `runtime_build_or_reload`: runs `xcodebuild build` for that device into a
  per-session DerivedData directory (`.syrus/DerivedData/ios-runtime-<id>`) and
  installs the app. Workspace/project, scheme and extra arguments come from the
  `type: xcodebuild` grader in `.syrus.yml`; the options `scheme`, `workspace`,
  `project`, `destination` and `args` override them. A failed build returns
  `error: build_failed` with the end of the build output.
- `runtime_launch`: finds the bundle id from the built `.app`, then launches it
  with `args` and `env`, terminating a running copy first.
- `runtime_snapshot` takes a simulator screenshot. In chat it files a media
  document and updates the panel's latest frame. In visual review it returns
  the image for inspection.
- `runtime_logs`: cursor-based reads over build output and the device's `log
  stream`, through the relay's byte channel. Log-stream lines are pushed to the
  channel when the logs are read, so a very recent line may appear on the next
  read.
- Live video: the session advertises `stream: mjpeg`, so while the session is
  active and its worker's relay daemon is connected the Runtime panel shows
  the simulator as live MJPEG video (`stream_url`; it is absent once the
  session stops). Video is started lazily: the worker runs `idb video-stream`
  only while a viewer has the stream open, and stops it about 25 seconds after
  the last viewer leaves, when the session stops, or when the relay
  connection drops. If idb video keeps failing, the session's `video` metadata
  turns `degraded` and the panel is fed a screenshot every ~10 seconds
  (`latest_frame_url`) while the stream restarts with backoff.
  Performance knobs (worker environment, read when a stream starts):

  | Variable | Default | Range | Effect |
  | --- | --- | --- | --- |
  | `SYRUS_IOS_VIDEO_FPS` | 10 | 1–30 | frame-rate cap (frames above it are discarded) |
  | `SYRUS_IOS_VIDEO_MAX_DIMENSION` | 960 | 240–2048 | longest edge in pixels (idb `--scale-factor`) |
  | `SYRUS_IOS_VIDEO_QUALITY` | 0.6 | 0.1–1.0 | JPEG quality (idb `--compression-quality`) |

  Limits: one idb stream per session no matter how many viewers (the worker
  encodes once; each viewer then costs only web-process bandwidth and a Puma
  thread, capped at 4 per session). Frames are dropped, never queued, while the
  relay is backed up, and a run of drops steps the stream down (lower rate,
  smaller, lower quality) for up to three levels; a new stream starts at full
  quality again. MJPEG sends every frame whole, so it costs more bandwidth than
  a video codec; H.264 can be added later through the relay's codec metadata
  (`idb video-stream --format h264`) without a protocol change, but needs a
  WebCodecs/MSE panel renderer. Verified only against a fake driver and fake
  relay; real idb video has not been exercised.
- `runtime_stop`: releases the companion and shuts the device down only if this
  session booted it.
- `runtime_inspect`: returns the accessibility tree (from idb `describe-all`)
  as nested elements, each with a `ref` (`s1e1`, `s1e2`, ... — the snapshot revision is part of the ref), `type`, `role`,
  `label`, `value`, `identifier`, `frame` (points), `enabled` and `visible`,
  plus a `snapshot_token`, a `generation` counter and the `screen`: size in
  points, `scale`, pixel size and `orientation`. Refs are valid until the next
  inspect or input call, and are rejected with `stale_ref` once the screen's
  structure has changed or the worker restarted. At most 400 elements are
  returned (`truncated: true` beyond that). `runtime_wait` works through the
  same call: `text` (visible label/value/identifier), `after_generation`
  (a structurally changed screen) and `quiet_ms` (no structural change for that
  long), bounded by `timeout_ms`; the result carries `wait.satisfied`.
- `runtime_input` (needs an active input lease, like every provider): events
  - `{"type":"tap","ref":"s1e7"}`, `{"type":"tap","x":120,"y":340}` (points),
    `{"type":"tap","x":240,"y":680,"space":"pixels"}` or
    `{"type":"tap","normalized_x":0.5,"normalized_y":0.9}`; `click` and `touch`
    are aliases. Coordinates outside the screen are clamped (`clamped: true`);
    non-numeric ones are rejected with `invalid_input_event`.
  - `{"type":"long_press","ref":"s1e7","duration":1.5}` (a held zero-length swipe).
  - `{"type":"swipe","from":{"x":200,"y":700},"to":{"x":200,"y":200}}` or
    `{"type":"swipe","direction":"up","distance":300}` (finger direction;
    starts at the screen center unless `start`/`ref`/`x`,`y` is given).
    `scroll` takes the direction the content moves: `scroll down` swipes up.
  - `{"type":"type","text":"hello"}`, optionally with `ref` to tap the field first.
  - `{"type":"button","button":"home"}` (`home`, `lock`, `side_button`, `siri`,
    `apple_pay`), `{"type":"key","key":"return"}` (hardware keyboard: `return`,
    `escape`, `backspace`, `tab`, `space`, arrows) and `{"type":"button","button":"back"}`
    (the left-edge swipe; iOS has no back button). Volume keys work via
    `{"type":"button","button":"volume_up"}`, `volume_down` and `volume_mute`
    (`mute`); unknown events fail with `unsupported_input_event`.
  Operator-owned input (`_runtime_control_owner: "user"`) takes the same path
  under the operator's input lease.
The idle simulator reaper never shuts down a simulator owned by an active
runtime session, however idle the host looks, and holds off entirely while a
session is still choosing its device.

Coverage note: this provider has been exercised only against fakes (a fake relay,
driver and command runner). It has not run against a real simulator, idb or
`xcodebuild`.

## Find settings in Admin

In Admin, search for **Zealot base URL** or **Apple team ID** to open the corresponding iOS plugin setting. Search lists credential fields without their saved values.
