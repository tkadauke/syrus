import type { NotificationPreferenceKind } from "../api/notifications"

export const notificationPreferenceKinds: Array<{ kind: NotificationPreferenceKind; labelKey: string }> = [
  { kind: "agent_question_asked", labelKey: "notifications.pref_agent_question_asked" },
  { kind: "chat_mention", labelKey: "notifications.pref_chat_mention" },
  { kind: "job_failed", labelKey: "notifications.pref_job_failed" },
  { kind: "job_implemented", labelKey: "notifications.pref_job_implemented" },
  { kind: "pr_comment_addressed", labelKey: "notifications.pref_pr_comment_addressed" },
  { kind: "pr_merged", labelKey: "notifications.pref_pr_merged" },
  { kind: "epic_completed", labelKey: "notifications.pref_epic_completed" },
  { kind: "main_inconclusive", labelKey: "notifications.pref_main_inconclusive" },
  { kind: "incident_activity", labelKey: "common:native_notifications.incident_activity" },
  { kind: "monitor_incident_opened", labelKey: "common:native_notifications.monitor_incident_opened" },
  { kind: "monitor_teardown_failed", labelKey: "common:native_notifications.monitor_teardown_failed" },
  { kind: "monitor_investigation_escalated", labelKey: "common:native_notifications.monitor_investigation_escalated" },
  { kind: "investigation_escalated", labelKey: "notifications.pref_investigation_escalated" }
]

export const modes = ["light", "dark"] as const

export const tokenGroups: Array<{ labelKey: string; keys: string[] }> = [
  { labelKey: "surfaces_text_borders", keys: ["surface", "surface-raised", "border", "text-primary", "text-secondary"] },
  { labelKey: "brand", keys: ["brand", "brand-emphasis", "on-brand"] },
  { labelKey: "status", keys: ["success", "warning", "danger", "info", "neutral"] }
]

export const tokenKeys = tokenGroups.flatMap((group) => group.keys)

export const advancedViews = ["matrix", "resources", "rules", "leases", "history", "ai_approval"] as const
