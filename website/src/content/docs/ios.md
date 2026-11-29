---
title: iOS App
description: Build, sign, and ship the Syrus iOS shell to TestFlight with signing material supplied from your own environment.
---

# iOS App

The Syrus iOS app is a native shell that loads your Syrus instance in a web
view and receives push notifications. The project lives under `ios/` in the
Syrus repository and is generated from `ios/project.yml` with XcodeGen.

## Simulator builds

Simulator builds and tests are unsigned and need no Apple account:

```sh
cd ios
make generate
make test
```

## Signing and TestFlight

No signing material is committed to the repository. The bundle identifier
defaults to `app.syrus.ios`; your Apple team, an optional bundle-id override,
and an App Store Connect API key come from your own environment.

1. Create an App ID with the Push Notifications capability and an App Store
   Connect API key (App Manager access). Create the app record in App Store
   Connect.
2. Export your settings:

   ```sh
   export SYRUS_IOS_TEAM_ID=ABCDE12345
   export ASC_KEY_PATH=$HOME/.appstoreconnect/AuthKey_XXXX.p8
   export ASC_KEY_ID=XXXXXXXXXX
   export ASC_ISSUER_ID=00000000-0000-0000-0000-000000000000
   # optional: SYRUS_IOS_BUNDLE_ID, SYRUS_IOS_BUILD_NUMBER
   ```

3. Run `make archive` to produce a signed Release archive, `make export` for
   an `.ipa`, or `make upload` to send the build to TestFlight.

Debug builds use the APNs sandbox environment and Release builds use
production. The app bundles a privacy manifest declaring no tracking. For
configuring the server side of push delivery (APNs key and team), see
`ios/README.md` in the repository.

The native **Server settings** screen shows the exact origin currently in use
and lets you select or enter another Syrus server. Switching origins removes
the old server's local web session and push registration, reconnects the web
view, and repeats registration after you sign in. Credentials and all other
Syrus settings remain in the web application.

## Universal links and server routing

Signed builds can open HTTPS links to Jobs, chats, Epics, Workflows,
repositories, approvals, and notifications in the existing web view. Links to
the selected server open directly. The app asks before switching to another
known server, and offers to add an unknown server with a fresh web session.
Unsupported paths continue in Safari, and the app strips query parameters that
are not allowlisted for the destination.

Configure both halves before distributing the build:

- Enable Associated Domains for the App ID and profile. Set the build setting
  `SYRUS_IOS_ASSOCIATED_DOMAIN` to `applinks:your.syrus.example` or a wildcard
  such as `applinks:*.syrus.example` for several server subdomains.
- Set `SYRUS_IOS_ASSOCIATED_APP_IDS` on each Syrus web server to the signed
  application's `TEAMID.bundle.identifier` (comma-separate multiple apps).
  The server then publishes `/.well-known/apple-app-site-association` without
  authentication. It returns 404 while no app identifier is configured.
- Use a publicly reachable, trusted HTTPS origin for Apple's association-file
  fetch, and reinstall the app after entitlement changes.

If linked servers use unrelated domains, add each `applinks:` entry to the
Debug and Release entitlement arrays before signing.

## Versioning and release automation

The marketing version is set in `ios/project.yml`; the build number defaults
to the commit count of the checked-out ref (override with
`SYRUS_IOS_BUILD_NUMBER`), so the same commit always produces the same number.
Pull requests that touch `ios/` run an unsigned simulator build and test job on
macOS. Authorized operators can trigger the **iOS Release** GitHub Actions
workflow to archive, export, or upload to TestFlight, with signing credentials
supplied as repository secrets. Build logs are retained as artifacts; secrets
are never printed. To roll back, expire the build in App Store Connect and
re-release the last good commit with a higher build number.

## When something goes wrong

The shell tells you whether a problem belongs to the network, the server, your
session, or the app itself, and offers a matching recovery action:

| Source | Examples | Recovery |
| --- | --- | --- |
| Network problem | offline, timeout, DNS or host unreachable | Retries automatically when connectivity returns or the app returns to the foreground; **Retry** |
| Server problem | untrusted certificate, TLS failure, dropped connection | **Retry** (not offered for certificate errors) and **Open Settings** |
| App problem | the web content process was killed repeatedly | **Retry** |

Reachable HTTP error and sign-in pages remain in the web application. While
offline with a page already loaded, a banner is shown instead of replacing the
page. Attachments and other non-renderable responses are
downloaded and opened in the share sheet. Pull-to-refresh keeps its spinner
until the reload finishes, and the web view resizes when the keyboard appears.
Errors are announced to VoiceOver, and the error screen scales with Dynamic
Type.
