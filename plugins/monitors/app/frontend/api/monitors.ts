import { getJson, postJson } from "@app/api/client"
import type { FilterSchemaField } from "@app/components/FilterBar"

export type MonitorState = "passing" | "failing" | "flaky" | "disabled" | "unknown"

export type RunState = "queued" | "running" | "passed" | "failed" | "cancelled" | "interrupted"

export type RunSummary = {
  id: number
  state: RunState
  trigger: string
  queued_at: string | null
  started_at: string | null
  finished_at: string | null
  duration_seconds: number | null
  interruption_reason: string | null
  cancellation_reason: string | null
}

export type MonitorRow = {
  id: number
  name: string
  target: { id: number; name: string }
  state: MonitorState
  enabled: boolean
  disabled_reason: string | null
  disabled_until: string | null
  interval_minutes: number
  alert_policy: string
  version_number: number | null
  last_run: RunSummary | null
  pass_rate_30d: number | null
  runs_30d: number
  durations_ms: number[]
  in_flight_run_id: number | null
}

export type MonitorsPayload = {
  monitors: MonitorRow[]
  filter: Record<string, unknown> | null
  filter_schema: FilterSchemaField[]
  states: MonitorState[]
  pagination: { page: number; per_page: number; total: number; total_pages: number }
}

export type InFlightRun = RunSummary & {
  monitor: { id: number; name: string } | null
  target: { id: number; name: string } | null
  dry_run: boolean
  version_number: number | null
  current_step: { id: string; type: string; number: number } | null
  steps_total: number
  steps_done: number
  deadline_seconds: number | null
  server_time: string
}

export type InFlightPayload = { runs: InFlightRun[]; server_time: string }

export type ArtifactKind = "screenshot" | "request_body" | "response_body" | "console_log" | "network_log" | "script_log"

export type Artifact = {
  id: number
  kind: ArtifactKind
  content_type: string | null
  byte_size: number
  content: string | null
  truncated: boolean
  content_path: string | null
}

export type StepOutcome = "passed" | "assertion_failed" | "timeout" | "unreachable" | "auth_failed" | "script_error" | "setup_failed" | "skipped"

export type StepResult = {
  step_id: string
  phase: "steps" | "teardown"
  position: number
  type: string | null
  outcome: StepOutcome | null
  failing: boolean
  fields: Record<string, unknown>
  duration_ms: number | null
  started_at: string | null
  assertions: Array<{ id: string; type: string }>
  artifacts: Artifact[]
}

export type RunDetail = InFlightRun & {
  required_capabilities: Record<string, unknown>
  worker_hostname: string | null
  target_revision: string | null
  repeat_of_run_id: number | null
  can_run_again: boolean
  steps: StepResult[]
  teardown: StepResult[]
}

export type LiveEvent = { type: "run"; run: InFlightRun } | { type: "step"; run_id: number; step: StepResult }

export function fetchMonitors(search = "") {
  const query = search.startsWith("?") ? search.slice(1) : search
  return getJson<MonitorsPayload>(`/api/v1/app/monitors${query ? `?${query}` : ""}`)
}

export function fetchInFlight() {
  return getJson<InFlightPayload>("/api/v1/app/monitors/in_flight")
}

export function fetchRun(id: number) {
  return getJson<{ run: RunDetail }>(`/api/v1/app/monitors/runs/${id}`).then((payload) => payload.run)
}

export function runAgain(id: number) {
  return postJson<{ run: InFlightRun }>(`/api/v1/app/monitors/runs/${id}/run_again`).then((payload) => payload.run)
}
