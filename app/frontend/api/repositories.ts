import type { WorkStatusPayload } from "../lib/workStatus"
import { ApiError, getJson, patchJson, postJson } from "./client"
import type { SetupStatusPayload } from "./setup"
import type { JobRetryState, PreviewEnvironmentRecord } from "./jobs"
import type { ProviderAvailability, ProviderFailover } from "./providerAvailability"
import type { ProviderRoutingInheritedContext, ProviderRoutingOptions, ProviderRoutingRule } from "./providerRoutingRules"
import type { AdminSmartFolder } from "./adminSmartFolders"
import type { FilterSchemaField } from "../components/filterBar/types"

// When a pull request's CI checks may hold a Job out of the landing queue.
// "none" keeps them advisory: still polled and displayed, still feeding target
// health and main-branch repair, but never a gate.
export type PrCheckGate = "all" | "own_only" | "none"

export type RepositoryEpicDependencyPolicy = "linear"

export type RepositoryReviewPolicy = "self" | "two_person" | "final_say"

export type RepositoryRow = {
  id: number
  slug: string
  owner: string
  name: string
  owner_email: string
  default_branch: string
  upstream_owner: string | null
  upstream_name: string | null
  upstream_default_branch: string | null
  upstream_slug: string | null
  trigger_label: string
  polling_enabled: boolean
  archived: boolean
  main_health: string
  open_jobs_count: number
  last_job_activity_at: string | null
  epic_dependency_policy: RepositoryEpicDependencyPolicy
  last_poll_status: string | null
  last_poll_started_at: string | null
  last_poll_error: string | null
  poll_issue_errors?: RepositoryPollIssueError[]
  can_edit: boolean
}

export type RepositoryConfigIssue = {
  id: number
  kind: "base_branch_missing" | "invalid_configuration"
  state: string
  evidence: { branch?: string; note?: string }
  detected_at: string | null
  last_probed_at: string | null
  last_probe_code: string | null
}

export type RepositoriesPayload = {
  active_repositories: RepositoryRow[]
  archived_repositories: RepositoryRow[]
  new_repository_path: string
  setup?: SetupStatusPayload
  smart_folders: AdminSmartFolder[]
  active_smart_folder_id: number | null
  filter: Record<string, unknown>
  filter_schema: FilterSchemaField[]
  message?: string | null
}

export type RepositoryFormRecord = {
  action_revision?: string
  id: number | null
  owner: string
  name: string
  slug: string | null
  default_branch: string
  upstream_owner: string
  upstream_name: string
  upstream_default_branch: string
  trigger_label: string
  polling_enabled: boolean
  prepare_enabled: boolean
  pr_cost_footer_enabled: boolean
  auto_merge_enabled: boolean
  trust_clean_rebase_grade: boolean
  landing_concurrency: number
  pr_check_gate: PrCheckGate
  known_flaky_failure_dismissal_enabled: boolean
  known_flaky_failure_min_score: number | null
  isolated_repro_dismissal_enabled: boolean
  ci_repair_enabled: boolean
  main_branch_health_enabled: boolean
  main_branch_repair_enabled: boolean
  main_branch_repair_blocks_work: boolean
  main_branch_repair_auto_approve: boolean
  treat_grader_timeouts_as_failures: boolean
  fork_syncable: boolean
  fork_auto_sync_enabled: boolean
  external_pr_ingestion_enabled: boolean
  distributed_workflow_dag_enabled: boolean
  question_eagerness: import("../components/QuestionEagernessFields").QuestionEagerness | null
  question_answer_timeout_seconds: number | null
  auto_approve_mode: string
  feedback_policy: string
  review_policy: RepositoryReviewPolicy
  epic_dependency_policy: RepositoryEpicDependencyPolicy
  github_owner_id: number | null
  github_repository_id: number | null
  repository_path: string | null
  archived: boolean
  archived_at: string | null
}

export type RepositoryProviderOption = {
  value: string
  label: string
  models?: Array<{
    id: string
    label: string
  }>
}

export type RepositoryAutoApproveMode = {
  value: string
  label: string
  preview: string
}

export type InsightScheduleConfigRecord = {
  enabled: boolean
  min_jobs_since_last_run: number
  max_jobs_since_last_run: number
}

export type InsightScheduleConfigInput = {
  enabled: boolean
  min_jobs_since_last_run: number
  max_jobs_since_last_run: number
}

