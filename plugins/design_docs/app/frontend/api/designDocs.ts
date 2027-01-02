import { getJson, patchJson, postJson } from "@app/api/client"
import type { AdminSmartFolder } from "@app/api/adminSmartFolders"
import type { FilterSchemaField } from "@app/components/filterBar/types"

export type DesignDocUser = {
  id: number
  name: string
  email_address?: string
}

export type DesignDocRepository = {
  id: number
  slug: string
  repository_path: string
}

export type DesignDocSummary = {
  id: number
  display_id: string
  title: string
  visibility: "private" | "public"
  state: "draft" | "accepted" | "archived"
  owner: DesignDocUser | null
  collaborators: DesignDocUser[]
  repositories: DesignDocRepository[]
  comments_count: number
  current_version_number: number | null
  origin_chat_session_id: number | null
  preview_text: string
  updated_at: string
  created_at: string
}

export type DesignDocAnchor = {
  id: number
  anchor_key: string
  marker_id: string
  anchor_kind: "point" | "range"
  status: string
  start_offset: number | null
  end_offset: number | null
  last_known_start_offset: number | null
  last_known_end_offset: number | null
  selected_markdown: string | null
  selected_text: string | null
  prefix_context: string | null
  suffix_context: string | null
}

export type DesignDocComment = {
  id: number
  author_kind: string
  author: DesignDocUser | null
  design_doc_agent_run_id: number | null
  body: string
  created_at: string
  updated_at: string
}

export type DesignDocAgentRun = {
  id: number
  status: "queued" | "running" | "succeeded" | "failed" | "canceled"
  triggering_comment_id: number
  requested_by: DesignDocUser | null
  agent_provider: string
  base_version_id: number | null
  result_summary: string | null
  error_message: string | null
  started_at: string | null
  finished_at: string | null
  created_at: string
  updated_at: string
}

export type DesignDocThread = {
  action_revision?: string
  id: number
  state: "open" | "resolved"
  anchor: DesignDocAnchor
  opened_by: DesignDocUser | null
  resolved_by: DesignDocUser | null
  resolved_at: string | null
  agent_run: DesignDocAgentRun | null
  comments: DesignDocComment[]
  created_at: string
  updated_at: string
}

export type DesignDocSuggestion = {
  action_revision?: string
  id: number
  state: "pending" | "accepted" | "rejected" | "stale" | "conflict"
  suggested_by_kind: string
  suggested_by: DesignDocUser | null
  original_markdown: string
  proposed_markdown: string
  change_type: "replace"
  render_mode: "inline" | "block"
  change_summary: string | null
  base_version_id: number | null
  design_doc_agent_run_id: number | null
  provenance: Record<string, unknown>
  conflict_reason: string | null
  anchor: DesignDocAnchor
  thread_id?: number | null
  thread?: DesignDocThread | null
  reviewed_by: DesignDocUser | null
  reviewed_at: string | null
  created_at: string
}

// Minimal payload for the DOC-<id> hover/click preview popup -- deliberately
// not DesignDocDetail, so a page with many DOC references never has to fetch
// the full editor payload (markdown, threads, suggestions) just to preview a
// slug. `accessible: false` means the current viewer can't see this doc (or
// it doesn't exist); every field beyond id/display_id/accessible is omitted
// in that case, not just hidden client-side.
export type DesignDocPreview = {
  id: number
  display_id: string
  accessible: boolean
  title?: string
  visibility?: "private" | "public"
  state?: "draft" | "accepted" | "archived"
  owner?: DesignDocUser | null
  collaborators?: DesignDocUser[]
  comments_count?: number
  latest_version_number?: number | null
  updated_at?: string
  preview_text?: string
}

export type DesignDocPreviewPayload = {
  design_doc: DesignDocPreview
}

export type DocSection = { text: string; start_offset: number; end_offset: number; level: number }

export type DesignDocDetail = DesignDocSummary & {
  sections?: DocSection[]
  rendered_markdown: string
  canonical_revision: string
  permissions: {
    can_write_canonical: boolean
    can_suggest: boolean
    can_review_suggestions: boolean
    can_archive: boolean
    can_unarchive: boolean
  }
  pending_suggestions_count: number
  open_threads_count: number
  threads: DesignDocThread[]
  suggestions: DesignDocSuggestion[]
}

export type DesignDocVersion = {
  visible_markdown?: string
  id: number
  version_number: number
  markdown?: string
  actor_kind: string
  actor: DesignDocUser | null
  change_summary: string | null
  metadata: Record<string, unknown>
  created_at: string
}

export type DesignDocsIndexPayload = {
  active_smart_folder_id: number | null
  filter: Record<string, unknown>
  filter_schema: FilterSchemaField[]
  sort: {
    column: string
    direction: "asc" | "desc"
  }
  preferences: {
    visible_columns: string[]
    raw: Record<string, unknown>
  }
  controls: {
    columns: {
      required: Array<{ key: string; title: string }>
      optional: Array<{ key: string; title: string }>
    }
  }
  smart_folders: AdminSmartFolder[]
  design_docs: DesignDocSummary[]
  pagination: Pagination
}

export type RepositoryDesignDocsPayload = DesignDocsIndexPayload & {
  repository: DesignDocRepository
}

export type DesignDocDetailPayload = {
  design_doc: DesignDocDetail
  message?: string
}

export type DesignDocVersionsPayload = {
  design_doc: DesignDocSummary
  versions: DesignDocVersion[]
  pagination: Pagination
}

export type DesignDocVersionThreadsPayload = {
  design_doc: DesignDocSummary
  version: DesignDocVersion
  threads: DesignDocThread[]
  suggestions: DesignDocSuggestion[]
}

