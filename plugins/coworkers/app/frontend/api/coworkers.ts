import { actionBinding } from "./actionBinding"
import { deleteJson, getJson, patchJson, postForm, postJson } from "@app/api/client"

export type CoworkerSummary = {
  id: number
  action_revision?: string
  name: string
  handle: string
  role_summary: string | null
  state: string
  accent_hex: string
  avatar_key: string | null
  avatar_url: string | null
  path: string
  built_in?: boolean
  chat_model?: string | null
  weekly_spend_usd?: number
}
/** The manufactured, informational Syrus entry: no id and no detail resource. */
export type BuiltInCoworkerSummary = Pick<CoworkerSummary, "name" | "handle" | "role_summary" | "state" | "accent_hex" | "avatar_key" | "avatar_url"> & {
  built_in: true
}
export type CoworkerDetail = CoworkerSummary & {
  chat_provider: string | null
  chat_model: string | null
  effective_model: string | null
  workspace_repo: string
  about: string | null
  chats: { id: number; link_id: number; role: "main" | "side"; title: string; path: string; unsaved_workspace: UnsavedWorkspace | null }[]
  grants: {
    capability: string
    approval_policy: string
    constraints: {
      confirm_paths?: string[]
      max_spawns_per_run?: number
      max_spawns_per_day?: number
      max_open_jobs?: number
      max_self_approvals_per_day?: number
      max_feedback_rounds_per_job?: number
      allow_sensitive_changes?: boolean
      mode?: "shadow" | "enabled"
    }
    scope?: unknown
  }[]
  job_autonomy_comparison: {
    actions: Record<string, { shadow_decisions: number; paired: number; agreed: number; disagreed: number; agreement_rate: number | null }>
    disagreements: { id: number; action: string; job_id: number | null; predicted_decision: string; operator_decision: string; created_at: string }[]
  }
  grant_catalog: {
    name: string
    label: string
    description: string
    default_policy: "queue" | "confirm" | "auto"
    maximum_policy: "off" | "queue" | "confirm" | "auto"
    tools: string[]
    scopeable: boolean
    scope_options?: { value: unknown; label: string }[]
    default_enabled: boolean
  }[]
  schedules: CoworkerSchedule[]
  available_chats: { id: number; title: string; rostered: boolean; implicit: boolean }[]
  message_traffic: {
    sent: number
    received: number
    window_days: number
    delivery_events: { status: "refused" | "rate_limited"; receiver_handle: string; reason: string; occurred_at: string }[]
  }
}
export type CoworkerEnvironmentPayload = {
  feature_enabled: boolean
  source: { repository: string; branch: string; path: string }
  environment: null | {
    environment_id: number
    state: string
    current_source_revision: null | { id: number; number: number; digest: string; state: string; captured_at: string }
    build_status: null | { request_id: number; state: string; attempts: number; error_code?: string; finished_at?: string }
    candidate_revision: null | { id: number; number: number; digest: string; state: string; captured_at: string }
    candidate_verification_summary: Record<string, unknown> | null
    active_digest: string | null
    retained_rollback_digests: { digest: string; revision_id: number; revision_number: number }[]
    compatibility: { status: string; current_runtime_abi?: number; revision_runtime_abi?: number; minimum_runtime_abi?: number; maximum_runtime_abi?: number }
    error_code: string | null
    updated_at: string
    publication_state: "published" | "awaiting_publication" | "not_published"
    verification_state: string | null
    current_base_digest: string | null
    latest_safe_findings: Record<string, unknown> | null
    main_chat_path: string | null
    revisions: {
      id: number
      number: number
      state: string
      source_digest: string
      image_digest?: string
      base_digest?: string
      runtime_abi?: number
      build_state?: string
      error_code?: string
      rollback_eligible: boolean
      created_at: string
    }[]
    administrator?: {
      evidence: Record<string, Record<string, unknown>>
      actions: string[]
    }
  }
}
export type CoworkerConversation = {
  id: number
  title: string
  path: string
  main: boolean
  preview: string | null
  last_activity_at: string
  created_at: string
  archived: boolean
  unread: boolean
  active_work: boolean
  title_match: boolean
  match_count: number
  match: { message_id: number; snippet: string } | null
}
export type CoworkerConversationIndex = {
  main_chat: CoworkerConversation | null
  side_chats: CoworkerConversation[]
  result_count: number
  result_count_exact: boolean
  next_cursor: string | null
  filter: Record<string, unknown>
  filter_schema: import("@app/components/FilterBar").FilterSchemaField[]
  sort: "last_activity" | "title" | "created_at"
}
export type UnsavedWorkspace = {
  branch: string
  path: string
  last_error: string
  failure_kind: "transient" | "permanent"
  operation: "chat_branch" | "home_branch"
  first_failed_at: string
  last_failed_at: string
  attempt_count: number
  retry_exhausted: boolean
}
export type CoworkerSchedule = {
  id: number
  name: string
  prompt: string
  kind: "cron" | "one_shot"
  state: string
  schedule_input: string | null
  schedule_explanation: string | null
  fire_at: string | null
  next_fire_at: string | null
  last_fired_at: string | null
  after_run: "wake" | "quiet"
  system_key: string | null
  last_journaled_on: string | null
  last_system_result: string | null
  last_system_result_reason: string | null
  journaling_overdue: boolean
  latest_result: {
    occurred_at: string | null
    target_date: string | null
    outcome: string
    reason: string | null
    job: { id: number; slug: string; path: string } | null
    job_needed: boolean | null
  }
}
export type CoworkerActivityPayload = {
  spend: { week_usd: number; total_usd: number }
  jobs: {
    id: number
    slug: string
    title: string
    goal_summary: string
    path: string
    state: string
    source: string | null
    schedule_name: string | null
    created_at: string
    started_at: string | null
    finished_at: string | null
    duration_seconds: number | null
    tool_calls_count: number
    cost_usd: number
    outcome_reason: string | null
    attempts: {
      id: number
      slug: string
      path: string
      state: string
      started_at: string | null
      finished_at: string | null
      duration_seconds: number | null
      failure_reason: string | null
      tool_calls_count: number
      cost_usd: number
      runs: {
        id: number
        slug: string
        path: string
        state: string
        started_at: string | null
        finished_at: string | null
        duration_seconds: number | null
        tool_calls_count: number
        cost_usd: number
      }[]
    }[]
  }[]
  side_chats: { id: number; title: string | null; path: string; cost_usd: number }[]
  next_cursors: { jobs: string | null; side_chats: string | null }
  filtered: boolean
  message_traffic: CoworkerDetail["message_traffic"]
}
export type CoworkerApproval = {
  id: number
  tool_name: string
  tool_input: Record<string, unknown>
  run_id: number | null
  chat_id: number
  created_at: string
  state: string
  actor: {
    name: string
    handle: string
    avatar_key: string | null
    avatar_url: string | null
    accent_hex: string | null
  }
}
export type CoworkerAutonomyPayload = {
  actions: {
    id: number
    action: "propose_job" | "approve_job" | "submit_chat_feedback" | "close_job" | "cancel_job" | "retry_job"
    occurred_at: string
    rule_id: number
    evidence: Record<string, unknown>
    guardrail_outcomes: Record<string, { passed: boolean; reason?: string } & Record<string, unknown>>
    job: { id: number; slug: string; title: string; path: string; state: string; held: boolean } | null
    hold_available: boolean
  }[]
  digest: Record<string, number>
  autonomy_enabled: boolean
}
export type CoworkerModelOptions = {
  provider: string
  provider_label: string
  models: { id: string; label: string }[]
}
export type ProvisioningAttempt = {
  id: number
  handle: string
  branch: string
  state: string
  retry_count: number
  last_error: string | null
  acknowledged_at: string | null
}
export type CoworkerWorkspacePayload = {
  remote: string
  branch: string
  files: { path: string; type: string; size: number | null; extension: string; area: string }[]
  results: {
    path: string
    type: string
    size: number | null
    extension: string
    area: string
    binary?: boolean
    truncated?: boolean
    snippet: string | null
    highlights: { start: number; length: number }[]
    last_modified_at: string | null
  }[]
  total: number
  page_start: number
  page_end: number
  previous_cursor: string | null
  next_cursor: string | null
  incomplete_reasons: string[]
  partial: boolean
  selected_file: { path: string; content: string; truncated: boolean; binary: boolean } | null
  conflicts: { branch: string; files: string[]; detail: string | null }[]
  branch_counts: { home: number | null; chat: number | null; run: number | null }
}

