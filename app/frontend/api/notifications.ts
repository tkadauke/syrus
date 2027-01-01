import { getJson, patchJson, postJson } from "./client"

export type NotificationRecord = {
  id: number
  kind: string
  body: string
  read_at: string | null
  pr_url: string | null
  job_id: number | null
  job_title: string | null
  target_path: string | null
  created_at: string
}

export type NotificationsPagination = {
  page: number
  per_page: number
  total: number
  total_pages: number
}

export type NotificationsPayload = {
  notifications: NotificationRecord[]
  unread_count: number
  pagination?: NotificationsPagination
}

export type NotificationPayload = {
  notification: NotificationRecord
  unread_count: number
}

export type NotificationPreferenceKind =
  | "agent_question_asked"
  | "job_failed"
  | "job_implemented"
  | "pr_comment_addressed"
  | "pr_merged"
  | "epic_completed"
  | "main_inconclusive"
  | "investigation_escalated"
  | "chat_mention"
  | "incident_activity"
  | "monitor_incident_opened"
  | "monitor_teardown_failed"
  | "monitor_investigation_escalated"
  | "approval_request"

export type NotificationPreferences = Record<NotificationPreferenceKind, boolean>

export type NotificationPreferencesPayload = {
  notification_preferences: NotificationPreferences
  ui_panels?: import("../pluginUiSlots").UiSlotPanel[]
  approval_delivery_preferences?: ApprovalDeliveryPreferences
  message?: string
}

export type ApprovalDeliveryPreferences = {
  enabled: boolean
  batch_minutes: number
  quiet_hours_enabled: boolean
  quiet_hours_start: string
  quiet_hours_end: string
  time_zone: string
}

export function fetchNotifications(options: { page?: number; unread?: boolean; pagination?: boolean } = {}) {
  const params = new URLSearchParams()

  if (options.page && options.page > 1) params.set("page", String(options.page))
  if (options.unread) params.set("unread", "true")
  if (options.pagination === false) params.set("pagination", "false")

  const search = params.toString()
  return getJson<NotificationsPayload>(`/api/v1/app/notifications${search ? `?${search}` : ""}`)
}

export function markAllNotificationsRead() {
  return postJson<{ unread_count: number }>("/api/v1/app/notifications/mark_all_read")
}

export function markNotificationRead(id: string | number) {
  return patchJson<NotificationPayload>(`/api/v1/app/notifications/${id}/mark_read`)
}

export function fetchNotificationPreferences() {
  return getJson<NotificationPreferencesPayload>("/api/v1/app/notification_preferences")
}

export function updateNotificationPreferences(preferences: Partial<NotificationPreferences>) {
  return patchJson<NotificationPreferencesPayload>("/api/v1/app/notification_preferences", {
    notification_preferences: preferences
  })
}

export function updateApprovalDeliveryPreferences(preferences: Partial<ApprovalDeliveryPreferences>) {
  return patchJson<NotificationPreferencesPayload>("/api/v1/app/notification_preferences", {
    approval_delivery_preferences: preferences
  })
}