export type RepositoryFormPayload = {
  repository: RepositoryFormRecord
  user_agent_provider_label: string
  provider_routing_rules: ProviderRoutingRule[]
  inherited_provider_routing_context?: ProviderRoutingInheritedContext[]
  provider_routing_options: ProviderRoutingOptions
  ui_settings?: import("../pluginUiSlots").UiSlotPanel[]
  input_source_types: InputSourceType[]
  auto_approve_modes: RepositoryAutoApproveMode[]
  repositories_path: string
  app_archive_repository_path: string | null
  app_unarchive_repository_path: string | null
  agent_insights_enabled?: boolean
  insight_schedule_config?: InsightScheduleConfigRecord
}

export type RepositoryInput = {
  owner: string
  name: string
  default_branch: string
  upstream_owner: string
  upstream_name: string
  upstream_default_branch: string
  trigger_label: string
  polling_enabled: boolean
  prepare_enabled: boolean
  pr_cost_footer_enabled: boolean
  auto_merge_enabled: boolean
  trust_clean_rebase_grade: boolean
  landing_concurrency: number
  pr_check_gate: PrCheckGate
  known_flaky_failure_dismissal_enabled: boolean
  known_flaky_failure_min_score: number | null
  isolated_repro_dismissal_enabled: boolean
  ci_repair_enabled: boolean
  main_branch_health_enabled: boolean
  main_branch_repair_enabled: boolean
  main_branch_repair_blocks_work: boolean
  main_branch_repair_auto_approve: boolean
  treat_grader_timeouts_as_failures: boolean
  fork_auto_sync_enabled: boolean
  external_pr_ingestion_enabled: boolean
  distributed_workflow_dag_enabled: boolean
  auto_approve_mode: string
  feedback_policy: string
  review_policy: RepositoryReviewPolicy
  epic_dependency_policy: RepositoryEpicDependencyPolicy
  github_owner_id: string
  github_repository_id: string
  question_eagerness: import("../components/QuestionEagernessFields").QuestionEagerness | null
  question_answer_timeout_seconds: number | null
}

export type RepositoryCredentialStatus = {
  mode: "app" | "pat"
  label: string
  installation_account: string | null
  github_app_registered: boolean
  install_url: string | null
  generic_install_url?: string | null
  register_path: string | null
  previous_installation_removed: boolean
  missing_github_ids: boolean
}

export type RepositorySavedPayload = {
  id: number
  message: string
  redirect_to: string
  credential_status: RepositoryCredentialStatus
}

export type RepositoryReadinessPayload = {
  readiness: {
    status: "ready" | "ready_with_warnings" | "needs_configuration" | "incompatible"
    summary: string
    revision: string | null
    repository_size_bytes: number | null
    file_count: number | null
    checks: Array<{ key: string; level: "pass" | "warning" | "block"; message: string }>
    prepare_commands: string[]
    grader_commands: string[]
    required_capabilities: Record<string, string[]>
    execution_scopes: Array<{
      key: string
      label: string
      command: string | null
      capabilities: Record<string, string[]>
      queue_name: string
      worker_available: boolean
    }>
    execution_probe?: RepositoryExecutionProbe | null
  }
}

export type RepositoryExecutionProbe = {
  id: number
  status: "queued" | "running" | "succeeded" | "warning" | "failed" | "blocked"
  revision: string | null
  warning_override: boolean
  started_at: string | null
  completed_at: string | null
  result: {
    summary?: string
    duration_s?: number
    disk_growth_bytes?: number
    cleanup?: string
    missing_executables?: string[]
    missing_services?: string[]
    commands?: Array<{ kind: string; command: string; success: boolean; required: boolean; output_tail?: string; could_not_start?: boolean }>
  }
}

export function fetchRepositoryReadiness(id: number | string) {
  return getJson<RepositoryReadinessPayload>(`/api/v1/app/repositories/${id}/readiness`)
}

export function fetchRepositoryReadinessSummary(id: number | string) {
  return getJson<{ readiness: Pick<RepositoryReadinessPayload["readiness"], "status" | "summary" | "revision"> }>(
    `/api/v1/app/repositories/${id}/readiness?view=summary`
  )
}

