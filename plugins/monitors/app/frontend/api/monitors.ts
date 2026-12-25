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
  flake_count: number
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
    deploys: DeployEntry[]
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
  flake_count: number
  last_run: MonitorLastRun | null
}

export type DeployEntry = {
  id: number
  old_revision: string | null
  new_revision: string
  source: "detected" | "announced"
  occurred_at: string
}

export type IncidentEntry = {
  id: number
  state: "open" | "closed"
  step_id: string
  outcome_code: StepOutcome
  failure_count: number
  consecutive_passes: number
  close_after_passes: number
  first_run_id: number
  last_run_id: number
  opened_at: string | null
  last_failure_at: string | null
  closed_at: string | null
  acknowledged: boolean
  acknowledged_at: string | null
  acknowledged_by_id: number | null
  acknowledgement_reason: string | null
  deploys: DeployEntry[]
  investigation: InvestigationEntry | null
  can_investigate: boolean
}

export type InvestigationVerdict = "product_regression" | "environment" | "provider_outage" | "monitor_defect" | "inconclusive"
export type InvestigationEvidence = { kind: "step_result" | "artifact"; id: number }
export type InvestigationProposal =
  | { kind: "fix_job"; title: string; description: string }
  | { kind: "monitor_change"; definition?: Record<string, unknown>; settings?: Record<string, unknown>; reason?: string }
  | { kind: "rollback"; deploy_event_id: number; revision: string; reason?: string }

export type InvestigationEntry = {
  id: number
  state: "started" | "reported" | "failed"
  started_by: "alert_policy" | "operator"
  job_id: number | null
  verdict: InvestigationVerdict | null
  summary: string | null
  evidence: InvestigationEvidence[]
  proposal: InvestigationProposal | null
  decision: "pending" | "accepted" | "rejected" | "filed_automatically" | null
  decided_at: string | null
  fix_job_id: number | null
  escalation_reason: "inconclusive" | "failed" | null
  needs_decision: boolean
  failure_code: string | null
  reported_at: string | null
  can_decide: boolean
}

export type IncidentsPanel = { available: boolean; open: IncidentEntry[]; past: IncidentEntry[] }

export type IncidentStatus = "open" | "acknowledged" | "closed"

export type IncidentListEntry = IncidentEntry & { status: IncidentStatus; monitor: { id: number; name: string } }

export type IncidentsPagePayload = {
  open: IncidentListEntry[]
  acknowledged: IncidentListEntry[]
  closed: IncidentListEntry[]
  closed_limit: number
}

