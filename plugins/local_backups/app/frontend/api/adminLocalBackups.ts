import { deleteJson, getJson, postJson } from "@app/api/client"

export type LocalBackup = {
  revision: string
  uuid: string
  reason: string | null
  database_adapter: string | null
  logical_bytes: number
  stored_bytes: number
  blob_count: number
  completed_at: string
  validated_at: string | null
  verification_state: string | null
  source_application_version: string | null
  artifact_checksum: string
  checksum_algorithm: string
  encryption_key_fingerprint: string | null
  pinned: boolean
  state: string
}

export type LocalBackupsPayload = {
  root: { configured: boolean; path?: string; available_bytes?: number; error?: string }
  scan: { discovered: number; invalid: Array<{ path: string; error: string }> }
  backups: LocalBackup[]
}

export function fetchAdminLocalBackups() {
  return getJson<LocalBackupsPayload>("/api/v1/app/admin/local_backups")
}

export const createLocalBackup = (account?: number) =>
  postJson("/api/v1/app/admin/local_backups", account ? { account } : undefined) as Promise<{ queued: boolean }>
function path(id: string, suffix: string, guard?: URLSearchParams) {
  return `/api/v1/app/admin/local_backups/${encodeURIComponent(id)}${suffix}${guard ? "?" + guard : ""}`
}

export const validateLocalBackup = (id: string, guard?: URLSearchParams) => postJson(path(id, "/validate", guard))
export const pinLocalBackup = (id: string, guard?: URLSearchParams) => postJson(path(id, "/pin", guard))
export const unpinLocalBackup = (id: string, guard?: URLSearchParams) => deleteJson(path(id, "/pin", guard))
export const deleteLocalBackup = (id: string, guard?: URLSearchParams) => deleteJson(path(id, "", guard))
export const localBackupDownloadUrl = (id: string, guard?: URLSearchParams) => path(id, "/download", guard)
