import { getJson, postJson } from "@app/api/client"
import type { FilterSchemaField } from "@app/components/FilterBar"

export type MonitorState = "passing" | "failing" | "flaky" | "disabled" | "unknown"
export type RunState = "queued" | "running" | "passed" | "failed" | "cancelled" | "interrupted"
export type StepOutcome = "passed" | "assertion_failed" | "timeout" | "unreachable" | "auth_failed" | "script_error" | "setup_failed" | "skipped"
export type ArtifactKind = "screenshot" | "request_body" | "response_body" | "console_log" | "network_log" | "script_log"

export const TERMINAL_RUN_STATES: RunState[] = ["passed", "failed", "cancelled", "interrupted"]

export type MonitorLastRun = {
  id: number
  state: RunState
  trigger: string
  started_at: string | null
  finished_at: string | null
  duration_ms: number | null
}

export type MonitorRow = {
  id: number
  name: string
  state: MonitorState
  enabled: boolean
  disabled_reason: string | null
  disabled_until: string | null
  target: { id: number; name: string }
  interval_minutes: number
  alert_policy: string
  version_number: number | null
  last_run: MonitorLastRun | null
  pass_rate: number | null
  decided_runs: number
  durations_ms: number[]
}

export type MonitorsPayload = {
  monitors: MonitorRow[]
  total: number
  in_flight_count: number
  filter?: Record<string, unknown> | null
  filter_schema: FilterSchemaField[]
}

export type CurrentStep = {
  step_id: string
  type: string
  phase: "steps" | "teardown"
  position: number
  elapsed_ms: number | null
  deadline_ms: number | null
}

export type RunSummary = {
  id: number
  state: RunState
  trigger: string
  monitor: { id: number; name: string } | null
  target: { id: number; name: string } | null
  version_number: number | null
  worker_hostname: string | null
  queued_at: string | null
  started_at: string | null
  finished_at: string | null
  elapsed_ms: number | null
  deadline_ms: number | null
  completed_steps: number
  total_steps: number
  current_step: CurrentStep | null
}

export type InFlightPayload = { runs: RunSummary[]; server_time: string }

export type ArtifactJson = {
  id: number
  kind: ArtifactKind
  content_type: string | null
  byte_size: number
  created_at: string | null
  binary: boolean
  content: string | null
  truncated: boolean
}

export type StepEntry = {
  id: string
  type: string
  phase: "steps" | "teardown"
  position: number
  enabled: boolean
  config: Record<string, unknown> | null
  assertions: Array<Record<string, unknown> & { id?: string; type?: string }>
  outcome: StepOutcome | null
  fields: Record<string, unknown> | null
  duration_ms: number | null
  started_at: string | null
  artifacts: ArtifactJson[]
}

export type RunInspection = {
  run: {
    id: number
    state: RunState
    trigger: string
    dry_run: boolean
    monitor: { id: number; name: string } | null
    target: { id: number; name: string } | null
    version_number: number | null
    repeat_of_run_id: number | null
    target_revision: string | null
    worker_hostname: string | null
    interruption_reason: string | null
    cancellation_reason: string | null
    queued_at: string | null
    started_at: string | null
    finished_at: string | null
    duration_ms: number | null
    teardown_failed: boolean
  }
  progress: Pick<RunSummary, "elapsed_ms" | "deadline_ms" | "completed_steps" | "total_steps" | "current_step">
  steps: StepEntry[]
  teardown: StepEntry[]
  run_again: { available: boolean; reason: "no_monitor" | "run_in_flight" | null; blocked_by_run_id: number | null }
}

export type MonitorStepDefinition = {
  id: string
  type: string
  position: number
  enabled: boolean
  disabled_reason: string | null
  disabled_until: string | null
  config: Record<string, unknown> | null
  assertions: Array<Record<string, unknown> & { id?: string; type?: string }>
  extracts: Array<Record<string, unknown>>
}

export type MonitorSettings = {
  id: number
  name: string
  state: MonitorState
  enabled: boolean
  disabled_reason: string | null
  disabled_until: string | null
  target: { id: number; name: string; base_url: string }
  interval_minutes: number
  after_deploy: boolean
  alert_policy: string
  notification_channels: string[]
  product_regression_handling: string
  version_number: number | null
  pass_rate: number | null
  decided_runs: number
  last_run: MonitorLastRun | null
}

export type IncidentsPanel = { available: boolean; open: Array<Record<string, unknown>>; past: Array<Record<string, unknown>> }

export type MonitorDetail = {
  monitor: MonitorSettings
  steps: MonitorStepDefinition[]
  teardown: MonitorStepDefinition[]
  pending_versions: number
  incidents: IncidentsPanel
}

export type HistoryKind = "passed" | "flaked" | "failed" | "cancelled" | "interrupted" | "queued" | "running"

export type HistoryRun = {
  id: number
  kind: HistoryKind
  state: RunState
  trigger: string
  version_number: number | null
  target_revision: string | null
  started_at: string | null
  finished_at: string | null
  duration_ms: number | null
  failed_step_id: string | null
  failed_outcome: StepOutcome | null
}

export type StepDurationPoint = { run_id: number; at: string | null; duration_ms: number; outcome: StepOutcome }

export type MonitorHistory = {
  runs: HistoryRun[]
  step_durations: Array<{ step_id: string; points: StepDurationPoint[] }>
  next_before_id: number | null
  limit: number
}

export type VersionEntry = {
  number: number
  base_number: number | null
  approval_state: "not_required" | "pending" | "approved" | "rejected"
  pending: boolean
  loosening: boolean
  current: boolean
  changes_count: number
  loosening_changes_count: number
  decision_reason: string | null
  decided_at: string | null
  created_at: string | null
}

export type DefinitionChange = {
  kind: string
  section: string
  step_id: string | null
  assertion_id: string | null
  loosening: boolean
  before: unknown
  after: unknown
}

export type VersionDiff = { from: VersionEntry; to: VersionEntry; loosening: boolean; changes: DefinitionChange[] }

export type MonitorRunEvent = { type: "run"; run: RunSummary }

const BASE = "/api/v1/app/admin/monitors"

export function fetchMonitors(search = "") {
  return getJson<MonitorsPayload>(`${BASE}${search}`)
}

export function fetchInFlightRuns() {
  return getJson<InFlightPayload>(`${BASE}/in_flight`)
}

export function fetchMonitor(monitorId: number | string) {
  return getJson<MonitorDetail>(`${BASE}/${monitorId}`)
}

export function fetchMonitorHistory(monitorId: number | string, beforeId?: number | null) {
  const query = beforeId ? `?before_id=${beforeId}` : ""
  return getJson<MonitorHistory>(`${BASE}/${monitorId}/history${query}`)
}

export function fetchMonitorVersions(monitorId: number | string) {
  return getJson<{ versions: VersionEntry[] }>(`${BASE}/${monitorId}/versions`)
}

export function fetchMonitorDiff(monitorId: number | string, from: number, to: number) {
  return getJson<VersionDiff>(`${BASE}/${monitorId}/diff?from=${from}&to=${to}`)
}

export function fetchMonitorRun(runId: number | string) {
  return getJson<RunInspection>(`${BASE}/runs/${runId}`)
}

export function runMonitorRunAgain(runId: number | string) {
  return postJson<{ run: RunSummary }>(`${BASE}/runs/${runId}/run_again`)
}

export function monitorArtifactPath(runId: number | string, artifactId: number | string) {
  return `${BASE}/runs/${runId}/artifacts/${artifactId}`
}

export function isInFlight(state: RunState) {
  return !TERMINAL_RUN_STATES.includes(state)
}