export function fetchRepositoryReadinessProbe(id: number | string) {
  return getJson<{ execution_probe: RepositoryExecutionProbe | null }>(`/api/v1/app/repositories/${id}/readiness_probe`)
}

export function startRepositoryReadinessProbe(id: number | string) {
  return postJson<{ id: number; status: RepositoryExecutionProbe["status"] }>(`/api/v1/app/repositories/${id}/readiness_probe`, {})
}

export function overrideRepositoryReadinessProbe(id: number | string, probeId: number) {
  return postJson<{ id: number; status: RepositoryExecutionProbe["status"] }>(`/api/v1/app/repositories/${id}/override_readiness_probe`, { probe_id: probeId })
}

export type GitHubOwnersPayload = {
  user?: string
  orgs?: string[]
  error?: string
}

export type GitHubRepositoryOption = {
  name: string
  github_repository_id: number | null
  github_owner_id: number | null
  fork?: boolean
  parent_full_name?: string | null
  parent_default_branch?: string | null
}

export type GitHubRepositoriesPayload = {
  repos?: Array<string | GitHubRepositoryOption>
  error?: string
}

export type GitHubBranchesPayload = {
  branches?: string[]
  default_branch?: string
  error?: string
}

export type UiSlotPanel = {
  id: string
  component: string
  order: number
}

export type RepositoryDetailPayload = {
  can_manage_access?: boolean
  can_write?: boolean
  ui_panels?: UiSlotPanel[]
  message?: string | null
  repository: RepositoryDetailRecord
  syrus_yml?: RepositorySyrusYmlSummary
  counts: {
    running: number
    queued: number
    failed_7d: number
  }
  health_history?: RepositoryHealthHistory
  cognitive_debt?: RepositoryCognitiveDebtPayload
  delivery?: RepositoryDeliveryPayload | null
  recommended_actions?: RepositoryFeatureRecommendation[]
  config_issues?: RepositoryConfigIssue[]
  provider_retry_status: {
    agent_provider: string
    agent_provider_label: string
    provider_circuit: {
      provider: string
      open: boolean
      reason: string | null
      retry_after: string | null
      failure_count: number
      job_count: number
      signature: string | null
    }
  }
  can_edit: boolean
  can_release_triage_jobs: boolean
  needs_triage_count: number
  needs_triage_jobs: RepositoryNeedsTriageJob[]
  credential_status: RepositoryCredentialStatus
  jobs: RepositoryDetailJob[]
  pagination: {
    page: number
    per_page: number
    total_jobs: number
    total_pages: number
    first_item: number
    last_item: number
    previous_path: string | null
    next_path: string | null
  }
  preview: PreviewEnvironmentRecord | null
  paths: {
    new_job_path: string
    new_repository_skill_job_path: string
    edit_repository_path: string
    app_poll_repository_path: string
    app_archive_repository_path: string
    app_release_needs_triage_job_repository_path: string
    app_resume_landing_repository_path: string
    app_run_main_branch_graders_repository_path: string
    app_repair_main_branch_repository_path: string
    app_check_ci_now_repository_path: string
    app_ref_movement_actions_repository_path?: string | null
    repositories_path: string
    repository_documents_path: string
    repository_scheduled_tasks_path: string
    app_run_insight_analysis_repository_path?: string
    repository_insights_path?: string
    app_flaky_tests_path: string
    app_preview_path: string
    app_preview_logs_path: string
  }
  agent_insights_enabled?: boolean
  active_insight_job?: {
    id: number
    slug: string
    state: string
    job_path: string
  } | null
  insight_schedule_config?: InsightScheduleConfigRecord
}

export type RepositorySyrusYmlSummary = {
  deploy_configured?: boolean
  source: string
  note: string | null
  present: boolean
  prepare_commands_count: number
  graders_count: number
  required_graders_count: number
  formatter_mode: string
  generated_steps_count: number
  visual_review_mode: string
  adversarial_review_rounds: number | null
  security_review_rounds: number | null
  security_review_criteria: string[]
  coverage_configured: boolean
  delivery_tracks_count: number
  merge_train_failure_policy: string[] | null
}

export type RepositoryCognitiveDebtPayload = {
  generated_at: string
  target_sha: string
  proxy_notice: string
  projection_notice: string | null
  unsupported_projection_count: number
  empty: boolean
  summary: RepositoryCognitiveDebtRollup
  subsystems: RepositoryCognitiveDebtRollup[]
  files: RepositoryCognitiveDebtRollup[]
  review_queue: RepositoryCognitiveDebtQueueItem[]
}

