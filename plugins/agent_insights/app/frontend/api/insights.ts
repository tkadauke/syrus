import { getJson, patchJson, postJson } from "@app/api/client"
import type { AdminSmartFolder } from "@app/api/adminSmartFolders"
import type { FilterSchemaField } from "@app/components/FilterBar"

export type InsightEvidenceItem = {
  job_id: number | null
  run_id: number | null
  kind: string | null
  job_path: string | null
  run_transcript_path: string | null
}

export type InsightJobSummary = {
  id: number
  slug: string
  title: string
  state: string
  job_path: string
}

export type InsightSuggestion = {
  action_revision?: string
  id: number
  slug: string
  title: string
  category: string
  severity: "low" | "medium" | "high"
  confidence: number
  state: "pending" | "accepted" | "dismissed" | "retired"
  proposal_type: "create_job" | "save_memory" | "remove_memory" | "revise_existing_insight" | "informational"
  has_suggested_prompt?: boolean
  suggested_prompt?: string | null
  memory_suggestion?: string | null
  has_memory_suggestion: boolean
  target_memory_id: number | null
  stale_memory_text?: string | null
  stale_memory_evidence?: string | null
  target_insight_id: number | null
  retired_reason?: string | null
  superseded_by_insight_id: number | null
  superseded_by_job_id: number | null
  superseded_by_job_slug: string | null
  evidence_count?: number
  evidence?: InsightEvidenceItem[]
  job_slug: string
  job_path: string
  accepted_at: string | null
  dismissed_at: string | null
  retired_at: string | null
  created_at: string
  created_job: InsightJobSummary | null
}

export type PaginationMeta = {
  total: number
  page: number
  per_page: number
  total_pages: number
  state: "pending" | "accepted" | "dismissed" | "retired" | "all"
  counts: {
    pending: number
    accepted: number
    dismissed: number
    retired: number
    all: number
  }
}

export type InsightSuggestionCounts = {
  pending: number
  accepted: number
  dismissed: number
  retired: number
  all: number
}

export type InsightSuggestionsPayload = {
  repository: {
    id: number
    slug: string
    repository_path: string
    insights_path: string
    can_write: boolean
  }
  suggestions: InsightSuggestion[]
  meta: PaginationMeta
  filter: Record<string, unknown>
  filter_schema: FilterSchemaField[]
  active_smart_folder_id: number | null
  smart_folders: AdminSmartFolder[]
}

export type InsightSuggestionUpdatePayload = {
  message: string
  suggestion: InsightSuggestion
  job?: InsightJobSummary | null
  memory_id?: number
}

export type InsightSuggestionDiscussPayload = {
  redirect_to: string
}

export type AdminInsightSuggestion = InsightSuggestion & {
  repository: {
    id: number
    slug: string
    repository_path: string
    insights_path: string
  }
  user: {
    id: number
    display_name: string
  }
}

export type AdminInsightsPayload = {
  active_smart_folder_id: number | null
  filter: Record<string, unknown>
  filter_schema: FilterSchemaField[]
  smart_folders: AdminSmartFolder[]
  suggestions: AdminInsightSuggestion[]
  meta: PaginationMeta
}

export type InsightPreviewPayload = {
  insight:
    | {
        id: number
        display_id: string
        accessible: true
        title: string
        summary?: string | null
        category: string
        severity: InsightSuggestion["severity"]
        confidence: number
        state: InsightSuggestion["state"]
        proposal_type: InsightSuggestion["proposal_type"]
        repository: InsightSuggestionsPayload["repository"]
        created_job?: InsightJobSummary | null
        created_at: string
        web_path: string
      }
    | {
        display_id: string
        accessible: false
      }
}

export function fetchInsightSuggestions(repositoryId: string | number, search = "", page = 1, perPage = 20) {
  const params = new URLSearchParams(search)
  params.set("page", String(page))
  params.set("per_page", String(perPage))
  return getJson<InsightSuggestionsPayload>(`/api/v1/app/repositories/${repositoryId}/insight_suggestions?${params.toString()}`)
}

export function acceptInsightSuggestion(id: number, opts: { createJob?: boolean; prompt?: string; agentProvider?: string } = {}) {
  return patchJson<InsightSuggestionUpdatePayload>(`/api/v1/app/insight_suggestions/${id}`, {
    action_type: "accept",
    create_job: opts.createJob ?? false,
    prompt: opts.prompt,
    agent_provider: opts.agentProvider
  })
}

export function dismissInsightSuggestion(id: number) {
  return patchJson<InsightSuggestionUpdatePayload>(`/api/v1/app/insight_suggestions/${id}`, {
    action_type: "dismiss"
  })
}

export function undismissInsightSuggestion(id: number) {
  return patchJson<InsightSuggestionUpdatePayload>(`/api/v1/app/insight_suggestions/${id}`, {
    action_type: "undismiss"
  })
}

export function saveInsightMemory(id: number) {
  return patchJson<InsightSuggestionUpdatePayload>(`/api/v1/app/insight_suggestions/${id}`, {
    action_type: "save_memory"
  })
}

export function acceptRemoveMemoryInsight(id: number) {
  return patchJson<InsightSuggestionUpdatePayload>(`/api/v1/app/insight_suggestions/${id}`, {
    action_type: "accept"
  })
}

export function discussInsightSuggestion(id: number, guard?: { action_account: number; action_revision: string }) {
  return postJson<InsightSuggestionDiscussPayload>(`/api/v1/app/insight_suggestions/${id}/discuss`, guard ?? {})
}

export function fetchAdminInsights(search = "", page = 1, perPage = 20) {
  const params = new URLSearchParams(search)
  params.set("page", String(page))
  params.set("per_page", String(perPage))
  return getJson<AdminInsightsPayload>(`/api/v1/app/admin/insights?${params.toString()}`)
}

export function fetchInsightPreview(id: string | number) {
  return getJson<InsightPreviewPayload>(`/api/v1/app/insight_suggestions/${id}/preview`)
}

export function fetchInsightSuggestion(id: string | number) {
  return getJson<{ suggestion: InsightSuggestion }>(`/api/v1/app/insight_suggestions/${id}`)
}

export function promoteInsightMemory(id: number, guard?: { action_account: number; action_revision: string }) {
  return postJson<{ message: string; memory_id: number }>(`/api/v1/app/admin/insights/${id}/promote_memory`, guard ?? {})
}
