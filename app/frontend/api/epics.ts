import type { EpicStage, JobStage, WorkStatusPayload } from "../lib/workStatus"
import { deleteJson, getJson, patchJson, postJson } from "./client"
import type { DashboardGraphEdge, DashboardGraphNode } from "./dashboard"
import type { BlockedReason } from "../lib/translateBlockedReason"
import type { JobDeploymentStage } from "./jobs"
import type { ProviderAvailability } from "./providerAvailability"
import type { RepositoryEpicDependencyPolicy } from "./repositories"
import type { GoalProvenance } from "./chats"
import type { Proposer } from "./proposers"

export type EpicRepositoryOption = {
  id: number
  slug: string
  epic_dependency_policy: RepositoryEpicDependencyPolicy
}

export type EpicSearchOption = {
  value: string | number
  label: string
}

export type EpicDependencyPolicy = "linear"

export type EpicDeploymentStage = {
  name: string
  label: string
  scope?: "repository"
  reached_count: number
  total: number
  reached_at: string | null
}

export type EpicFormRecord = {
  id: number | null
  title: string
  description: string
  owner_user_id: number | null
  owner_status: "mine" | "other_owned" | "unclaimed"
  owner_user: EpicOwnerUser | null
  repository_id: number | null
  github_issue_url: string
  epic_dependency_policy: EpicDependencyPolicy
  resolved_epic_dependency_policy: EpicDependencyPolicy | null
  goal_provenance?: GoalProvenance | null
  proposer?: Proposer | null
  epic_path: string | null
}

export type EpicOwnerUser = {
  id: number
  email_address: string
}

export type EpicFormPayload = {
  epic: EpicFormRecord
  repositories: EpicRepositoryOption[]
  dashboard_epics_path: string
}

export type EpicInput = {
  title: string
  description: string
  repository_id: string
  github_issue_url: string
  epic_dependency_policy: EpicDependencyPolicy
}

export type EpicSavedPayload = {
  message: string
  redirect_to: string
  epic: EpicFormRecord
}

export type EpicDetailRepository = {
  id: number
  slug: string
  repository_path: string
  epic_dependency_policy: RepositoryEpicDependencyPolicy
}

export type EpicOwner = {
  id: number
  email_address: string
}

export type EpicDetailRecord = {
  action_revision?: string
  id: number
  number: number
  display_number: string
  title: string
  description: string
  state: string
  landing: boolean
  work_status?: WorkStatusPayload<EpicStage>
  stuck: boolean
  startable: boolean
  can_unland: boolean
  execution_blocked_on: string[]
  owner: EpicOwner | null
  owned_by_current_user: boolean
  claimable: boolean
  claimed_at: string | null
  github_issue_url: string
  updated_at: string
  archived: boolean
  jobs_count: number
  epic_path: string
  owner_user_id: number | null
  owner_status: "mine" | "other_owned" | "unclaimed"
  owner_user: EpicOwnerUser | null
  repository: EpicDetailRepository
  max_commits_behind_base: number | null
  furthest_behind_job_id: number | null
  furthest_behind_job_path: string | null
  epic_dependency_policy: EpicDependencyPolicy
  resolved_epic_dependency_policy: EpicDependencyPolicy
  goal_provenance?: GoalProvenance | null
  proposer?: Proposer | null
}

export type EpicDetailSummary = {
  done_jobs_count: number
  total_jobs_count: number
  dependency_edge_count: number
  blocked: boolean
  blocked_reason: BlockedReason | null
  review_summary?: string | null
}

export type MergeTrainReconciliationStatus = {
  step_id: number
  state: string
  result: "no_changes" | "committed" | "failed" | "running" | null
  run_id: number | null
  head_sha: string | null
  diff_bytes: number
}

export type TrainRepair = { operation: "rebuild_train" | "eject_member"; job_id: number }

