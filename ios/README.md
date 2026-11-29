# Syrus for iOS

Native iOS shell for Syrus: a SwiftUI app that lets an operator pick a Syrus
server, loads the Syrus web UI in a `WKWebView`, and receives APNs push
notifications. Everything lives under `ios/`.

Job pages also expose an opt-in Live Activity on supported devices. The
ActivityKit extension shows only the Job number, phase, elapsed time, and
outcome. Activity push tokens are treated as linked device identifiers under
the privacy manifest's app-functionality declaration.

Home-screen widgets show bounded running/recent Jobs and unread approvals,
questions, or failures in small and medium layouts. The signed-in web view
refreshes a credential-free App Group snapshot when the app is active; widgets
never make network requests or store authentication material. Each snapshot is
labeled by server, links back to the existing Job route, and visibly ages when
the app cannot refresh it. Before first sign-in (and after sign-out), widgets
show an invitation to open the app instead of placeholder account data.

## Layout

| Path | Purpose |
| --- | --- |
| `project.yml` | XcodeGen spec (source of truth; `Syrus.xcodeproj` is generated and git-ignored) |
| `Syrus/Servers` | `ServerURL` parsing, persisted `ServerStore`, connection screen |
| `Syrus/Web` | `WKWebView` host, `NavigationPolicy`, load/error states |
| `Syrus/Intake` | App Group staging and the origin-scoped composer handoff |
| `SyrusShare` | Share extension UI, input normalization, and local handoff |
| `Syrus/Push` | APNs authorization, token registration with the Syrus API, notification routing |
| `Syrus/Widgets`, `SyrusWidgets` | Authenticated snapshot refresh and WidgetKit extension |
| `SyrusTests` | Unit tests (URL parsing, persistence, navigation policy, push registration) |

## Local setup

Requires Xcode 16+ and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
cd ios
make generate   # create Syrus.xcodeproj
make open       # open in Xcode
make build      # simulator build, unsigned
make test       # unit tests on the simulator (override with SIMULATOR='platform=iOS Simulator,name=iPhone 16')
```

## Simulator and server configuration

On first launch the app shows the connection screen. Enter an address such as
`syrus.example.com` (defaults to `https`) or `localhost:3000` (local hosts
default to `http`; Debug builds prefill `http://localhost:3000`). The server
origin and up to five recent servers are stored in `UserDefaults`. Session
cookies live in the web view's persistent data store.

To skip the screen in development or UI automation, pass a launch argument
(also settable in the Xcode scheme): `-SyrusServerURL http://localhost:3000`.
Once the web app loads, use the navigation drawer's account menu → **App
settings** to reload, manage notifications, open diagnostics, see the exact
selected origin, or switch servers. The native **⋯** menu provides the same
recovery actions while the app is loading or cannot connect. Changing servers
unregisters the device's push token from the old
server, clears that server's web data, reconnects, and safely repeats push
registration after sign-in.

Navigation: same-origin pages stay in the app; tapped cross-origin links open
in Safari; cross-origin redirects (e.g. sign-in via GitHub) stay in-app. The
Info.plist allows plain HTTP for web content only; native code makes no
network requests itself.

## Native intake and Share extension

The main app and the bundled Share extension share `group.app.syrus.ios`.
From another app's share sheet, **Syrus** accepts selected text, HTTP(S) URLs,
screenshots and images, documents, and log/source files allowed by the same
`config/chat_attachment_policy.json` used by Rails and the browser. Staging is
limited to 10 selected items, 5 MB per item, and 20 MB total; items expire after
24 hours. The extension lets the operator choose a configured server and,
optionally, a recently visited chat.

Open `syrus://intake?server=<origin>&path=/chats/<id>` after staging, or omit
`path` to select/create a chat in the app. The main app accepts only configured
server origins, switches through its normal isolated server-change path, and
offers only items bound to the selected origin once a composer is open. Files
upload through the existing authenticated chat attachment API; the native
bridge never exposes cookies. Items remain staged across interrupted uploads
and are removed only after the web composer acknowledges a successful import.

Only server origins, recent chat paths, and display titles are copied into the
App Group configuration. Cookies and other credentials remain in WebKit's main-
app data store. The extension performs no network requests or uploads; it
copies accepted inputs into the bounded App Group and immediately opens the
main app. Canceling before **Continue** writes nothing.

### Physical-device screencast acceptance

