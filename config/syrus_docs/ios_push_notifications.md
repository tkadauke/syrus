# iOS push notifications (APNs)

The first-party iOS app registers its APNs device token with Syrus via
`POST /api/v1/app/mobile_devices` (and removes it with `DELETE`). Tokens are
associated with the signed-in user and session; signing out or revoking the
session disables the device. Delivery runs in a background job and uses
token-based (`.p8`) APNs authentication over HTTP/2. Devices that APNs reports
as invalid (`410`, `BadDeviceToken`, `Unregistered`) are disabled automatically.

## Operator settings

Set these environment variables on web and worker processes. No secret is
stored in the database. A process restart is needed after changing them.

| Variable | Purpose |
| --- | --- |
| `SYRUS_APNS_TEAM_ID` | Apple Developer Team ID (required) |
| `SYRUS_APNS_KEY_ID` | Key ID of the APNs auth key (required) |
| `SYRUS_APNS_AUTH_KEY` | PEM contents of the `.p8` key; `\n` escapes allowed |
| `SYRUS_APNS_AUTH_KEY_PATH` | Path to the `.p8` file, used when `SYRUS_APNS_AUTH_KEY` is unset |
| `SYRUS_APNS_TOPIC` | Default bundle id (`apns-topic`) for devices that do not report one (optional) |

Team ID, key ID, and one of the key variables are required. When they are
missing, push delivery is skipped silently; device registration still works.
Debug builds register against the APNs sandbox, release builds against production.

## Live Activities

On supported iPhones, an operator can explicitly select **Follow on Lock
Screen** from a Job page inside the iOS app. The app starts an ActivityKit
activity and registers its rotating activity push token through the signed-in
web session. Syrus authorizes Job visibility and device ownership, permits at
most three active activities per user, and expires each registration after
eight hours. Switching servers ends the old server's activities.

Live Activity payloads contain only the Job number, a coarse phase, start time,
terminal or blocked outcome, and the existing `/jobs/:id` deep link. They never
contain a Job title, prompt, repository name, or other source content. Devices
without ActivityKit support simply do not show the opt-in control.

## Home-screen widgets

Small and medium widgets expose concise running/recent Job and attention-needed
views. `GET /api/v1/app/widget_snapshot` returns at most four items per section,
limited by the current user's Job visibility and unread notifications. The iOS
app calls this endpoint through its authenticated web view and writes only Job
IDs, short titles, states, routes, timestamps, notification kinds, and a server
label to its App Group. The WidgetKit extension never receives credentials and
does not make network requests.

Snapshots are retained separately for up to five servers. Widget links return
to the existing `/jobs/:id` route in the selected app session. Data older than
one hour is marked stale; a missing or unauthenticated snapshot renders a safe
open-and-sign-in state. Signed device builds require the App Group capability
on both the app and widget extension identifiers.

## Notification actions

Current iOS builds support a versioned, allowlisted action contract. Syrus
computes the available actions at delivery time using the same Job visibility,
write access, approval, and retry eligibility rules as the web UI. Navigation
actions can open the Job or its pull request. Approval and retry actions never
mutate from the notification: they open the signed-in Job page so the operator
can review and confirm the action.

Action payloads are bound to the server recorded when the device registered.
The app rejects unknown versions, unknown actions, malformed targets, category
mismatches, and actions originating from a different configured server. Older
app versions ignore the extra payload fields and retain the normal notification
tap deep link. Devices registered by older app versions receive the legacy
deep-link-only payload until they register again with a current build.

Alerts use stable thread and collapse identifiers for their Job, chat, or
repository. When the app foregrounds or opens an alert, it sends at most 100
delivered notification IDs to the authenticated server. The server returns the
authoritative unread count and the newest unread alert for each subject; the
app corrects its badge and removes only stale alerts belonging to the selected
server. Up to 100 opened notification IDs are retained per server and marked
read together after connectivity recovers. Offline, signed-out, and
not-yet-loaded web states leave device state untouched and retry after later
page activity. Older servers that acknowledge only one opened alert at a time
are drained without discarding the remaining queued alerts.

## Diagnosing push setup

`GET /api/v1/app/mobile_devices` returns the signed-in user's registered
devices (tokens masked to their last six characters, never the full token),
their APNs environment, any disabled reason, and `apns_configured`.
`POST /api/v1/app/mobile_devices/test_notification` sends a labelled test push
to only that user's active devices (optionally narrowed with `token`) and
reports `delivered`, `token_rejected`, `failed`, or `error` per device. It
answers `503 apns_not_configured` or `422 no_registered_device` when push cannot
work. The test push deep-links to `/notifications` and creates no notification.
The iOS app's navigation-drawer account menu opens **App settings →
Diagnostics**, which uses both. While the web app is loading or unavailable,
the native **⋯ → Diagnostics** recovery path remains available.