export type RepositoryCognitiveDebtRollup = {
  key: string
  line_count: number
  covered_count: number
  stale_count: number
  blind_count: number
  cognitive_coverage_pct: number | null
}

export type RepositoryCognitiveDebtQueueItem = {
  kind: "file"
  path: string
  risk_score: number
  coverage_state: string
  explanations: string[]
  rollup: RepositoryCognitiveDebtRollup
  signals: {
    churn: number
    test_coverage_pct: number | null
    unhealthy_target: boolean
    reliability: number | string | null
    unsupported_engagements: number
  }
  source: {
    github_url: string
    review_path: string | null
    latest_engagement: {
      source_type: string
      engagement_kind: string
      occurred_at: string
      start_line: number | null
      end_line: number | null
      projection_supported: boolean
    } | null
  }
}

export type RepositoryFeatureRecommendation = {
  id: string
  title: string
  body: string
  tone: "amber" | "blue" | "green" | "gray"
  category: string
  dismissal_key: string
  secondary_path: string | null
  cta: {
    label: string
    kind: "job" | "toggle" | "link"
    path: string
    method: "GET" | "POST"
    action_id?: string
  }
}

export type RepositoryRecommendationJobPayload = {
  message: string
  redirect_to: string
  job: {
    id: number
    slug: string
    state: string
    issue_title: string
    job_path: string
  }
}

export type RepositoryRecommendationTogglePayload = {
  message: string
  repository: Partial<RepositoryDetailRecord>
  recommended_actions: RepositoryFeatureRecommendation[]
}

export type RepositoryDetailRecord = {
  action_revision?: string
  id: number
  slug: string
  owner: string
  name: string
  default_branch: string
  upstream_owner: string | null
  upstream_name: string | null
  upstream_default_branch: string | null
  upstream_slug: string | null
  trigger_label: string
  polling_enabled: boolean
  archived: boolean
  effective_agent_provider: string | null
  effective_agent_provider_label: string
  epic_dependency_policy: RepositoryEpicDependencyPolicy
  github_url: string
  created_at: string
  owner_user: RepositoryOwnerUser
  github_rate_limit: {
    remaining: number
    limit: number
    resource: string
    observed_at: string
  } | null
  ci_health: string
  grader_health: string
  main_health: string
  landing_paused: boolean
  ci_repair_enabled: boolean
  main_branch_health_enabled: boolean
  main_branch_repair_enabled: boolean
  main_branch_repair_blocks_work: boolean
  main_branch_repair_auto_approve: boolean
  treat_grader_timeouts_as_failures: boolean
  last_health_checked_sha: string | null
  poll_issue_errors?: RepositoryPollIssueError[]
}

export type RepositoryPollIssueError = {
  issue_number: number | string
  issue_title: string
  error_class: string
  error_message: string
  recorded_at: string
  failure_count?: number
  retry_limit?: number
  retry_exhausted?: boolean
  next_retry_at?: string | null
}

export type RepositoryDeliveryTrack = {
  name: string
  branch: string
  is_default: boolean
  review_grade_phase: string
  landing_grade_phase: string
  branch_health_grade_phase: string
  health: string | null
  queue_length: number
  last_promotion: RepositoryDeliveryRefMovementSummary | null
  last_hotfix_sync: RepositoryDeliveryRefMovementSummary | null
}

export type RepositoryDeliveryRefMovementSummary = {
  workflow_id: number
  finished_at: string | null
  source_ref: string | null
  target_ref: string | null
}

export type RepositoryDeliveryRefMovementAction = {
  name: string
  enabled: boolean
  mode: string | null
  grade_phases: string[]
  available: boolean
  blocked_reason: string | null
}

export type RepositoryDeliveryRefMovementWorkflow = {
  id: number
  trigger_kind: "promotion" | "hotfix_sync" | "upstream_export"
  state: string
  job_id: number
  job_slug: string
  source_ref: string | null
  target_ref: string | null
  target_repository_slug: string | null
  pr_number: number | null
  pr_state: string | null
  created_at: string | null
  finished_at: string | null
  job_path: string
  workflow_path: string
}