ReplayKit screen capture is device-only. On an iPhone or iPad, open a chat,
choose **Add attachment → Record this iPhone or iPad**, and verify both
microphone choices. Confirm the red iOS recording indicator remains visible,
then stop, preview, and trim the movie. Choosing **Use** must create the normal
walkthrough draft with its duration and size checks; sending it must show the
existing upload progress and analysis states. Retry once with networking
disabled, then reconnect and retry. Also verify an interrupted recording and a
nearly-full device report an error, and that Discard, editor cancellation, and
a successful upload remove the temporary recording.

## Universal links

The shell accepts HTTPS universal links for Jobs, chats, Epics, Workflows,
repositories, the approval inbox, and notifications. Unsupported routes and
non-HTTPS URLs keep ordinary Safari behavior. The router removes query
parameters that are not explicitly supported by the destination and rejects
credentials and fragments. A link for the selected server opens immediately;
a known different server requires confirmation, and an unknown server must be
added explicitly with a fresh web session.

Universal links require matching configuration on both sides:

1. Add the Associated Domains capability to the Apple App ID and provisioning
   profile. Set `SYRUS_IOS_ASSOCIATED_DOMAIN` to `applinks:host.example.com`,
   or to a wildcard such as `applinks:*.syrus.example.com` when an installation
   uses multiple server subdomains. Put it in `Config/Local.xcconfig` for local
   device builds or export it for `make archive`.
2. On every linked Syrus server, set `SYRUS_IOS_ASSOCIATED_APP_IDS` to a
   comma-separated list of `TEAMID.bundle.identifier` values, then restart the
   web process. Syrus serves those identifiers at
   `/.well-known/apple-app-site-association`; until configured, that endpoint
   returns 404 instead of claiming links for an unknown application.
3. Serve the Syrus origin directly over trusted HTTPS. Apple must be able to
   fetch the association file without authentication or redirects. Reinstall
   the signed app after changing its Associated Domains entitlement.

For unrelated domains that cannot share a wildcard, add another string to the
`com.apple.developer.associated-domains` array in both entitlement files and
ensure the provisioning profile permits every entry.

## Siri Shortcuts and App Intents

Syrus donates read-only App Shortcuts for opening approvals, running Jobs,
repository health, a canonical `JOB-<id>`, and a new chat. Each shortcut opens
an HTTPS universal link through the same allowlisted router as links from Mail
or Safari. Shortcuts never approve, retry, cancel, or otherwise mutate work in
the background; authentication remains in the server's web session.

The currently selected server is the default. A shortcut may name another
recent server, which is especially important when two servers contain the same
Job ID. An unconfigured app explains that a server must be added first, and
plain-HTTP development servers are intentionally unavailable to system
shortcuts because they cannot provide universal links.

No Siri transcript, shortcut invocation, Job ID, or server choice is collected
by the app. Server configuration continues to use `UserDefaults` as declared in
`PrivacyInfo.xcprivacy`; invoking a shortcut adds no new data collection.

App Intents metadata is generated during normal Debug and Release builds. Test
the donated phrases on a signed physical-device build because Siri and the
Shortcuts app do not expose their full integration in the unit-test runner.

## Native search and Spotlight privacy

**App settings → Search** accepts canonical Job, Epic, Workflow, and Chat
identifiers, pull request numbers, repository names, and free text. Exact
identifiers open their authenticated web page; pull requests and other terms
open the existing authenticated `/search` surface. Every result is passed
through the universal-link allowlist, including the normal confirmation before
switching servers.

The app keeps at most 50 recently visited items for 14 days in `UserDefaults`
and Core Spotlight. Each item contains only:

- the server origin;
- entity kind and canonical identifier;
- allowlisted entity path;
- last-visited and expiration dates; and
- a display name. Jobs and Epics use their canonical identifier, Workflows and
  Chats use their type and numeric ID, and only Repositories may use the web
  page's display name.

The index never stores prompts, Chat titles or message bodies, Job or Epic
titles, diffs, search queries, secrets, credentials, attachment names, or
attachment content. Selecting a Spotlight item opens its stored HTTPS URL
through the same multi-server router. A stale item for a removed server is
ignored instead of offering to add that server again. Items for a server are
deleted on logout and when that server is removed; all entries are confined to
the app's Spotlight domain so they can be cleared without affecting other
apps.

## Push notifications

Flow: the app asks for notification permission (**App settings** → *Enable notifications*),
registers with APNs, and hands the hex device token to Syrus **through the
signed-in web view** (it reuses the session cookie and CSRF token, so the app
stores no credentials):

- `POST /api/v1/app/mobile_devices` — `token`, `bundle_id`, `apns_environment`
  (`sandbox` for Debug, `production` for Release), `device_name`, `app_version`,
  `os_version`, and the opaque `server_identifier` used to bind actions to the
  selected server.
  Tokens are tied to the user and session; signing out deletes them, and a
  token re-registered by another user moves to that user.