export type MonitorDetail = {
  monitor: MonitorSettings
  steps: MonitorStepDefinition[]
  teardown: MonitorStepDefinition[]
  pending_versions: number
  deploys: DeployEntry[]
  deploys_since_last_pass: DeployEntry[]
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

// --- editing -----------------------------------------------------------

export type MonitorDefinition = {
  steps: Array<Record<string, unknown>>
  teardown: Array<Record<string, unknown>>
  modules?: Array<Record<string, unknown>>
  variables?: Record<string, unknown>
}

export type MonitorEditSettings = {
  interval_minutes: number
  after_deploy: boolean
  alert_policy: string
  notification_channels: string[]
  product_regression_handling: string
}

export type EditorState = {
  monitor: MonitorEditSettings & { id: number; name: string; target_id: number }
  definition: MonitorDefinition | null
  version_number: number | null
  pending_version_number: number | null
}

export type TargetRecord = {
  id: number
  name: string
  base_url: string
  allowed_hosts: string[]
  credential_refs: Array<{ name: string; credential: string }>
  revision_source: { method?: string; path?: string; json_path?: string; credential?: string } | null
  repository_id: number | null
  repository: { id: number; slug: string } | null
  monitors_count: number
}

export type CredentialOption = { name: string; credential_type: string }

export type EditorOptions = {
  step_types: string[]
  assertion_types: string[]
  alert_policies: string[]
  product_regression_handling: string[]
  interval_range: { min: number; max: number }
  targets: TargetRecord[]
  modules: Array<{ name: string; version_number: number | null }>
  templates: Array<{ id: number; name: string; version_number: number | null; variable_names: string[] }>
}

export type ModuleRecord = {
  id: number
  name: string
  description: string | null
  version_number: number | null
  source: string | null
  updated_at: string | null
}

export type SavedVersion = { number: number; approval_state: VersionEntry["approval_state"]; pending: boolean; loosening: boolean; current: boolean }

export type SaveOutcome = { monitor_id: number; version: SavedVersion | null; held_for_approval: boolean; changes: DefinitionChange[] }

// A typed reason the server refused a change: the code and its fields are the
// contract, the message is only its translation.
export type Refusal = { code: string; path: string[]; fields: Record<string, unknown>; message: string }

// The refusals an error carries; none for an error that is not a refusal.
export function refusalsOf(error: unknown): Refusal[] {
  if (!(error instanceof ApiError) || !Array.isArray(error.issues)) return []
  return error.issues as Refusal[]
}

export function fetchEditorState(monitorId: number | string) {
  return getJson<EditorState>(`${BASE}/${monitorId}/definition`)
}

export function fetchEditorOptions() {
  return getJson<EditorOptions>(`${BASE}/options`)
}

export function createMonitor(body: { name: string; target_id: number; definition: MonitorDefinition; settings: MonitorEditSettings }) {
  return postJson<SaveOutcome>(BASE, body)
}

export function updateMonitor(monitorId: number | string, body: { definition?: MonitorDefinition; settings?: Partial<MonitorEditSettings> }) {
  return patchJson<SaveOutcome>(`${BASE}/${monitorId}`, body)
}

export function startDryRun(body: { target_id: number; definition: MonitorDefinition }) {
  return postJson<{ run: RunSummary }>(`${BASE}/dry_run`, body)
}

export function runMonitorNow(monitorId: number | string) {
  return postJson<{ run: RunSummary }>(`${BASE}/${monitorId}/run_now`)
}

export type DisableBody = { reason: string; until?: string }

export function disableMonitor(monitorId: number | string, body: DisableBody) {
  return postJson<{ monitor: { id: number; enabled: boolean } }>(`${BASE}/${monitorId}/disable`, body)
}

export function enableMonitor(monitorId: number | string) {
  return postJson<{ monitor: { id: number; enabled: boolean } }>(`${BASE}/${monitorId}/enable`)
}

export function disableStep(monitorId: number | string, stepId: string, body: DisableBody) {
  return postJson<SaveOutcome>(`${BASE}/${monitorId}/steps/${stepId}/disable`, body)
}

export function enableStep(monitorId: number | string, stepId: string) {
  return postJson<SaveOutcome>(`${BASE}/${monitorId}/steps/${stepId}/enable`)
}

export function fetchIncidents() {
  return getJson<IncidentsPagePayload>(`${BASE}/incidents`)
}

export function acknowledgeIncident(monitorId: number | string, incidentId: number, reason: string) {
  return postJson<{ incident: IncidentEntry }>(`${BASE}/${monitorId}/incidents/${incidentId}/acknowledge`, { reason })
}

export function investigateIncident(monitorId: number | string, incidentId: number) {
  return postJson<{ incident: IncidentEntry }>(`${BASE}/${monitorId}/incidents/${incidentId}/investigate`)
}

export function decideInvestigation(monitorId: number | string, incidentId: number, decision: "accept" | "reject") {
  return postJson<{ incident: IncidentEntry }>(`${BASE}/${monitorId}/incidents/${incidentId}/investigation/${decision}`)
}

export function investigateIncident(monitorId: number | string, incidentId: number) {
  return postJson<{ incident: IncidentEntry }>(`${BASE}/${monitorId}/incidents/${incidentId}/investigate`)
}

export function decideInvestigation(monitorId: number | string, incidentId: number, decision: "accept" | "reject") {
  return postJson<{ incident: IncidentEntry }>(`${BASE}/${monitorId}/incidents/${incidentId}/investigation/${decision}`)
}

export function investigateIncident(monitorId: number | string, incidentId: number) {
  return postJson<{ incident: IncidentEntry }>(`${BASE}/${monitorId}/incidents/${incidentId}/investigate`)
}

export function decideInvestigation(monitorId: number | string, incidentId: number, decision: "accept" | "reject") {
  return postJson<{ incident: IncidentEntry }>(`${BASE}/${monitorId}/incidents/${incidentId}/investigation/${decision}`)
}

export function investigateIncident(monitorId: number | string, incidentId: number) {
  return postJson<{ incident: IncidentEntry }>(`${BASE}/${monitorId}/incidents/${incidentId}/investigate`)
}

export function decideInvestigation(monitorId: number | string, incidentId: number, decision: "accept" | "reject") {
  return postJson<{ incident: IncidentEntry }>(`${BASE}/${monitorId}/incidents/${incidentId}/investigation/${decision}`)
}

export function investigateIncident(monitorId: number | string, incidentId: number) {
  return postJson<{ incident: IncidentEntry }>(`${BASE}/${monitorId}/incidents/${incidentId}/investigate`)
}

export function decideInvestigation(monitorId: number | string, incidentId: number, decision: "accept" | "reject") {
  return postJson<{ incident: IncidentEntry }>(`${BASE}/${monitorId}/incidents/${incidentId}/investigation/${decision}`)
}

export function investigateIncident(monitorId: number | string, incidentId: number) {
  return postJson<{ incident: IncidentEntry }>(`${BASE}/${monitorId}/incidents/${incidentId}/investigate`)
}

export function decideInvestigation(monitorId: number | string, incidentId: number, decision: "accept" | "reject") {
  return postJson<{ incident: IncidentEntry }>(`${BASE}/${monitorId}/incidents/${incidentId}/investigation/${decision}`)
}

export function investigateIncident(monitorId: number | string, incidentId: number) {
  return postJson<{ incident: IncidentEntry }>(`${BASE}/${monitorId}/incidents/${incidentId}/investigate`)
}

export function decideInvestigation(monitorId: number | string, incidentId: number, decision: "accept" | "reject") {
  return postJson<{ incident: IncidentEntry }>(`${BASE}/${monitorId}/incidents/${incidentId}/investigation/${decision}`)
}

export function investigateIncident(monitorId: number | string, incidentId: number) {
  return postJson<{ incident: IncidentEntry }>(`${BASE}/${monitorId}/incidents/${incidentId}/investigate`)
}

export function decideInvestigation(monitorId: number | string, incidentId: number, decision: "accept" | "reject") {
  return postJson<{ incident: IncidentEntry }>(`${BASE}/${monitorId}/incidents/${incidentId}/investigation/${decision}`)
}

export function approveVersion(monitorId: number | string, number: number) {
  return postJson<{ monitor_id: number; version: SavedVersion }>(`${BASE}/${monitorId}/versions/${number}/approve`)
}

export function rejectVersion(monitorId: number | string, number: number, reason: string) {
  return postJson<{ monitor_id: number; version: SavedVersion }>(`${BASE}/${monitorId}/versions/${number}/reject`, { reason })
}

export type RepositoryOption = { id: number; slug: string }

export type TargetsPayload = { targets: TargetRecord[]; credentials: CredentialOption[]; repositories: RepositoryOption[] }
export type TargetInput = Pick<TargetRecord, "name" | "base_url" | "allowed_hosts" | "credential_refs" | "revision_source" | "repository_id">

export function fetchTargets() {
  return getJson<TargetsPayload>(`${BASE}/targets`)
}

export function createTarget(body: TargetInput) {
  return postJson<{ target: TargetRecord }>(`${BASE}/targets`, body)
}

export function updateTarget(targetId: number, body: TargetInput) {
  return patchJson<{ target: TargetRecord }>(`${BASE}/targets/${targetId}`, body)
}

export function fetchModules() {
  return getJson<{ modules: ModuleRecord[] }>(`${BASE}/modules`)
}

export function createModule(body: { name: string; description: string; source: string }) {
  return postJson<{ module: ModuleRecord }>(`${BASE}/modules`, body)
}

export function updateModule(moduleId: number, body: { source: string }) {
  return patchJson<{ module: ModuleRecord }>(`${BASE}/modules/${moduleId}`, body)
}

export type MonitorTemplate = {
  id: number
  name: string
  version_number: number | null
  variable_names: string[]
  definition: MonitorDefinition | null
  monitors_count: number
  monitors: Array<{ id: number; name: string; variables: Record<string, unknown> }>
  updated_at: string | null
}

export function fetchTemplates() {
  return getJson<{ templates: MonitorTemplate[] }>(`${BASE}/templates`)
}

export function createTemplate(body: { name: string; variable_names: string[]; definition: MonitorDefinition }) {
  return postJson<{ template: MonitorTemplate }>(`${BASE}/templates`, body)
}

export function updateTemplate(
  templateId: number,
  body: { variable_names: string[]; definition: MonitorDefinition; monitor_variables: Record<string, Record<string, unknown>> }
) {
  return patchJson<{ template: MonitorTemplate; monitor_versions: Array<{ monitor_id: number; version: number | null; held_for_approval: boolean }> }>(
    `${BASE}/templates/${templateId}`,
    body
  )
}