export type RepositoryDeliveryPrIngestion = {
  job_id: number
  job_slug: string
  job_path: string
  pr_number: number | null
  classification: string
  ingest_mode: string | null
  source_repo_slug: string | null
  created_at: string | null
}

export type RepositoryDeliveryPayload = {
  tracks: RepositoryDeliveryTrack[]
  ref_movement_actions: RepositoryDeliveryRefMovementAction[]
  recent_ref_movement_workflows: RepositoryDeliveryRefMovementWorkflow[]
  recent_pr_ingestions: RepositoryDeliveryPrIngestion[]
}

export type RepositoryHealthCheckRecord = {
  id: number
  sha: string
  sha_url: string
  checked_at: string
  ci_health: string
  grader_health: string
  source: string
  ci_failed_checks: Array<{ name: string; url: string }>
  grader_failed_names: string[]
  workflow_path: string | null
}

export type RepositoryHealthHistory = {
  ci_health: string
  grader_health: string
  main_health: string
  landing_paused: boolean
  main_branch_health_enabled: boolean
  main_branch_repair_enabled: boolean
  main_branch_repair_blocks_work: boolean
  main_branch_repair_auto_approve: boolean
  treat_grader_timeouts_as_failures: boolean
  last_health_checked_sha: string | null
  ci_signal_current: boolean
  grader_signal_current: boolean
  current_health_pending: boolean
  current_ci_failed_checks: Array<{ name: string; url: string }>
  current_grader_failed_names: string[]
  main_branch_repair: RepositoryMainBranchRepairStatus
  records: RepositoryHealthCheckRecord[]
}

export type RepositoryMainBranchRepairStatus = {
  enabled: boolean
  failed_open_jobs_count: number
  max_open_failed_jobs: number
  blocked_reason: string | null
  can_request: boolean
  can_spawn: boolean
  blocking_job: {
    id: number
    slug: string
    state: string
    title: string
    job_path: string
  } | null
  failed_jobs: Array<{
    id: number
    slug: string
    state: string
    title: string
    job_path: string
  }>
}

export type RepositoryOwnerUser = {
  id: number
  display_name: string
  email_address: string
  admin: boolean
  profile_path?: string
}

export type RepositoryTab = {
  navigation?: import("../navigation/types").PageMetadata
  key: string
  label: string
  path: string
  badge?: number | string
}

export type RepositoryDetailJob = {
  work_status?: WorkStatusPayload
  id: number
  repository_slug: string
  state: string
  priority: string
  issue_number: number | null
  issue_title: string
  agent_provider: string | null
  provider_availability?: ProviderAvailability
  provider_failover?: ProviderFailover
  job_path: string
  source: {
    label: string
    path: string | null
    external: boolean
  }
  pr_number: number | null
  pr_url: string | null
  external_pr_number: number | null
  external_pr_url: string | null
  current_step_caption: string | null
  retry_state?: JobRetryState
  runs_count: number
  updated_at: string
}

export type RepositoryNeedsTriageJob = {
  id: number
  issue_title: string
  issue_number: number | null
  agent_provider: string | null
  provider_availability?: ProviderAvailability
  job_path: string
  source: {
    label: string
    path: string | null
    external: boolean
  }
  owner_user: RepositoryOwnerUser | null
  created_at: string
}

export function fetchRepositories(search = "") {
  return getJson<RepositoriesPayload>(`/api/v1/app/repositories${search}`)
}

function hydrateRepositoryJobs<T extends { jobs?: RepositoryDetailJob[]; provider_availability?: Record<string, ProviderAvailability> }>(payload: T): T {
  if (!payload.jobs) return payload

  return {
    ...payload,
    jobs: payload.jobs.map((job) => ({
      ...job,
      provider_availability: job.agent_provider ? payload.provider_availability?.[job.agent_provider] : undefined,
      job_path: `/jobs/${job.id}`,
      pr_url: job.pr_number ? `https://github.com/${job.repository_slug}/pull/${job.pr_number}` : null,
      external_pr_url: job.external_pr_number ? `https://github.com/${job.repository_slug}/pull/${job.external_pr_number}` : null
    }))
  } as T
}

export function fetchRepositoryDetail(id: string, search = "") {
  return getJson<RepositoryDetailPayload & { provider_availability?: Record<string, ProviderAvailability> }>(`/api/v1/app/repositories/${id}${search}`).then(
    hydrateRepositoryJobs
  )
}