- `DELETE /api/v1/app/mobile_devices/unregister` — `token`.

Whenever Syrus creates an in-app `Notification` for a user with registered
devices, `MobilePushDeliveryJob` sends it via APNs (token auth, HTTP/2) with
the unread count as badge and `syrus.target_path` for deep linking on tap.
Current builds additionally accept a versioned, server-bound allowlist of
notification actions. Open Job and View PR navigate directly; approve and
retry only open the authenticated Job page for confirmation and never mutate
from the notification handler. Older builds ignore these extra fields, while
older registrations continue receiving the legacy deep-link-only payload until
the app registers again.
Devices APNs reports as invalid (`410`, `BadDeviceToken`, `Unregistered`) are disabled.

### Prerequisites (cannot be exercised in CI or on the simulator)

1. Apple Developer Program membership, an App ID with the **Push
   Notifications** and **App Groups** capabilities for the bundle id
   (`app.syrus.ios` by default), a second App ID for the Share extension
   (`app.syrus.ios.share`), and the `group.app.syrus.ios` App Group assigned to
   both identifiers.
2. An APNs auth key (`.p8`) from *Certificates, Identifiers & Profiles → Keys*.
3. Configure the Syrus server environment:
   `SYRUS_APNS_TEAM_ID`, `SYRUS_APNS_KEY_ID`, and either `SYRUS_APNS_AUTH_KEY`
   (PEM, `\n` escapes allowed) or `SYRUS_APNS_AUTH_KEY_PATH`; optionally
   `SYRUS_APNS_TOPIC`. Without these, delivery is skipped silently.
4. A physical device: the simulator never receives a real APNs token. Debug
   builds use the sandbox endpoint; Release/TestFlight builds use production.

Covered locally: Swift unit tests for registration logic and routing, and Rails
specs for the device API, APNs client (fake transport) and delivery job.
Not covered: real delivery to Apple.

## Signing and TestFlight

No signing material is committed. The bundle id defaults to `app.syrus.ios`;
the team, bundle-id override, and API key come from your environment.

- `Config/Shared.xcconfig` holds defaults; copy `Config/Local.xcconfig.example`
  to the git-ignored `Config/Local.xcconfig` to set `DEVELOPMENT_TEAM` for
  Xcode device builds.
- Debug uses `Syrus.Debug.entitlements` (`aps-environment: development`);
  Release uses `Syrus.Release.entitlements` (`production`). The embedded
  `<base bundle id>.share` target uses `SyrusShare.entitlements`. The app,
  share extension, and widget extension use their shared App Group, which must
  be enabled for each identifier in the provisioning portal. Automatic signing
  must provision every target. Simulator builds/tests stay unsigned (`make test`).
- `PrivacyInfo.xcprivacy` declares no tracking, the push token and staged user
  content as app-functionality data, and `UserDefaults` access (reason `CA92.1`);
  `ITSAppUsesNonExemptEncryption` is `false`. Review these before submitting if
  you add SDKs or data collection.
- The 1024px `AppIcon.png` is required by App Store Connect and must have no
  alpha channel; the launch screen uses the `LaunchBackground` color set.

Create an App Store Connect API key (.p8) with App Manager access, then:

```sh
export SYRUS_IOS_TEAM_ID=ABCDE12345
export SYRUS_IOS_ASSOCIATED_DOMAIN='applinks:*.syrus.example.com'
export ASC_KEY_PATH=$HOME/.appstoreconnect/AuthKey_XXXX.p8
export ASC_KEY_ID=XXXXXXXXXX
export ASC_ISSUER_ID=00000000-0000-0000-0000-000000000000
# optional: SYRUS_IOS_BUNDLE_ID, SYRUS_IOS_BUILD_NUMBER (default: git commit count)
make archive   # build/release/Syrus.xcarchive (Release, generic iOS device)
make export    # signed .ipa in build/release/export (from ExportOptions.plist.template)
make upload    # export with destination=upload: sends the build to TestFlight
```

Without the ASC variables, `archive`/`export` use the signing identities and
profiles in your login keychain/Xcode account. Each upload needs a unique
build number (see *Versioning*). `make upload` requires the app record to exist in App Store Connect.

## Versioning

`MARKETING_VERSION` lives only in `project.yml`; bump it there for a new
user-visible release. The build number (`CFBundleVersion`) is derived by
`scripts/version.sh build`: `SYRUS_IOS_BUILD_NUMBER` if set, otherwise the
commit count of `HEAD`, so every checkout of the same commit yields the same
number and numbers rise along `main`. Shallow clones are rejected; use full
history. `scripts/version.sh full` prints `0.1.0 (123)`.

