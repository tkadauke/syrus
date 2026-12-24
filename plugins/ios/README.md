# ios

`ios` is a Syrus plugin gem for iOS and Swift validation that must run on
native macOS workers. It lives at `plugins/ios/` and contributes typed grader
declarations rather than scheduler special cases.

## What it provides

| Contribution | What it does |
|---|---|
| `ecosystem.detect_prepare` | Detects root `Package.swift`, Xcode workspaces/projects, and Swift source layouts. It contributes `swift package resolve` only for root Swift packages; Xcode dependency resolution remains explicit because it needs the repository's workspace/project and scheme choice. |
| `ecosystem.deploy_types` | Expands `deploy: { type: ios_beta }` (alias `zealot_ios`) into the xcodegen, per-platform archive, and either ad-hoc export plus Zealot upload or TestFlight export-and-upload commands, with macOS placement, a timeout, and credential-store handles from the plugin settings. |
| `ecosystem.grader_types` | Expands `type: xcodebuild` and `type: swiftpm` entries into shell-backed grader steps with macOS/Xcode capability metadata, isolated DerivedData or SwiftPM build paths, timeout defaults, and structured artifact metadata. |

## Typed grader examples

Xcode simulator tests:

```yaml
grade:
  - type: xcodebuild
    workspace: MobileApp.xcworkspace
    scheme: MobileApp
    destination: "platform=iOS Simulator,name=iPhone 16,OS=latest"
    derived_data_path: .syrus/DerivedData/mobile
    result_bundle_path: build/syrus/MobileApp.xcresult
    junit_output: build/syrus/junit/mobile.xml
    timeout_minutes: 45
```

Swift Package Manager tests:

```yaml
prepare:
  - swift package resolve

grade:
  - type: swiftpm
    package_path: Packages/Shared
    build_path: .syrus/DerivedData/shared
    timeout_minutes: 20
```

Both grader types default to:

```yaml
capabilities:
  os: macos
  arch: arm64
  toolchain: xcode
  runtime: ios_simulator
```

Override `capabilities:` only when the target truly runs on a different worker
class, such as a pure Swift package that is intentionally validated on Linux.

## Loading the plugin

The plugin registers itself via a Rails engine `to_prepare` hook once
`gem "ios", path: "plugins/ios"` is bundled.

## Running tests

From the repo root:

```sh
bin/rspec plugins/ios/spec
```

## Simulator runtime driver (Mac workers)

`Ios::Simulator::Driver` (`lib/ios/simulator/driver.rb`) is the single
interface the iOS runtime session provider uses to control a simulator, so the
provider never shells out. `Ios::Simulator::IdbSimctlDriver` implements it:

- **simctl** for device lifecycle, install, launch, terminate and logs.
- **idb** (`idb` client + `idb_companion`) for HID input (tap, swipe, text,
  buttons), the accessibility tree (`idb ui describe-all`), screenshots and
  video (`idb video-stream`, MJPEG or H.264; the runtime provider streams MJPEG
  through `Ios::Simulator::VideoStreamer`, see `docs/syrus_docs/ios.md`).

It works with any app: nothing is added to the app under test. One
`idb_companion` is started per booted device on first use, health-checked
before each use, restarted if unhealthy and stopped on `shutdown`.

All process execution goes through an injectable `CommandRunner` with a
timeout and an output bound. Failures are structured
(`Ios::Simulator::Error` subclasses with a stable `code`): `tool_missing`,
`device_not_booted`, `idb_companion_not_running`, `timeout`,
`output_too_large`, `command_failed`, `invalid_output`, `unsupported`.

The interface is deliberately narrow and tool-agnostic. idb can break when a
new Xcode ships; an XCUITest-runner driver can then be added as another
`Driver` subclass without touching the provider.

**Verification status:** no real simulator, simctl or idb was available. The
driver is covered by recorded `simctl list -j` / `idb ui describe-all`
fixtures, a fake runner, and fake executables. The exact idb flags are
unverified against real tools.

### Mac worker setup

1. Install Xcode and at least one simulator runtime
   (`xcodebuild -downloadPlatform iOS`, then confirm with
   `xcrun simctl list runtimes`).
2. Install idb: `brew tap facebook/fb && brew install idb-companion`, and the
   client with `pipx install fb-idb` (or `pip3 install --user fb-idb`).
3. Make both on the worker's `PATH` (`/opt/homebrew/bin`, `~/.local/bin`) and
   check `idb --version` and `idb_companion --version`.
4. Start the worker; it advertises `toolchain: idb` and
   `toolchain: idb_companion` (plus `runtime: ios_simulator` from core) and
   reports the `idb_version` / `idb_companion_version` diagnostics.

The capability probe is contributed through the generic
`worker_capability_probe` extension point. Core only models the
`os/arch/toolchain/runtime` dimensions, so these are `toolchain` tokens.