export function fetchRepositoryJobs(id: string, search = "") {
  return getJson<Pick<RepositoryDetailPayload, "jobs" | "pagination"> & { provider_availability?: Record<string, ProviderAvailability> }>(
    `/api/v1/app/repositories/${id}/jobs${search}`
  )
    .then(hydrateRepositoryJobs)
    .then(({ jobs, pagination }) => ({ jobs, pagination }))
}

export function fetchRepositoryHealthHistory(id: string) {
  return getJson<Pick<RepositoryDetailPayload, "health_history">>(`/api/v1/app/repositories/${id}/health_history`).then(({ health_history }) => ({
    health_history
  }))
}

export function fetchRepositoryDelivery(id: string) {
  return getJson<Pick<RepositoryDetailPayload, "delivery">>(`/api/v1/app/repositories/${id}/delivery`).then(({ delivery }) => ({ delivery }))
}

export function fetchRepositorySyrusYml(id: string) {
  return getJson<Pick<RepositoryDetailPayload, "syrus_yml">>(`/api/v1/app/repositories/${id}/syrus_yml`).then(({ syrus_yml }) => ({ syrus_yml }))
}

// Fetched on its own rather than inside the detail payload: the rollup walks
// every diff review version in the repository, so inlining it delayed the
// whole page. See Api::V1::App::RepositoriesController#cognitive_debt.
export function fetchRepositoryCognitiveDebt(id: string, view?: "summary") {
  const suffix = view ? `?view=${view}` : ""
  return getJson<{ cognitive_debt?: RepositoryCognitiveDebtPayload }>(`/api/v1/app/repositories/${id}/cognitive_debt${suffix}`)
}

export function pollRepositoryDetail(path: string, page: number) {
  return postJson<{ message: string }>(path, { return_to: "detail", page })
}

export function releaseNeedsTriageRepositoryJob(path: string, jobId: number, page: number) {
  return postJson<{ message: string; needs_triage_count: number; released_job_id: number }>(path, { job_id: jobId, page })
}

export function resumeRepositoryLanding(path: string, page: number) {
  return postJson<{ message: string; landing_paused: false }>(path, { page })
}

export function runMainBranchGraders(path: string, page: number) {
  return postJson<{ message: string }>(path, { return_to: "detail", page })
}

export function repairMainBranch(path: string, page: number) {
  return postJson<{ message: string }>(path, { return_to: "detail", page })
}

export function checkCiNow(path: string, page: number) {
  return postJson<{ message: string }>(path, { return_to: "detail", page })
}

export function dispatchRepositoryRefMovementAction(path: string, actionName: string) {
  return postJson<{ message: string; ref_movement_action_id: number }>(path, { action_name: actionName })
}

export function runRepositoryRecommendation(path: string, page: number) {
  return postJson<RepositoryRecommendationTogglePayload | RepositoryRecommendationJobPayload>(path, { return_to: "detail", page })
}

export function archiveRepositoryFromPath(path: string) {
  return postJson<{ message: string }>(path)
}

export function unarchiveRepositoryFromPath(path: string) {
  return postJson<{ message: string }>(path)
}

export function fetchNewRepositoryForm() {
  return getJson<RepositoryFormPayload>("/api/v1/app/repositories/new")
}

export function fetchEditRepositoryForm(id: string) {
  return getJson<RepositoryFormPayload>(`/api/v1/app/repositories/${id}/edit`)
}

export function fetchRepositoryOwners(query = "") {
  const params = new URLSearchParams()
  if (query) params.set("q", query)
  const suffix = params.size > 0 ? `?${params}` : ""
  return getJson<GitHubOwnersPayload>(`/api/v1/app/repositories/owners${suffix}`).catch((error) =>
    githubSelectorFallback<GitHubOwnersPayload>(error, ["no_token", "unauthorized"])
  )
}

export function fetchRepositoryOptions(owner: string, ownerType: string, query = "") {
  const params = new URLSearchParams({ owner, owner_type: ownerType })
  if (query) params.set("q", query)
  return getJson<GitHubRepositoriesPayload>(`/api/v1/app/repositories/repos?${params}`).catch((error) =>
    githubSelectorFallback<GitHubRepositoriesPayload>(error, ["no_token", "not_found", "missing_params"])
  )
}

