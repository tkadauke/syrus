import { getJson, patchJson, postJson } from "./client"
import type { AdminFilteredPayload } from "./adminSmartFolders"
import type { ProviderAvailability } from "./providerAvailability"

export type GithubRateLimit = {
  remaining: number
  limit: number
  resource: string | null
  reset_at: string | null
  observed_at: string | null
  percent: number | null
}

export type AdminUserRow = {
  id: number
  email_address: string
  name: string | null
  first_name?: string | null
  last_name?: string | null
  profile_bio?: string | null
  profile_location?: string | null
  profile_company?: string | null
  profile_website?: string | null
  display_name: string
  github_handle: string | null
  admin: boolean
  role: string
  scheduling_paused: boolean
  agent_provider: string
  chat_provider: string | null
  codex_auth_mode: string
  has_github_token: boolean
  has_claude_token: boolean
  has_codex_token: boolean
  has_codex_api_key?: boolean
  has_codex_auth_json?: boolean
  has_muse_token?: boolean
  has_api_token: boolean
  agent_max_turns: number
  github_api_blocked: boolean
  github_api_blocked_at: string | null
  github_api_blocked_reason: string | null
  github_rate_limit: GithubRateLimit | null
  provider_availability?: Record<string, ProviderAvailability>
  needs_attention: boolean
  needs_attention_reason?: string | null
  credential_attention?: ProviderCredentialAttention | null
  created_at: string
  updated_at: string
}

export type ProviderCredentialAttention = {
  reason: string
  message: string
  provider: string
  provider_label: string
  observed_at: string | null
  stale_after_seconds: number
  blocked_work_units_count: number
}

export type RecentJob = {
  id: number
  state: string
  kind: string
  repository_id: number | null
  created_at: string
}

export type RecentRun = {
  id: number
  state: string
  trigger_kind: string
  started_at: string | null
  finished_at: string | null
}

export type RecentAdminAction = {
  action: string
  performed_at: string
  params: Record<string, unknown>
}

export type AdminUserDetail = AdminUserRow & {
  action_revision?: string
  sign_in_identities: Array<{ id: number; provider: string; subject: string; email: string | null; name: string | null; groups: string[] }>
  recent_jobs: RecentJob[]
  recent_runs: RecentRun[]
  recent_admin_actions: RecentAdminAction[]
}

export type AdminUsersPayload = AdminFilteredPayload & {
  filters: Record<string, string>
  count: number
  pagination: {
    page: number
    per_page: number
    total: number
    total_pages: number
    has_previous_page: boolean
    has_next_page: boolean
    previous_page: number | null
    next_page: number | null
    first_item: number
    last_item: number
  }
  sort: { column: string; direction: "asc" | "desc" }
  users: AdminUserRow[]
}

export function fetchAdminUsers(search = "") {
  return getJson<AdminUsersPayload>(`/api/v1/app/admin/users${search}`)
}

export function fetchAdminUser(id: string) {
  return getJson<AdminUserDetail>(`/api/v1/app/admin/users/${id}`)
}

export function updateAdminUserRole(id: number, role: string) {
  return patchJson<AdminUserDetail>(`/api/v1/app/admin/users/${id}`, {
    user: { role }
  })
}

export function pauseUserScheduling(id: number) {
  return postJson<AdminUserDetail>(`/api/v1/app/admin/users/${id}/pause_scheduling`)
}

export function unpauseUserScheduling(id: number) {
  return postJson<AdminUserDetail>(`/api/v1/app/admin/users/${id}/unpause_scheduling`)
}
