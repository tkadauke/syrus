import { getJson, postJson } from "./client"

export type HealthCheck = { name: string; status: "ok" | "warn" | "fail"; detail: string }
export type RuntimeImageHealth = {
  checks: HealthCheck[]
  builds: { requests: Record<string, number>; oldest_queued_seconds: number | null; stale_attempts: number }
  images: Record<string, number>
  retained: { count: number; expiring_soon: number }
  pulls: Record<string, number>
  pull_hit_ratio: number | null
  cache: Array<{ hostname: string; entries: number; bytes: number }>
  scanner: {
    latest_scanned_at: string | null
    scanner_name: string | null
    scanner_version: string | null
    database_version: string | null
    age_seconds: number | null
    running: number
  }
  reconciliation: { failed: number; orphans: number; repaired: number; last_event_at: string | null }
  incompatible_environments: Array<{ image_id: number; digest: string; reasons: string[]; blocked: boolean }>
  revocations: { images: number; events_24h: number; failed_terminations_24h: number }
  cleanup_failures: Array<{ id: number; digest: string; attempts: number; exhausted: boolean; last_error: string | null }>
  recent_audit: Array<{ id: number; event_type: string; outcome: string; digest: string | null; actor: string | null; occurred_at: string }>
}

const path = "/api/v1/app/admin/runtime_images"
export const fetchRuntimeImageHealth = () => getJson<RuntimeImageHealth>(path)
export const reconcileRuntimeImages = () => postJson<void>(`${path}/reconcile`)
export const runtimeImageAuditExportPath = `${path}/audit.csv`