export type MergeTrainStatus = {
  repairs?: TrainRepair[]
  id: number
  state: string
  phase: "assembling" | "reconciling" | "grading" | "landing" | "failed" | "landed" | string
  branch: string | null
  member_count: number
  workflow_id: number | null
  workflow_state: string | null
  current_step_kind: string | null
  current_step_label: string | null
  reconciliation: MergeTrainReconciliationStatus | null
  failure_reason: string | null
}

export type EpicStateTransition = {
  label: string
  target_state: string
  confirm: string | null
}

export type EpicGraph = {
  empty: boolean
  node_count: number
  epic_dependency_count: number
  job_blocker_count: number
  initially_open: boolean
  nodes: DashboardGraphNode[]
  edges: DashboardGraphEdge[]
}

export type EpicDependencyRecord = {
  work_status?: WorkStatusPayload<EpicStage>
  epic_id: number
  title: string
  state: string
  url: string
}

export type EpicDetailJob = {
  work_status?: WorkStatusPayload
  id: number
  slug: string
  label: string
  title: string
  path: string
  state: string
  agent_provider?: string | null
  landed: boolean
  pr_number: number | null
  pr_url: string | null
  owner_user_id: number | null
  owner_user: EpicOwnerUser | null
  repository_slug: string
  deployment_stages?: JobDeploymentStage[]
}

export type EpicVersionRecord = {
  id: number
  created_at: string
  actor: EpicOwnerUser | { email_address: string }
  title_before: string | null
  title_after: string | null
  description_before: string | null
  description_after: string | null
}

export type EpicOriginChat = {
  chat_session_id: number
  message_id: number
}

export type EpicDetailPayload = {
  message?: string | null
  origin_chat?: EpicOriginChat | null
  merge_train_status?: MergeTrainStatus | null
  epic: EpicDetailRecord
  unland?: {
    available?: boolean
    state: "landed" | "in_progress" | "failed" | "reverted" | null
    rollback_job: { id: number; slug: string; state: string; path: string; pr_number: number | null; pr_url: string | null } | null
  }
  summary: EpicDetailSummary
  state_transitions: EpicStateTransition[]
  graph?: EpicGraph
  dependencies?: EpicDependencyRecord[]
  dependents?: EpicDependencyRecord[]
  deployment_stages?: EpicDeploymentStage[]
  jobs: EpicDetailJob[]
  provider_availability?: Record<string, ProviderAvailability>
  versions?: EpicVersionRecord[]
  paths: {
    dashboard_epics_path: string
    edit_epic_path: string
    app_state_path: string
    app_start_path: string
    app_archive_path: string
    app_claim_path: string
    app_unclaim_path: string
    app_reassign_path: string
    app_dependencies_path: string
    app_unland_path: string | null
  }
}

export type EpicMutationPayload = {
  message: string
  epic: Partial<EpicDetailRecord> & { id: number }
}

export type EpicPreviewPayload = {
  epic: Pick<EpicDetailRecord, "id" | "display_number" | "title" | "description" | "state" | "landing" | "work_status" | "jobs_count" | "epic_path">
  jobs: Array<Pick<EpicDetailJob, "id" | "title" | "state" | "work_status">>
  work_status_counts?: Partial<Record<JobStage, number>>
  state_counts: Record<string, number>
  deployment_stages?: EpicDeploymentStage[]
}

export type EpicUnlandPlan = {
  subject: string
  affected: string[]
  base_sha: string
  commits: string[]
  files: string[]
  dependents: string[]
  deployment_stages: Record<string, string[]>
  warnings: string[]
  graders: string[]
}

export type EpicUnlandResult = {
  message: string
  rollback_job_id: number
  rollback_job_slug: string
  rollback_job_path: string
}

export function fetchNewEpicForm() {
  return getJson<EpicFormPayload>("/api/v1/app/epics/new")
}

export function fetchEditEpicForm(id: string) {
  return getJson<EpicFormPayload>(`/api/v1/app/epics/${id}/edit`)
}