export const fetchCoworkers = () =>
  getJson<{
    coworkers: CoworkerSummary[]
    syrus: BuiltInCoworkerSummary
    provisioning_attempts: ProvisioningAttempt[]
  }>("/api/v1/app/coworkers")
export const fetchCoworkerOptions = () =>
  getJson<{
    accent_hexes: string[]
    model_options: CoworkerModelOptions[]
    grant_catalog: CoworkerDetail["grant_catalog"]
  }>("/api/v1/app/coworkers/options")
export const retryProvisioningCleanup = (id: number) =>
  postJson(`/api/v1/app/coworkers/provisioning_attempts/${id}/retry` + actionBinding("retry_provisioning_cleanup"))
export const acknowledgeProvisioningCleanup = (id: number) =>
  postJson(`/api/v1/app/coworkers/provisioning_attempts/${id}/acknowledge` + actionBinding("acknowledge_provisioning_cleanup"))
export function fetchCoworker(id: string) {
  return getJson<{ coworker: CoworkerSummary & Pick<CoworkerDetail, "chat_provider" | "chat_model" | "effective_model" | "workspace_repo" | "about"> }>(
    `/api/v1/app/coworkers/${id}`
  )
}
export function fetchCoworkerTab(id: string, tab: "chats" | "capabilities" | "schedules") {
  return getJson<Partial<CoworkerDetail>>(`/api/v1/app/coworkers/${id}/${tab}`)
}
export function fetchCoworkerConversationIndex(id: string, search = "") {
  return getJson<CoworkerConversationIndex>(`/api/v1/app/coworkers/${id}/conversation_index${search}`)
}
export const renameCoworkerConversation = (chatId: number, title: string) => patchJson(`/api/v1/app/chats/${chatId}/rename`, { name: title })
export const archiveCoworkerConversation = (chatId: number, archived: boolean) => patchJson(`/api/v1/app/chats/${chatId}/${archived ? "unhide" : "hide"}`)
export const deleteCoworkerConversation = (chatId: number) => deleteJson(`/api/v1/app/chats/${chatId}`)
export function fetchCoworkerWorkspace(id: string, search: string) {
  return getJson<CoworkerWorkspacePayload>(`/api/v1/app/coworkers/${id}/workspace${search}`)
}
export const retryCoworkerWorkspaceSave = (id: string, chatLinkId: number) => postJson(`/api/v1/app/coworkers/${id}/workspace/retry`, { chat_id: chatLinkId })
export const fetchCoworkerEnvironment = (id: string) => getJson<CoworkerEnvironmentPayload>(`/api/v1/app/coworkers/${id}/environment`)
export const invokeCoworkerEnvironmentAction = (coworkerId: string, actionKey: string, revisionId: number | undefined, reason: string) =>
  postJson<{ ok: boolean; message: string }>(`/api/v1/app/coworkers/${coworkerId}/environment/actions` + actionBinding("environment_action"), {
    action_key: actionKey,
    reason,
    payload: { revision_id: revisionId }
  })
