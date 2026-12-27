import { getJson } from "@app/api/client"

export type InvariantSeverity = "critical" | "warning"
export type SightingFreshness = "happening_now" | "historical"
export type SightingRepair = "repaired" | "repair_failed" | "repair_skipped" | "unknown"

export type InvariantCatalogEntry = {
  key: string
  title: string
  window_seconds: number | null
}

export type InvariantSighting = {
  freshness: SightingFreshness
  last_seen_at: string | null
  age_seconds: number | null
  count: number | null
  clears_at: string | null
  repair: SightingRepair
}

export type ReconcilerSampleEvent = {
  id: number
  occurred_at: string | null
  event_type: string
  severity: string
  source: string
  issue_kind: string | null
  repair_action: string | null
  repair_status: string | null
  message: string
  job_id: number | null
  workflow_id: number | null
  step_id: number | null
  run_id: number | null
  work_unit_ids: number[]
  affected_ids: Record<string, unknown>
}

export type InvariantViolationRow = {
  id: number
  invariant: string
  title: string
  fingerprint: string
  severity: InvariantSeverity
  subject_type: string
  subject_id: number | string | null
  message: string
  since: string | null
  first_detected_at: string
  last_detected_at: string
  resolved_at: string | null
  detection_count: number
  affected_ids: Record<string, number[]>
  details: Record<string, unknown>
  window_seconds: number | null
  sighting: InvariantSighting | null
  sample_events: ReconcilerSampleEvent[]
}

export type AdminInvariantsPayload = {
  generated_at: string
  live_sighting_seconds: number
  invariants: InvariantCatalogEntry[]
  open: InvariantViolationRow[]
  resolved: InvariantViolationRow[]
}

export function fetchAdminInvariants() {
  return getJson<AdminInvariantsPayload>("/api/v1/app/admin/invariant_violations")
}