export function fetchEpicDetail(id: string, options: { signal?: AbortSignal } = {}) {
  return getJson<EpicDetailPayload>(`/api/v1/app/epics/${id}`, options)
}

export function fetchEpicPreview(id: string, options: { signal?: AbortSignal } = {}) {
  return getJson<EpicPreviewPayload>(`/api/v1/app/epics/${id}/preview`, options)
}

export function fetchEpicHistory(id: number, options: { signal?: AbortSignal } = {}) {
  return getJson<{ versions: EpicVersionRecord[] }>(`/api/v1/app/epics/${id}/history`, options)
}

export function fetchEpicDependencies(id: number, options: { signal?: AbortSignal } = {}) {
  return getJson<{ graph: EpicGraph; dependencies: EpicDependencyRecord[]; dependents: EpicDependencyRecord[] }>(
    `/api/v1/app/epics/${id}/dependencies`,
    options
  )
}

export function fetchEpicProviderAvailability(id: number, options: { signal?: AbortSignal } = {}) {
  return getJson<{ provider_availability: Record<string, ProviderAvailability> }>(`/api/v1/app/epics/${id}/provider_availability`, options)
}

export function searchEpicOptions(query: string, options: { signal?: AbortSignal } = {}) {
  const params = new URLSearchParams({ field: "epic_id", q: query })
  return getJson<{ options?: EpicSearchOption[] }>(`/api/v1/app/filters/fk_options?${params}`, options).then((payload) => payload.options || [])
}

export function createEpic(values: EpicInput, options: { start?: boolean } = {}) {
  return postJson<EpicSavedPayload>("/api/v1/app/epics", options.start ? { epic: values, start: true } : { epic: values })
}

export function updateEpic(id: number, values: EpicInput) {
  return patchJson<EpicSavedPayload>(`/api/v1/app/epics/${id}`, { epic: values })
}

export function updateEpicState(path: string, targetState: string) {
  return patchJson<EpicMutationPayload>(path, { target_state: targetState })
}

// Move an Epic straight to In Progress (override so a freshly-confirmed Epic
// in backlog/ready starts in one click). Used by the chat "Start" action.
export function startEpic(path: string) {
  return patchJson<EpicMutationPayload>(path, { target_state: "in_progress", override: true })
}

// Explicit "Start implementing" action (POST /api/v1/app/epics/:id/start):
// moves the Epic to In progress and dispatches its ready child Jobs.
export function startEpicImplementing(path: string) {
  return postJson<EpicMutationPayload>(path, {})
}

export function archiveEpic(path: string) {
  return patchJson<EpicMutationPayload>(path)
}

export function claimEpic(path: string) {
  return patchJson<EpicMutationPayload>(path)
}

export function unclaimEpic(path: string) {
  return patchJson<EpicMutationPayload>(path)
}

export function fetchEpicUnlandPlan(path: string) {
  return getJson<EpicUnlandPlan>(path)
}

export function startEpicUnland(path: string) {
  return postJson<EpicUnlandResult>(path, {})
}

export function addEpicDependency(path: string, dependsOnEpicId: number) {
  return postJson<EpicMutationPayload>(path, { depends_on_epic_id: dependsOnEpicId })
}

export type PickerEpicRecord = {
  id: number
  number: number
  title: string
  state: string
  repository_slug: string
}

export type PickerEpicsPayload = {
  count: number
  epics: PickerEpicRecord[]
}

export function fetchPickerEpics(params: { repo?: string; limit?: number } = {}) {
  const searchParams = new URLSearchParams({ compact: "picker" })
  if (params.repo) searchParams.set("repo", params.repo)
  searchParams.set("limit", String(params.limit ?? 50))
  return getJson<PickerEpicsPayload>(`/api/v1/app/epics?${searchParams}`)
}

export function removeEpicDependency(path: string, dependsOnEpicId: number) {
  return deleteJson<EpicMutationPayload>(`${path}/${dependsOnEpicId}`)
}