export function fetchCoworkerActivity(id: string, search = "", cursors?: { jobs?: string | null; sideChats?: string | null }) {
  const query = new URLSearchParams(search)
  query.delete("tab")
  if (cursors) {
    query.set("jobs_cursor", cursors.jobs || "")
    query.set("side_chats_cursor", cursors.sideChats || "")
  }
  return getJson<CoworkerActivityPayload>(`/api/v1/app/coworkers/${id}/activity${query.size ? `?${query}` : ""}`)
}
export function fetchCoworkerApprovals(id: string) {
  return getJson<{ approvals: CoworkerApproval[] }>(`/api/v1/app/coworkers/${id}/approvals`)
}
export const decideCoworkerApproval = (coworkerId: string, approvalId: number, decision: "approve" | "reject") =>
  postJson<{ approval: CoworkerApproval }>(`/api/v1/app/coworkers/${coworkerId}/approvals/${approvalId}/${decision}` + actionBinding(decision))
export const fetchCoworkerAutonomy = (id: string) => getJson<CoworkerAutonomyPayload>(`/api/v1/app/coworkers/${id}/autonomy`)
export const disableCoworkerAutonomy = (id: string) => postJson<{ revoked: number }>(`/api/v1/app/coworkers/${id}/autonomy/disable`)
export const holdAutonomousJob = (jobId: number) => postJson(`/api/v1/app/jobs/${jobId}/pause`)
export function createCoworkerSchedule(
  id: string,
  schedule: { name: string; prompt: string; kind: string; schedule_input?: string; fire_at?: string; after_run: "wake" | "quiet" }
) {
  return postJson<{ schedule: CoworkerSchedule }>(`/api/v1/app/coworkers/${id}/schedules` + actionBinding("create_schedule"), { schedule })
}
export const updateCoworkerSchedule = (
  coworkerId: string,
  scheduleId: number,
  schedule: { schedule_input?: string; name?: string; prompt?: string; fire_at?: string; after_run?: "wake" | "quiet" }
) => patchJson<{ schedule: CoworkerSchedule }>(`/api/v1/app/coworkers/${coworkerId}/schedules/${scheduleId}` + actionBinding("update_schedule"), { schedule })
export const commandCoworkerSchedule = (coworkerId: string, scheduleId: number, command: "pause" | "resume" | "fire_now") =>
  postJson<{ schedule: CoworkerSchedule; fired?: boolean; reason?: string | null; job_id?: number | null }>(
    `/api/v1/app/coworkers/${coworkerId}/schedules/${scheduleId}/${command}`
  )