export function fetchRepositoryBranches(owner: string, name: string, query = "") {
  const params = new URLSearchParams({ owner, name })
  if (query) params.set("q", query)
  return getJson<GitHubBranchesPayload>(`/api/v1/app/repositories/branches?${params}`).catch((error) =>
    githubSelectorFallback<GitHubBranchesPayload>(error, ["not_found", "missing_params"])
  )
}

function githubSelectorFallback<T extends { error?: string }>(error: unknown, handledCodes: string[]): T {
  if (error instanceof ApiError && error.code && handledCodes.includes(error.code)) {
    return { error: error.code } as T
  }

  throw error
}

export function createRepository(values: RepositoryInput) {
  return postJson<RepositorySavedPayload>("/api/v1/app/repositories", { repository: values })
}

export type RepositoryFlakyTest = {
  suite_name: string
  name: string
  flakiness_score: number
  failed_count: number
  total_count: number
  avg_duration_ms: number | null
  last_seen_at: string | null
}

export type RepositoryFlakyTestsPayload = {
  repository_id: number
  lookback: number
  tests: RepositoryFlakyTest[]
}

export function fetchRepositoryFlakyTests(path: string) {
  return getJson<RepositoryFlakyTestsPayload>(path)
}

export function updateRepository(id: number, values: RepositoryInput) {
  return patchJson<RepositorySavedPayload>(`/api/v1/app/repositories/${id}`, { repository: values })
}

export type InputSourceSchemaField = {
  key: string
  type: "string" | "password" | "linear_team"
  required: boolean
  label: string
  scope: "config" | "credentials"
  depends_on?: string
}

export type InputSourceRecord = {
  id: number
  type: string
  type_key: string
  label: string
  polling_enabled: boolean
  values: Record<string, string | null>
  last_poll_started_at: string | null
  issues_ingested_count: number
}

export type InputSourceType = {
  type: string
  type_key: string
  label: string
  schema: InputSourceSchemaField[]
  source: InputSourceRecord | null
  path: string | null
}

export type InputSourcePayload = {
  input_source: InputSourceRecord | null
  message?: string | null
}

export type InputSourceInput = {
  polling_enabled: boolean
  values: Record<string, string>
}

export type LinearTeam = {
  id: string
  name: string
}

export type LinearTeamsPayload = {
  teams: LinearTeam[]
}

export function fetchInputSource(path: string) {
  return getJson<InputSourcePayload>(path)
}

export function saveInputSource(path: string, values: InputSourceInput) {
  return patchJson<InputSourcePayload>(path, { input_source: values })
}

export function fetchLinearTeams(apiKey: string) {
  return postJson<LinearTeamsPayload>("/api/v1/app/linear/teams", { api_key: apiKey })
}

export function syncFork(id: number) {
  return postJson<{ message?: string }>(`/api/v1/app/repositories/${id}/sync_fork`)
}

export function unarchiveRepository(id: number) {
  return postJson<{ message: string }>(`/api/v1/app/repositories/${id}/unarchive`)
}

export function runInsightAnalysis(path: string) {
  return postJson<RepositoryDetailPayload | RepositoriesPayload>(path)
}

export function fetchInsightScheduleConfig(id: number | string) {
  return getJson<InsightScheduleConfigRecord>(`/api/v1/app/repositories/${id}/insight_schedule_config`)
}

export function updateInsightScheduleConfig(id: number | string, values: InsightScheduleConfigInput) {
  return patchJson<{ message: string; config: InsightScheduleConfigRecord }>(`/api/v1/app/repositories/${id}/insight_schedule_config`, values)
}

export type RepositoryPreviewMode = "static" | "interactive" | "ask"

export type RepositoryPreviewPreference = {
  repository_id: number
  mode: RepositoryPreviewMode
  modes: RepositoryPreviewMode[]
}

// The signed-in user's own default for previewing this repository's HTML
// files. Per user and repository; nothing in the repository can set it.
export function fetchRepositoryPreviewPreference(repositoryId: number) {
  return getJson<RepositoryPreviewPreference>(`/api/v1/app/repositories/${repositoryId}/preview_preference`)
}

export function updateRepositoryPreviewPreference(repositoryId: number, mode: RepositoryPreviewMode) {
  return patchJson<RepositoryPreviewPreference>(`/api/v1/app/repositories/${repositoryId}/preview_preference`, { mode })
}
