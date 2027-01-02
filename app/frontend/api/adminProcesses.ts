import { getJson, postJson } from "./client"
import type { AdminFilteredPayload } from "./adminSmartFolders"

export type ProcessStateFilter = "running" | "finished" | "all"

export type SpawnedProcessOwner = {
  type: "workflow" | "chat" | "preview"
  label: string
  path: string | null
}

export type SpawnedProcessUser = {
  id: number
  label: string
  email_address: string
  path: string | null
}

export type SpawnedProcessPayload = {
  action_revision?: string
  id: number
  kind: string
  command: string
  workdir: string | null
  hostname: string | null
  pid: number | null
  pgid: number | null
  started_at: string | null
  last_chunk_at: string | null
  finished_at: string | null
  duration_s: number | null
  exit_status: number | null
  outcome: string | null
  wall_timeout_s: number | null
  silent_timeout_s: number | null
  run_id: number | null
  workflow_id: number | null
  chat_session_id: number | null
  workflow_slug: string | null
  workflow_path: string | null
  stale: boolean
  kill_requested_at: string | null
  kill_requested_by_user_id: number | null
  user: SpawnedProcessUser | null
  owner: SpawnedProcessOwner | null
  host_metrics?: Record<string, unknown> | null
}

export type AdminProcessesPayload = AdminFilteredPayload & {
  processes: SpawnedProcessPayload[]
  running_total: number
  total: number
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
}

export function fetchAdminProcesses(search = "") {
  return getJson<AdminProcessesPayload>(`/api/v1/app/admin/processes${search}`)
}

export function fetchAdminProcess(id: string) {
  return getJson<SpawnedProcessPayload>(`/api/v1/app/admin/processes/${id}`)
}

export function killAdminProcess(id: number) {
  return postJson<SpawnedProcessPayload>(`/api/v1/app/admin/processes/${id}/kill`)
}
