import { getJson, postJson } from "@app/api/client"
import type { AdminSmartFolder } from "@app/api/adminSmartFolders"
import type { FilterSchemaField } from "@app/components/FilterBar"

export type AgentActivitySessionJob = {
  id: number
  slug: string
  title: string | null
  state: string
}

export type AgentActivitySessionRepository = {
  id: number
  slug: string
}

export type AgentActivitySession = {
  id: number
  state: string
  role_label: string
  agent_provider: string
  outcome_summary: string | null
  outcome_verdict: string | null
  started_at: string | null
  duration_seconds: number | null
  transcript_path: string | null
  chat_path: string | null
  job: AgentActivitySessionJob | null
  repository: AgentActivitySessionRepository | null
}

export type AgentActivitySessionsPayload = {
  sessions: AgentActivitySession[]
  total: number
  page: number
  per: number
  running_count: number
  filter: Record<string, unknown> | null
  filter_schema: FilterSchemaField[]
  active_smart_folder_id: number | null
  smart_folders: AdminSmartFolder[]
}

type AgentActivityRowsPayload = Omit<AgentActivitySessionsPayload, "sessions"> & {
  sessions: Array<Omit<AgentActivitySession, "job" | "repository"> & { job: { id: number } | null; repository: { id: number } | null }>
  jobs: Record<string, AgentActivitySessionJob>
  repositories: Record<string, AgentActivitySessionRepository>
}

export type AgentActivityRunArtifacts = {
  job_id: number
  workflow_id: number | null
  run_id: number
  base_ref: string | null
  head_ref: string | null
  artifact: "transcript"
  logs_count: number
  logs_page: number
  logs_per_page: number
  logs_total_pages: number
  logs_has_older: boolean
  logs: Array<{ id: number; sequence: number; kind: string | null; chunk: string; created_at: string | null }>
}

const SESSIONS_PER_PAGE = 20

export function fetchAgentActivitySession(scope: "mine" | "admin", id: string) {
  const base = scope === "admin" ? "/api/v1/app/admin/agent_activity" : "/api/v1/app/agent_activity"
  return getJson<AgentActivitySession>(`${base}/sessions/${id}`)
}

export function fetchAgentActivitySessions(scope: "mine" | "admin", search = "", section?: "chrome" | "rows") {
  const path = scope === "admin" ? "/api/v1/app/admin/agent_activity/sessions" : "/api/v1/app/agent_activity/sessions"
  const params = new URLSearchParams(search.startsWith("?") ? search.slice(1) : search)
  params.set("per", String(SESSIONS_PER_PAGE))
  if (section) params.set("section", section)
  const query = params.toString()
  return getJson<AgentActivityRowsPayload>(`${path}${query ? `?${query}` : ""}`).then((payload) => ({
    ...payload,
    sessions: (payload.sessions ?? []).map(({ job, repository, ...session }) => ({
      ...session,
      job: job == null ? null : (payload.jobs?.[job.id] ?? (job as AgentActivitySessionJob)),
      repository: repository == null ? null : (payload.repositories?.[repository.id] ?? (repository as AgentActivitySessionRepository))
    }))
  }))
}

export function fetchAgentActivityTranscript(transcriptPath: string, page = 1) {
  const separator = transcriptPath.includes("?") ? "&" : "?"
  return getJson<AgentActivityRunArtifacts>(`${transcriptPath}${separator}artifact=transcript&page=${page}`)
}

export function recordAgentActivityFilterUsage(scope: "mine" | "admin", filter: Record<string, unknown>) {
  return postJson<{ recorded: boolean }>("/api/v1/app/filters/usage", {
    surface: scope === "admin" ? "agent_activity_admin" : "agent_activity",
    subject: "agent_activity",
    filter
  })
}