## CI and release automation

- **iOS CI** (`.github/workflows/ios-ci.yml`) runs on PRs and `main` pushes
  touching `ios/**`: macOS runner, `xcodegen generate`, simulator build and
  unit tests (`make test`), unsigned. The test log is kept as an artifact for
  14 days. Syrus also runs the `xcode-test` grader on macOS workers.
- **iOS Release** (`.github/workflows/ios-release.yml`) is
  `workflow_dispatch` only. Choose `archive`, `export`, or `upload`, and
  optionally a build number. It runs in the `ios-release` GitHub environment
  (add required reviewers there). Configure secrets `SYRUS_IOS_TEAM_ID`,
  `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8` (the .p8 contents) and optional
  variable `SYRUS_IOS_BUNDLE_ID`. The key is written to a temp file, deleted
  afterwards, and never printed. Logs plus `metadata.txt` (version, build,
  commit) are kept 30 days; the archive/ipa 14 days.

### Failure recovery

- Build fails before upload: fix and re-run; nothing was published.
- Upload rejected for a duplicate build number: re-run with a higher
  `build_number`.
- Signing/provisioning errors: read `build/release/logs/*.log` from the
  artifact; usually the App ID lacks Push Notifications or the key lacks
  App Manager access.
- Local fallback: the same `make archive|export|upload` with the environment
  variables above.

### Rollback

A build uploaded to TestFlight cannot be deleted by this pipeline. To roll
back, expire the bad build in App Store Connect and have testers reinstall the
previous build, or re-release the last good commit with a new, higher build
number (build numbers must never be reused). Server-side push changes are
independent of the app build.

## Diagnostics and physical-device acceptance

**App settings → Diagnostics** shows each push-setup step with a pass/warn/fail marker:
selected server, session state, notification permission, APNs token (last six
characters only), APNs environment and bundle id, token sync outcome, what the
server has registered for you (including "APNs not configured", "device
disabled: …" and sandbox/production mismatch), app version/build, and the last
push and deep-link events. No secret or full token is ever displayed. **Send test
notification** calls `POST /api/v1/app/mobile_devices/test_notification`, which
pushes only to your own registered device(s) and deep-links to `/notifications`.

Run this checklist on a physical device once for the **sandbox** (Xcode Debug
build) and once for **production** (TestFlight/Release build). The simulator
cannot do it.

1. Install the build; connect to the server and sign in.
2. **App settings** → *Enable notifications* and allow. Open **App settings** → *Diagnostics*, tap *Refresh*.
3. Every row is green: Session *Signed in*, Permission *Authorized*, APNs token
   present, Token sync *Registered with server*, Server push status *Registered
   (sandbox|production)* matching the build. If a row is red, it names the failing
   step (permission denied, no token → check the Push Notifications capability
   and signing; *APNs is not configured* → server `SYRUS_APNS_*`; environment
   mismatch → wrong build type for the key's environment).
4. Tap *Send test notification*; expect “Sent”. A *token rejected* message means
   APNs refused the token (BadDeviceToken/DeviceTokenNotForTopic → environment or
   bundle id mismatch).
5. With the app **in the foreground**, the banner appears; *Last push* shows
   `test (foreground)`.
6. Send again, background the app, tap the notification: the app opens the
   Notifications page; *Last push* shows `test (tapped)` and *Last deep link*
   shows `opened /notifications`. Repeat from a force-quit state.
7. Sign out in the web UI (or change origins in *Server settings*): Diagnostics/the server no
   longer lists the device, and a test push sends nothing to it.
8. Switch to a second server, sign in, and confirm the device registers there and
   not on the first.


## Shell failure states

The web shell attributes every load failure to a source so testers can tell
where to look (`Syrus/Web/WebFailure.swift`):

| Source | Examples | Recovery |
| --- | --- | --- |
| Network problem | offline, timeout, DNS/host unreachable | auto-retries when connectivity returns or the app foregrounds; **Retry** |
| Server problem | Untrusted certificate, TLS failure, dropped connection | **Retry** (hidden for certificate errors), **Open Settings** |
| App problem | web content process killed repeatedly | **Retry** |

Reachable HTTP responses, including error and sign-in pages, remain in the web
application. Other shell behaviors: a banner shows while offline with a page
loaded; attachments and non-renderable responses download and open the share sheet;
pull-to-refresh keeps its spinner until the reload finishes; the keyboard
shrinks the web view; errors are announced to VoiceOver and the error screen
scales with Dynamic Type.
