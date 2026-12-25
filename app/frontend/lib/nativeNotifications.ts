// Dispatches native OS notifications from the shared frontend via the
// standard Web Notification API. The underlying Notification call works
// unmodified in both a plain browser tab and Electron's webAppWindow
// (Chromium's renderer supports the standard Notification API, so no
// Electron-specific branching is needed for the dispatch itself). Mirrors
// desktop/electron/nativeNotifications.ts's kind->label and click-URL
// conventions conceptually, but that file is Electron-main-only code and
// must not be imported into this bundle.
import { notificationsBridge } from "./desktopShell"
import { routePrefix, withRoutePrefix } from "./routing"
import i18n from "../i18n"

export type NativeNotificationPayload = {
  kind: string
  body: string
  jobId: number | string | null
  prUrl: string | null
  targetPath?: string | null
  notificationId: number | null
}

// Stable dedupe tag so multiple live tabs/windows collapse into one OS
// notification instead of each showing their own copy of the same event.
// null when the event carries no persisted notification id -- callers fall
// back to the browser's default (untagged, always-shown) behavior.
export function nativeNotificationTag(notificationId: number | null) {
  return notificationId == null ? null : `syrus-notification-${notificationId}`
}

const KIND_LABEL_KEYS: Record<string, string> = {
  ci_failed: "ci_failed",
  ci_failure: "ci_failed",
  job_failed: "job_failed",
  job_finished: "job_finished",
  job_succeeded: "job_succeeded",
  job_implemented: "job_implemented",
  job_needs_attention: "job_needs_attention",
  epic_completed: "epic_completed",
  pr_closed: "pr_closed",
  pr_comment_addressed: "pr_comment_addressed",
  pr_failed: "pr_failed",
  pr_merged: "pr_merged",
  pr_opened: "pr_ready",
  pr_ready: "pr_ready",
  pr_ready_for_review: "pr_ready",
  pull_request_closed: "pr_closed",
  pull_request_failed: "pr_failed",
  pull_request_merged: "pr_merged",
  pull_request_opened: "pr_ready",
  pull_request_ready_for_review: "pr_ready",
  main_broken: "main_broken",
  main_inconclusive: "main_inconclusive",
  main_recovered: "main_recovered",
  upstream_pr_closed: "upstream_pr_closed",
  external_pr_feedback: "external_pr_feedback",
  investigation_escalated: "investigation_escalated",
  agent_question_asked: "agent_question_asked",
  monitor_incident_opened: "monitor_incident_opened",
  monitor_teardown_failed: "monitor_teardown_failed",
  monitor_investigation_escalated: "monitor_investigation_escalated",
  monitor_rollback_accepted: "monitor_rollback_accepted"
}

export function nativeNotificationTitle(kind: string) {
  const normalized = kind.trim().toLowerCase()
  const labelKey = KIND_LABEL_KEYS[normalized]
  if (labelKey) return i18n.t(`common:native_notifications.${labelKey}`)

  const words = normalized.split(/[_\-. ]+/).filter(Boolean)
  if (words.length === 0) return i18n.t("common:native_notifications.generic")

  const firstWord = words[0] === "pr" ? "PR" : words[0][0].toUpperCase() + words[0].slice(1)
  return [firstWord, ...words.slice(1)].join(" ")
}

// Mirrors desktop/electron/nativeNotifications.ts's httpUrlValue: only
// http(s) URLs are trusted as a notification's click target. `pr_url` is
// always server-constructed today, but this keeps parity with the Electron
// original as defense in depth rather than relying on that invariant.
export function httpNotificationUrl(value: unknown) {
  if (typeof value !== "string") return null

  const trimmed = value.trim()
  if (!trimmed) return null

  let url: URL
  try {
    url = new URL(trimmed)
  } catch {
    return null
  }

  return ["http:", "https:"].includes(url.protocol) ? url.toString() : null
}

export function nativeNotificationClickUrl(payload: Pick<NativeNotificationPayload, "jobId" | "prUrl" | "targetPath">) {
  if (payload.prUrl) return httpNotificationUrl(payload.prUrl)
  if (payload.targetPath?.startsWith("/") && !payload.targetPath.startsWith("//")) {
    return withRoutePrefix(payload.targetPath, routePrefix(window.location.pathname))
  }
  if (payload.jobId == null) return null

  const prefix = routePrefix(window.location.pathname)
  return withRoutePrefix(`/jobs/${encodeURIComponent(String(payload.jobId))}`, prefix)
}

export function isNativeNotificationSupported() {
  return typeof window !== "undefined" && typeof window.Notification !== "undefined"
}

// Lazy permission request -- only ever called from an explicit user
// interaction (bell click, settings toggle), never on page load. Resolves
// immediately with the existing permission if it isn't still "default" so
// callers can invoke this unconditionally without re-prompting. Requested
// the same way inside the desktop shell as in a plain browser tab: the
// shell's webAppWindow is a normal Chromium renderer and Electron's main
// process now only dispatches its own native notification as a fallback
// when this path isn't live (see dispatchNativeNotification below), so
// there's no longer a reason to withhold the prompt there.
export function requestNativeNotificationPermission() {
  if (!isNativeNotificationSupported()) return Promise.resolve<NotificationPermission>("denied")
  if (window.Notification.permission !== "default") {
    syncDesktopShellNotificationLiveness()
    return Promise.resolve(window.Notification.permission)
  }

  return window.Notification.requestPermission().then((permission) => {
    syncDesktopShellNotificationLiveness()
    return permission
  })
}

export function dispatchNativeNotification(payload: NativeNotificationPayload) {
  if (!isNativeNotificationSupported()) return false
  if (window.Notification.permission !== "granted") return false

  const tag = nativeNotificationTag(payload.notificationId)
  const options: NotificationOptions = tag ? { body: payload.body, tag } : { body: payload.body }

  let notification: Notification
  try {
    notification = new window.Notification(nativeNotificationTitle(payload.kind), options)
  } catch {
    return false
  }

  const clickUrl = nativeNotificationClickUrl(payload)
  if (clickUrl) {
    notification.onclick = () => {
      window.focus()
      window.location.href = clickUrl
      notification.close()
    }
  }

  return true
}

// Whether this tab/window is currently subscribed to AppUserChannel — the
// only other input (besides Notification.permission) to whether this path
// is actually live and dispatching. Set by useAppEvents.ts as the
// ActionCable subscription connects/disconnects; starts false so a
// desktop-shell window that hasn't subscribed yet doesn't falsely claim to
// be handling notifications before it can.
let cableSubscribed = false

// Tells the desktop shell's Electron main process whether THIS renderer is
// currently able to show a native notification for an AppUserChannel event
// (subscribed + permission granted), so main can skip its own independent
// dispatch for the same event when this path already covers it. A no-op in
// a plain browser tab (no bridge) or on older shells. Deliberately
// conservative: only ever reports "live" when both conditions hold, so an
// unresolved state (e.g. permission still "default") falls back to main
// still dispatching -- an occasional duplicate beats a dropped notification.
function syncDesktopShellNotificationLiveness() {
  const bridge = notificationsBridge()
  if (!bridge) return

  bridge.reportLive(cableSubscribed && isNativeNotificationSupported() && window.Notification.permission === "granted")
}

// Called by useAppEvents.ts on every AppUserChannel connect/disconnect.
export function setNativeNotificationCableSubscribed(subscribed: boolean) {
  cableSubscribed = subscribed
  syncDesktopShellNotificationLiveness()
}