export type DesignDocWritePayload = {
  sections?: DocSection[]
  design_doc?: DesignDocDetail
  canonical_revision: string
  message?: string
  mode?: "canonical" | "suggestion"
  thread?: DesignDocThread
  comment?: DesignDocComment
  suggestion?: DesignDocSuggestion
  version?: DesignDocVersion
}

export type Pagination = { page: number; per_page: number; total: number; total_pages: number }

export type DesignDocInput = {
  title?: string
  markdown?: string
  visibility?: "private" | "public"
  state?: "draft" | "accepted" | "archived"
  change_summary?: string
  checkpoint?: boolean
  origin_chat_session_id?: number
  repository_ids?: number[]
  collaborator_user_ids?: number[]
  start_offset?: number
  end_offset?: number
  selected_markdown?: string
  base_revision?: string
}

export type ActionGuard = { action_account: number; action_doc_id?: number; action_revision?: string; record_revision?: string }

export function fetchDesignDocs(search = "") {
  return getJson<DesignDocsIndexPayload>(`/api/v1/app/design_docs${search}`)
}

export function updateDesignDocPreferences(input: { visible_columns?: string[] }, guard?: ActionGuard) {
  return patchJson<{ message: string; preferences: DesignDocsIndexPayload["preferences"] }>("/api/v1/app/design_docs/preferences", {
    ...guard,
    preferences: input
  })
}

export function fetchRepositoryDesignDocs(repositoryId: string | number, search = "") {
  return getJson<RepositoryDesignDocsPayload>(`/api/v1/app/repositories/${repositoryId}/design_docs${search}`)
}

export function fetchDesignDoc(id: string | number, guard?: ActionGuard) {
  const search = guard ? "?" + new URLSearchParams(Object.entries(guard).map(([key, value]) => [key, String(value)])) : ""
  return getJson<DesignDocDetailPayload>(`/api/v1/app/design_docs/${id}${search}`).then(hydrateSuggestionThreads)
}

export function fetchDesignDocPreview(id: string | number) {
  return getJson<DesignDocPreviewPayload>(`/api/v1/app/design_docs/${id}/preview`)
}

export function createDesignDoc(input: DesignDocInput, guard?: ActionGuard) {
  return postJson<DesignDocDetailPayload>("/api/v1/app/design_docs", { ...guard, design_doc: input })
}

export function updateDesignDoc(id: string | number, input: DesignDocInput, guard?: ActionGuard) {
  return patchJson<DesignDocWritePayload>(`/api/v1/app/design_docs/${id}`, { ...guard, design_doc: input })
}

export function createDesignDocComment(
  id: string | number,
  input: { body: string; start_offset?: number; end_offset?: number; selected_markdown?: string; selected_text?: string; thread_id?: number },
  guard?: ActionGuard
) {
  return postJson<DesignDocWritePayload>(`/api/v1/app/design_docs/${id}/comments`, { ...guard, comment: input })
}

export function createDesignDocSuggestion(
  id: string | number,
  input: {
    start_offset: number
    end_offset: number
    original_markdown: string
    proposed_markdown: string
    change_summary?: string
    selected_text?: string
    autosave?: boolean
  },
  guard?: ActionGuard
) {
  return postJson<DesignDocWritePayload>(`/api/v1/app/design_docs/${id}/suggestions`, { ...guard, suggestion: { ...input, change_type: "replace" } })
}

export function resolveDesignDocThread(id: string | number, threadId: string | number, guard?: ActionGuard) {
  return postJson<DesignDocWritePayload>(`/api/v1/app/design_docs/${id}/threads/${threadId}/resolve`, guard)
}

export function acceptDesignDocSuggestion(id: string | number, suggestionId: string | number, guard?: ActionGuard) {
  return postJson<DesignDocWritePayload>(`/api/v1/app/design_docs/${id}/suggestions/${suggestionId}/accept`, guard)
}

export function rejectDesignDocSuggestion(id: string | number, suggestionId: string | number, guard?: ActionGuard) {
  return postJson<DesignDocWritePayload>(`/api/v1/app/design_docs/${id}/suggestions/${suggestionId}/reject`, guard)
}

export function fetchDesignDocVersions(id: string | number, page = 1) {
  return getJson<DesignDocVersionsPayload>(`/api/v1/app/design_docs/${id}/versions${page > 1 ? "?page=" + page : ""}`)
}

export function fetchDesignDocVersionThreads(id: string | number, versionId: string | number) {
  return getJson<DesignDocVersionThreadsPayload>(`/api/v1/app/design_docs/${id}/versions/${versionId}/threads`).then(hydrateSuggestionThreads)
}

function hydrateSuggestionThreads<T extends DesignDocDetailPayload | DesignDocVersionThreadsPayload>(payload: T): T {
  const detail = "rendered_markdown" in payload.design_doc ? payload.design_doc : null
  const threads = detail?.threads ?? ("threads" in payload ? payload.threads : [])
  const suggestions = detail?.suggestions ?? ("suggestions" in payload ? payload.suggestions : undefined)
  if (!suggestions) return payload
  const byId = new Map(threads.map((thread) => [thread.id, thread]))
  const hydrated = suggestions.map((suggestion) => ({
    ...suggestion,
    thread: suggestion.thread_id === undefined ? suggestion.thread : suggestion.thread_id === null ? null : (byId.get(suggestion.thread_id) ?? null)
  }))
  if (detail) return { ...payload, design_doc: { ...detail, suggestions: hydrated } }
  return { ...payload, suggestions: hydrated }
}
