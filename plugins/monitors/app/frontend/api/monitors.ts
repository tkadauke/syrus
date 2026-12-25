import { ApiError, getJson, patchJson, postJson } from "@app/api/client"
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
  can_change?: boolean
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
  can_change?: boolean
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

const BASE = "/api/v1/app/monitors"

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


// --- editing -----------------------------------------------------------------

export type StepType = "http" | "browser" | "poll" | "email" | "tcp" | "tls" | "wait" | "script"
export const STEP_TYPES: StepType[] = ["http", "browser", "poll", "email", "tcp", "tls", "wait", "script"]
export const ASSERTION_TYPES = ["status", "header", "json", "json_schema", "body_contains", "latency", "element", "url", "cert_expiry", "script"] as const
export const ALERT_POLICIES = ["investigate", "alert_only"] as const
export const PRODUCT_REGRESSION_HANDLING = ["offer_fix", "file_automatically"] as const

export type DefinitionStep = {
  id: string
  type: string
  config?: Record<string, unknown>
  assertions?: Array<Record<string, unknown>>
  extracts?: Array<Record<string, unknown>>
  enabled?: boolean
  disabled_reason?: string | null
  disabled_until?: string | null
}

export type ModuleUse = { name: string; version?: number }

export type MonitorDefinition = {
  variables?: Record<string, string | number | boolean>
  modules?: ModuleUse[]
  steps: DefinitionStep[]
  teardown: DefinitionStep[]
}

export type EditableSettings = {
  id: number
  name: string
  target_id: number
  enabled: boolean
  interval_minutes: number
  after_deploy: boolean
  alert_policy: string
  notification_channels: string[]
  product_regression_handling: string
}

export type SettingsInput = {
  interval_minutes: number
  after_deploy: boolean
  alert_policy: string
  notification_channels: string[]
  product_regression_handling: string
}

export type EditorPayload = {
  monitor: EditableSettings
  definition: MonitorDefinition
  version_number: number | null
  pending_versions: number
  can_change: boolean
}

export type VersionSummary = {
  number: number
  approval_state: VersionEntry["approval_state"]
  pending: boolean
  loosening: boolean
  current: boolean
  decision_reason: string | null
}

export type ChangeOutcome = {
  monitor: EditableSettings
  version: VersionSummary | null
  held_for_approval: boolean
  changes: DefinitionChange[]
}

// One typed reason the rule service refused something: the code and the path
// into the definition are the contract, the message only a translation.
export type Refusal = { code: string; path: string[]; fields: Record<string, unknown>; message: string }

// The refusals of a rejected write, read from the error envelope the server
// sends. Nothing is parsed out of messages.
export function refusalsOf(error: unknown): Refusal[] {
  if (!(error instanceof ApiError)) return []
  const refusals = (error.payload as { refusals?: Refusal[] } | undefined)?.refusals
  return Array.isArray(refusals) ? refusals : []
}

export function fetchMonitorEditor(monitorId: number | string) {
  return getJson<EditorPayload>(`${BASE}/${monitorId}/definition`)
}

export function dryRunDefinition(input: { target_id: number; definition: MonitorDefinition }) {
  return postJson<{ run: RunSummary }>(`${BASE}/dry_run`, input)
}

export function createMonitor(input: { name: string; target_id: number; definition: MonitorDefinition; settings: SettingsInput }) {
  return postJson<ChangeOutcome>(BASE, input)
}

export function updateMonitor(monitorId: number | string, input: { name?: string; definition?: MonitorDefinition; settings?: Partial<SettingsInput> }) {
  return patchJson<ChangeOutcome>(`${BASE}/${monitorId}`, input)
}

export function decideVersion(monitorId: number | string, number: number, decision: "approve" | "reject", reason?: string) {
  return postJson<{ version: VersionSummary }>(`${BASE}/${monitorId}/versions/${number}/${decision}`, decision === "reject" ? { reason } : undefined)
}

export type DisableInput = { reason: string; until?: string | null }

export function disableMonitor(monitorId: number | string, input: DisableInput) {
  return postJson<{ monitor: EditableSettings }>(`${BASE}/${monitorId}/disable`, input)
}

export function enableMonitor(monitorId: number | string) {
  return postJson<{ monitor: EditableSettings }>(`${BASE}/${monitorId}/enable`)
}

export function disableStep(monitorId: number | string, stepId: string, input: DisableInput) {
  return postJson<ChangeOutcome>(`${BASE}/${monitorId}/steps/${encodeURIComponent(stepId)}/disable`, input)
}

export function enableStep(monitorId: number | string, stepId: string) {
  return postJson<ChangeOutcome>(`${BASE}/${monitorId}/steps/${encodeURIComponent(stepId)}/enable`)
}

export function runMonitorNow(monitorId: number | string) {
  return postJson<{ run: RunSummary }>(`${BASE}/${monitorId}/run_now`)
}

export type CredentialRef = { name: string; credential: string }
export type RevisionSource = { method: string; path: string; json_path: string; credential?: string | null }

export type TargetEntry = {
  id: number
  name: string
  base_url: string
  allowed_hosts: string[]
  credential_refs: CredentialRef[]
  revision_source: RevisionSource | null
  monitors_count: number
}

export type TargetInput = {
  name: string
  base_url: string
  allowed_hosts: string[]
  credential_refs: CredentialRef[]
  revision_source: RevisionSource | null
}

export type CredentialChoice = { name: string; credential_type: string }
export type TargetsPayload = { targets: TargetEntry[]; credentials: CredentialChoice[]; can_change: boolean }

export function fetchTargets() {
  return getJson<TargetsPayload>(`${BASE}/targets`)
}

export function createTarget(input: TargetInput) {
  return postJson<{ target: TargetEntry }>(`${BASE}/targets`, input)
}

export function updateTarget(id: number, input: TargetInput) {
  return patchJson<{ target: TargetEntry }>(`${BASE}/targets/${id}`, input)
}

export type SharedModuleEntry = { id: number; name: string; description: string | null; version_number: number | null; source: string }
export type SharedModulesPayload = { shared_modules: SharedModuleEntry[]; can_change: boolean }

export function fetchSharedModules() {
  return getJson<SharedModulesPayload>(`${BASE}/shared_modules`)
}

export function createSharedModule(input: { name: string; description?: string; source: string }) {
  return postJson<{ shared_module: SharedModuleEntry }>(`${BASE}/shared_modules`, input)
}

export function updateSharedModule(id: number, source: string) {
  return patchJson<{ shared_module: SharedModuleEntry }>(`${BASE}/shared_modules/${id}`, { source })
}