export function createCoworker(form: FormData) {
  return postForm<{ coworker: CoworkerDetail; redirect_to: string }>("/api/v1/app/coworkers" + actionBinding("create"), form)
}
export function updateCoworker(id: string, attributes: Record<string, string | null>) {
  return patchJson<{ coworker: CoworkerDetail }>(`/api/v1/app/coworkers/${id}` + actionBinding("update"), attributes)
}
export function archiveCoworker(id: string) {
  return deleteJson<{ coworker: CoworkerDetail }>(`/api/v1/app/coworkers/${id}`)
}
export const restoreCoworker = (id: string) => postJson<{ coworker: CoworkerDetail }>(`/api/v1/app/coworkers/${id}/restore`)
export function createSideChat(id: number) {
  return postJson<{ chat_path: string }>(`/api/v1/app/coworkers/${id}/chats`)
}
export const testCoworkerRemote = (workspaceRepo: string) =>
  postJson<{ message: string }>("/api/v1/app/coworkers/test_remote", { workspace_repo: workspaceRepo })
export const addCoworkerToChat = (coworkerId: number, chatId: number) => postJson(`/api/v1/app/chats/${chatId}/agents/${coworkerId}`)
export const removeCoworkerFromChat = (coworkerId: number, chatId: number) => deleteJson(`/api/v1/app/chats/${chatId}/agents/${coworkerId}`)
export const updateCoworkerGrant = (
  id: string,
  capability: string,
  approvalPolicy: string,
  constraints: Record<string, unknown>,
  confirmed = false,
  scope?: unknown
) =>
  patchJson<void>(`/api/v1/app/coworkers/${id}/grants` + actionBinding("update_grant"), {
    capability,
    approval_policy: approvalPolicy,
    constraints,
    confirmed,
    ...(scope === undefined ? {} : { scope })
  })
