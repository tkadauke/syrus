import type { WorkStatusPayload } from "../lib/workStatus"
import { ApiError, deleteJson, getJson, getJsonWithEtag, patchJson, postForm, postJson } from "./client"
import type { BlockedReason } from "../lib/translateBlockedReason"
import type { MergeTrainStatus } from "./epics"
import type { PermissionRequest } from "./permissionRequests"
import type { ProviderAvailability, ProviderFailover } from "./providerAvailability"
import type {
  ProviderRoutingCandidate,
  ProviderRoutingConditions,
  ProviderRoutingInheritedContext,
  ProviderRoutingOptions,
  ProviderRoutingRule
} from "./providerRoutingRules"
import type { AdmissionBreakdown, StartBlockedDetails } from "../types/startBlocked"
import type { TypedArtifact } from "./artifacts"
import type { GoalProvenance } from "./chats"
import type { Proposer } from "./proposers"
import { checkApiVersion } from "./version"

export function isApprovalRetryableError(error: unknown): error is ApiError {
  return error instanceof ApiError && error.code === "approval_retryable"
}

export type JobRepository = {
  id: number
  slug: string
  owner: string
  name: string
  default_branch: string
  review_policy: "self" | "two_person" | "final_say"
  feedback_policy: "auto" | "confirm"
  main_health: string
  landing_paused: boolean
  main_branch_repair_blocks_work: boolean
  repository_path: string
  edit_repository_path: string
}

export type PendingFeedbackComment = {
  id: number
  github_handle: string | null
  attributed_to: "member" | "external"
  pr_type: string
  comment_kind: string
  body: string | null
  comment_created_at: string | null
  handling_state?: "pending" | "active" | "failed" | "handled" | "ignored"
  handling_workflow_id?: number | null
  handling_failed_at?: string | null
  handling_failure_reason?: string | null
  retryable?: boolean
}

export type JobEpic = {
  id: number
  number: number
  display_number: string
  title: string
  state: string
  epic_path: string
}

export type JobRetryState = {
  classification: string | null
  classification_label: string
  retryable: boolean
  next_auto_retry_at: string | null
  retry_attempt_count: number
  retry_budget_remaining: number
  retry_budget: number
  auto_retry_exhausted: boolean
  provider_circuit_open: boolean
  retry_delayed_until: string | null
  retry_delay_reason: string | null
  state_label: string
}

export type JobDeliveryStatus =
  | "waiting_for_local_approval"
  | "approved_for_local_landing"
  | "waiting_for_upstream_approval"
  | "waiting_for_promotion"
  | "syncing_hotfix"
  | "upstream_merged"
  | "upstream_closed_without_merge"
  | "delivery_needs_attention"

export type JobRollbackReference = {
  id: number
  slug: string
  title: string | null
  state: string
  path: string
  closure_reason?: string | null
  pr_number?: number | null
  pr_url?: string | null
}

export type JobRecord = {
  id: number
  entity_revision?: number
  kind: string
  investigation: boolean
  state: string
  summary_state: string
  work_status?: WorkStatusPayload
  priority: string
  validity: string
  triaging_reason?: string | null
  triaging_uncertainty_reason?: string | null
  planned_execution?: {
    project_label?: string | null
    target_label?: string | null
    capabilities?: Record<string, string[] | null | undefined> | null
    source?: string | null
  }
  planned_execution_override?: {
    eligible: boolean
    refusal_reason?: string | null
    current_profile?: string | null
    profiles: Array<{ name: string; label: string; capabilities: Record<string, string[]> }>
    worker_availability: Record<string, boolean | null>
    latest_audit?: { actor: string; reason: string; provenance: string; created_at: string } | null
  }
  placement_recommendation?: {
    profile: string
    label: string
    capabilities: Record<string, string[]>
    explanation?: string | null
    confidence?: number | null
    provenance: string
    status?: string | null
    compatible_worker_available?: boolean | null
  } | null
  credential_mode: string | null
  agent_provider: string | null
  agent_provider_label?: string | null
  job_provider_setting?: string
  job_provider_setting_options?: Array<{ value: string; label: string; configured: boolean; models?: Array<{ id: string; label: string }> }>
  model?: string | null
  effort_level?: string | null
  provider_routing_options?: ProviderRoutingOptions
  provider_routing_rules?: ProviderRoutingRule[]
  inherited_provider_routing_context?: ProviderRoutingInheritedContext[]
  provider_routing_resolution?: ProviderRoutingResolution | null
  active_provider_routing_holds?: ProviderRoutingHold[]
  coworker_review_configuration?: {
    enabled: boolean
    rounds: number
    required: boolean
    criteria: string[]
    source: string | null
    note: string | null
  }
  provider_availability?: ProviderAvailability
  provider_failover?: ProviderFailover
  stack_base: string
  effective_base_branch: string
  issue_number: number | null
  issue_url: string | null
  issue_title: string | null
  title_pending?: boolean
  issue_body: string | null
  branch_name: string | null
  pr_number: number | null
  pr_url: string | null
  external_pr_number: number | null
  external_pr_url: string | null
  no_pr_reason: { kind?: string; message?: string; base_branch?: string; detected_at?: string } | null
  pr_mergeable: boolean | null
  pr_mergeable_checked_at: string | null
  pr_checks: JobPrChecks | null
  closure_reason: string | null
  closure_provenance?: {
    actor_type: string
    actor_id: number | null
    via: string
    references: Array<{ type: "job" | "pr" | "epic"; id: number }>
    note: string | null
  } | null
  rollback_of?: JobRollbackReference | null
  unlanded_by?: JobRollbackReference | null
  unland?: { available?: boolean; state: "landed" | "in_progress" | "failed" | "reverted" | null; rollback_job: JobRollbackReference | null }
  emergency_landed_at?: string | null
  emergency_landed_by_user?: JobUserReference | null
  emergency_landed_by_membership_tier?: string | null
  emergency_land_source_sha?: string | null
  emergency_land_skipped_controls?: string[] | null
  runaway_protection: string | null
  landing_failure_reason: string | null
  retry_state?: JobRetryState
  approved_at: string | null
  approved_via: string | null
  creator_user: JobUserReference
  created_by_current_user: boolean
  owner_user_id: number | null
  owner_user: JobOwnerUser | null
  approval_evidence?: JobApprovalEvidence | null
  job_approvals: JobApprovalRecord[]
  approval_status: JobApprovalStatus | null
  claimed_at: string | null
  claimed_by_user: JobOwner | null
  claimed_by_current_user: boolean
  invalidation_reason?: string | null
  invalidation_evidence?: string[] | null
  landing_blocker_override_requested_at?: string | null
  landing_blocker_override_requested_by?: JobUserReference | null
  origin?: JobOrigin | null
  goal_provenance?: GoalProvenance | null
  proposer?: Proposer | null
  epic_id?: number | null
  total_cost_usd: number | null
  billed_runs_count: number
  source_chat: JobSourceChat | null
  discussion_chat: JobDiscussionChat | null
  workflows_count: number
  runs_count: number
  any_active_run: boolean
  prepare_skipped: boolean
  prepare_skip_reason: string | null
  active_repair_work?: {
    kind: string
    workflow_id: number | null
    workflow_state: string | null
    work_unit_id: number | null
    work_unit_state: string | null
    blocked_reason: string | null
  } | null
  created_at: string | null
  updated_at: string | null
  started_at: string | null
  finished_at: string | null
  delivery_status: JobDeliveryStatus
  delivery_track: string
  delivery_target_ref: string
  needs_attention: boolean
  needs_attention_reason: string | null
  pending_chat_feedback?: Array<{ id: number; feedback: string; workflow_id: number | null; created_at: string | null }>
  has_open_agent_question?: boolean
  question_eagerness?: import("../components/QuestionEagernessFields").QuestionEagerness | null
  question_eagerness_source?: "job" | "repository" | "user" | "default"
  blocked_workflow_dismissal?: { workflow_id: number; slug: string; reason_text: string | null; app_dismiss_path: string } | null
  needs_attention_since: string | null
  grace_period_expires_at: string | null
  main_branch_repair: boolean
  start_blocked_reason: string | null
  start_blocked_at: string | null
  start_blocked_next_check_at: string | null
  start_blocked_count: number | null
  start_blocked_details: StartBlockedDetails | null
  start_blocked_breakdown: AdmissionBreakdown | null
  deployment_stages?: JobDeploymentStage[]
}

export type ProviderRoutingResolution = {
  source_scope?: string | null
  source_id?: number | null
  fallback?: boolean
  reason?: string | null
  matched_rule?: {
    id?: number
    scope_type?: string
    scope_id?: number
    position?: number
    enabled?: boolean
    trigger?: Record<string, unknown>
    conditions?: ProviderRoutingConditions
  } | null
  condition_results?: Record<string, unknown> | null
  final_action?: {
    type?: "route" | "hold"
    strategy?: string
    candidates?: ProviderRoutingCandidate[]
    [key: string]: unknown
  } | null
}

export type ProviderRoutingHold = {
  id: number
  workflow_id: number
  provider_routing_rule_id?: number | null
  reason: string
  resumption_mode: "manual" | "when_conditions_clear" | "until_time"
  next_reevaluation_at?: string | null
  created_at: string
}

export type JobClassificationAttempt = {
  id: number
  started_at: string | null
  finished_at: string | null
  duration_seconds: number | null
  in_flight: boolean
  outcome: "classified" | "uncertain" | "errored" | string | null
  decision: Record<string, unknown> | null
  error: string | null
  raw_output: string | null
  agent_provider: string | null
  spawned_process_id: number | null
  spawned_process_path: string | null
  spawned_process_outcome: string | null
}

export type JobAuthorizationRequest = PermissionRequest

export type JobPrChecks = {
  state: "passing" | "pending" | "failing" | "unknown" | string
  sha: string | null
  base_sha?: string | null
  short_sha: string | null
  checked_at: string | null
  checks_url: string | null
  attribution?: JobPrCheckAttribution | null
}

// Whether failing checks are this Job's doing or inherited from a base that was
// already red, plus the evidence the verdict rests on. Present only while checks
// are failing.
export type JobPrCheckAttribution = {
  verdict: "inherited" | "own" | "unknown" | string
  failing_names: string[]
  base_failing_names: string[]
  own_names: string[]
  base_sha?: string | null
  reason?: string | null
}

export type WorkerHealthMetricSummary = {
  avg: number
  max: number
}

export type RunWorkerHealthCorrelation = {
  run_id: number
  job_id: number
  workflow_id: number | null
  step_id: number | null
  step_kind: string | null
  run_state: string
  hostnames: string[]
  primary_hostname: string | null
  range: {
    started_at: string | null
    finished_at: string | null
    effective_since: string | null
    effective_until: string | null
    duration_seconds: number | null
    still_running: boolean
    retained_since: string
    start_fallback?: string | null
  }
  sample_count: number
  samples_missing: boolean
  retention_limited: boolean
  summary: {
    first_observed_at: string | null
    last_observed_at: string | null
    warning_count: number
    critical_count: number
    cpu_used_percent?: WorkerHealthMetricSummary | null
    memory_used_percent?: WorkerHealthMetricSummary | null
    data_root_used_percent?: WorkerHealthMetricSummary | null
    load_1m?: WorkerHealthMetricSummary | null
    load_5m?: WorkerHealthMetricSummary | null
    load_15m?: WorkerHealthMetricSummary | null
    cpu_pressure_some?: WorkerHealthMetricSummary | null
    cpu_pressure_full?: WorkerHealthMetricSummary | null
    io_pressure_some?: WorkerHealthMetricSummary | null
    io_pressure_full?: WorkerHealthMetricSummary | null
  }
  pressure: {
    level: "unknown" | "ok" | "warning" | "critical"
    reasons: string[]
  }
  processes: Array<{
    id: number
    kind: string
    hostname: string | null
    pid: number | null
    outcome: string | null
    started_at: string | null
    finished_at: string | null
    last_chunk_at: string | null
    command: string | null
  }>
  command_spans?: JobCommandSpan[]
  recent_samples?: Array<{
    id: number
    hostname: string
    observed_at: string
    cpu_used_percent: number | null
    memory_used_percent: number | null
    data_root_used_percent: number | null
    cpu_pressure_some: number | null
    io_pressure_some: number | null
  }>
}

export type JobCommandSpan = {
  id: number
  run_id: number
  job_id: number
  workflow_id: number
  step_id: number
  spawned_process_id: number | null
  sequence: number
  name: string
  command_excerpt: string
  started_at: string | null
  finished_at: string | null
  duration_ms: number | null
  duration_s: number | null
  exit_status: number | null
  outcome: string | null
  hostname: string | null
  metadata: Record<string, unknown> | null
  sample_count: number
  samples_missing: boolean
  retention_limited: boolean
  summary: Record<string, unknown>
  pressure: {
    level: "unknown" | "ok" | "warning" | "critical"
    reasons: string[]
  }
}

export type JobOwnerUser = {
  id: number
  email_address: string
}

export type JobUserReference = {
  id: number
  display_name: string
  email_address: string
}

export type JobApprovalEvidence = {
  rule: string | null
  source: string | null
  grader_step_id: number | null
  grader_step_workflow_path: string | null
}

export type JobApprovalRecord = {
  id: number
  user_id: number
  user_email: string
  approved_at: string
}

export type JobApprovalStatus = {
  policy: "self" | "two_person" | "final_say"
  satisfied: boolean
  pending_description: string | null
  approvals_count: number
}

export type JobOwner = {
  id: number
  display_name: string
  profile_path: string
}

export type JobSourceChat = {
  chat_id: number
  chat_title: string | null
  proposal_id: number
  proposal_kind: string
  message_id: number | null
  path: string
  label: string
}

// Where a Job came from, resolved by whichever plugin owns the origin. `url`
// is null when nothing claims it, so the label renders as plain text.
export type JobOrigin = {
  key: string
  id: string
  label: string
  url: string | null
}

export type JobOriginChat = {
  chat_session_id: number
  message_id: number
}

// The chat permanently linked to this Job via "Chat about this" -- set once
// the operator starts a discussion for a Job with no chat origin of its own.
export type JobDiscussionChat = {
  chat_id: number
  chat_title: string | null
  path: string
}

export type JobTag = {
  id: number
  name: string
  color: string
}

export type JobDependencyTarget = {
  id: number
  kind: string
  state: string
  summary_state: string
  work_status?: WorkStatusPayload
  epic_id?: number | null
  repository_slug: string
  issue_number: number | null
  issue_title: string | null
  branch_name: string | null
  pr_number: number | null
  job_path: string
  latest_deployment_stage?: JobDependencyDeploymentStage | null
}

export type JobDependencyDeploymentStage = {
  name: string
  label: string
  scope?: "repository"
  reached_at: string | null
}

export type JobDependencyEpicTarget = {
  id: number
  number: number
  slug: string
  title: string
  state: string
  display_number: string
  repository_slug: string
  epic_path: string
}

export type JobDependency = {
  id: number | string
  source: string
  satisfaction_mode?: "success" | "landed" | "closed" | "deployment_stage"
  required_deployment_stage_name?: string | null
  manual: boolean
  pending: boolean
  succeeded: boolean
  unresolved_slug: string | null
  unresolved_ref_kind?: "github_issue" | "proposal" | null
  unresolved_ref_state?: "actionable" | "resolvable" | "orphaned" | null
  depends_on_job: JobDependencyTarget | null
  depends_on_epic: JobDependencyEpicTarget | null
}

export type JobDependent = {
  id: number
  source: string
  job: JobDependencyTarget
}

export type JobOption = {
  label: string
  value: string
}

export type JobDependencyOptionsPayload = {
  dependency_target_options: JobOption[]
  epic_dependency_target_options: Array<{ label: string; value: number }>
}

export type JobAttachment = {
  id: number
  kind: string
  attachment_type: string
  title: string | null
  filename: string | null
  content_type: string | null
  byte_size: number | null
  uploaded_file: boolean
  file_path: string | null
  content_path: string | null
  created_at: string | null
  app_delete_path: string
}

export type JobAttachmentContent = {
  path: string | null
  content: string | null
  binary: boolean
  too_large: boolean
  size?: number
}

export function fetchJobAttachmentContent(contentPath: string) {
  return getJson<JobAttachmentContent>(contentPath)
}

export type JobSummary = {
  run_id: number
  text: string
  finished_at: string | null
}

export type JobTestPlan = {
  workflow_id: number
  steps: string[]
  notes: string | null
}

// A reference from an investigation Job's report to an artifact already
// captured this run (see submit_report's `references`). `artifact` is the
// resolved typed_artifacts entry (nil if the referenced type no longer
// resolves), so the Report view can reuse ArtifactBody without a second
// fetch.
export type JobInvestigationReportReference = {
  type: string
  caption: string | null
  artifact: TypedArtifact | null
}

// The submit_report deliverable for an investigation Job (Job#investigation
// true) -- there is no PR, so this is the Job's primary output. See
// App::JobDetailPayload#report_json.
export type JobInvestigationReport = {
  workflow_id: number
  title: string
  narrative: string
  findings: string[]
  escalate: boolean
  escalation_reason: string | null
  references: JobInvestigationReportReference[]
}

export type JobAdversarialReviewIteration = {
  iteration: number
  critique: string
  verdict: "needs_work" | "approved" | "skipped"
  panel_id?: string | null
  aggregate?: boolean
  consensus?: string | Record<string, number> | null
  vote_breakdown?: JobReviewPanelVoteBreakdown | null
  members?: JobReviewPanelMember[]
  dropped_members?: JobReviewPanelMember[]
  non_blocking_findings?: JobReviewPanelFinding[]
}

export type JobSecurityReviewIteration = JobAdversarialReviewIteration

export type JobCoworkerReviewIteration = Omit<JobAdversarialReviewIteration, "verdict"> & {
  verdict: "needs_work" | "approved" | "skipped" | "pending" | "failed" | "stale" | "missing"
  step_id?: number | null
  run_id?: number | null
  reviewer?: { label?: string | null; type?: string | null; reference?: string | null; provider?: string | null; model?: string | null } | null
  review_context_manifest?: Record<string, unknown> | null
  memory_persistence?: { state: string; persisted_commit_sha?: string | null; error_code?: string | null } | null
  persistence_receipt?: Record<string, unknown> | null
  cost_usd?: number | null
  repair_response?: string | null
  operator_links?: { journal?: string | null; restricted_context?: string | null } | null
  review_evidence?: {
    id?: number | null
    state: string
    provider?: string | null
    model?: string | null
    reviewed_base_sha?: string | null
    reviewed_head_sha?: string | null
    canonical_diff_sha256?: string | null
    terminal_failure_code?: string | null
    terminal_failure_details?: Record<string, unknown> | null
  } | null
}

export type JobReviewPanelMember = {
  provider: string
  model: string | null
  verdict?: "needs_work" | "approved" | "skipped" | null
  critique?: string | null
}

export type JobReviewPanelFinding = {
  provider: string
  model: string | null
  critique: string
}

export type JobReviewPanelVoteBreakdown = {
  approved: number
  needs_work: number
  skipped: number
  counted: number
  total: number
  required_approvals: number
  min_members: number
}

export type JobVisualReviewArtifact = {
  type: string
  title: string | null
  image_url: string | null
  content_type: string | null
  byte_size: number | null
  page?: Record<string, unknown> | null
  viewport?: Record<string, unknown> | null
  source?: string | null
  captured_at?: string | null
  provider_key?: string | null
  target_name?: string | null
  screen_generation?: number | null
  checkpoint_label?: string | null
  created_at: string | null
}

export type JobVisualReviewIteration = {
  iteration: number
  step_id?: number | null
  run_id?: number | null
  critique: string
  verdict: "needs_work" | "approved" | "skipped"
  artifacts: JobVisualReviewArtifact[]
}

export type LandingQueueBlockerJob = {
  work_status?: WorkStatusPayload
  landing_failure_reason?: string | null
  id: number
  title: string
  job_path: string
  state: string
  pr_number: number | null
  pr_is_external?: boolean
  pr_path: string | null
  epic_id?: number | null
  epic_title?: string | null
  bundle_other_job_count?: number | null
  repository: { id: number; slug: string; repository_path: string; multiple_members: boolean }
  latest_workflow_state: string | null
  latest_workflow_trigger_kind: string | null
  latest_workflow_id: number | null
  started_at: string | null
  created_at: string | null
}

export type LandingQueueDependencyEdge = {
  from_job_id: number
  to_job_id: number
}

export type JobLandingQueueEntry = {
  position: number | null
  blocked_reason: BlockedReason | null
  waiting_for_jobs: Array<{
    id: number
    label: string
    title: string
    job_path: string
  }>
  blocker_jobs?: LandingQueueBlockerJob[]
  dependency_edges?: LandingQueueDependencyEdge[]
  override_path?: string | null
}

export type JobWorkflowsPagination = {
  page: number
  per_page: number
  total_workflows: number
  total_pages: number
  first_item: number
  last_item: number
  previous_path: string | null
  next_path: string | null
}

export type JobWorkflow = {
  id: number
  entity_revision?: number
  slug: string
  path: string
  trigger_kind: string
  agent_provider: string | null
  provider_failover?: ProviderFailover
  state: string
  outcome_overrides?: Array<{
    id: number
    effective_state: "failed, overridden"
    gate_kind: string
    gate_identity: string
    reason: string
    consumed_at: string | null
  }>
  failure_count: number
  artifacts: Record<string, unknown> | null
  cleaned_up_at: string | null
  retry_available: boolean
  started_at: string | null
  finished_at: string | null
  created_at: string | null
  updated_at: string | null
  app_retry_step_path: string
  app_push_commits_path: string
  app_force_push_branch_path: string
  app_discard_branch_output_path: string
  app_dismiss_path?: string
  dismissable?: boolean
  blocked_reason_text?: string | null
  failure_classification?: RunFailureClassification | null
  steps_total?: number
  steps_displayed?: number
  steps_truncated?: boolean
  steps: JobStep[]
}

export type JobWorkUnit = {
  id: number
  kind: string
  label?: string | null
  state: string
  work_intent_id: number
  workflow_id: number | null
  workflow_slug: string | null
  workflow_trigger_kind: string | null
  workflow_state: string | null
  workflow_attached_job_id: number | null
  workflow_attached_job_slug?: string | null
  member_role: string
  scope_type: string
  scope_id: number | null
  blocked_reason: string | null
  blocked_label?: string | null
  blocked_until: string | null
  blocked_details: Record<string, unknown> | null
  parent_work_unit_id?: number | null
  parent_work_unit_kind?: string | null
  parent_work_unit_label?: string | null
  preemption_reason?: string | null
  preempted_by_work_unit_id?: number | null
  preempted_by_work_unit_kind?: string | null
  preempted_by_work_unit_label?: string | null
  workflow?: JobWorkflow | null
  current_step?: {
    id: number
    kind: string
    display_name: string
    state: string
    position: number
  } | null
  created_at: string | null
  started_at: string | null
  finished_at: string | null
}

export type JobAffectingWorkflow = {
  workflow_id: number
  workflow_slug: string
  workflow_path: string
  workflow_kind: string
  workflow_label: string
  workflow_state: string
  work_unit_id: number
  work_unit_kind: string
  work_unit_state: string
  directly_owned: boolean
  responsible_for_summary_state: boolean
  summary_state: string
  owning_job: { id: number; slug: string; path: string }
  scope: { type: string; id: number | null; label: string | null; path?: string | null }
  current_step: { id: number; kind: string; display_name: string; state: string; position: number } | null
  progress_label: string
  blocked_reason: string | null
  blocked_label: string | null
  started_at: string | null
  other_members: Array<{ id: number; slug: string; path: string }>
  other_members_count: number
  other_members_truncated: boolean
}

export type JobWorkIntent = {
  id: number
  kind: string
  label?: string | null
  state: string
  scope_type: string
  scope_id: number | null
  wait_reason: string | null
  wait_label?: string | null
  wait_until: string | null
  wait_details: Record<string, unknown> | null
  execution_status: string
  execution_label?: string | null
  requested_at: string | null
  satisfied_at: string | null
  cancelled_at: string | null
}

export type JobStep = {
  id: number
  entity_revision?: number
  kind: string
  // Mirrors Step#agentic? (Step::Kind). Optional for backward/test-fixture
  // compatibility — callers should treat a missing value as agentic (the
  // conservative default: show agent metadata rather than hide it).
  agentic?: boolean
  display_name: string
  display_status: string | null
  position: number
  iteration: number | null
  loop_id: string | null
  state: string
  started_at: string | null
  finished_at: string | null
  created_at: string | null
  updated_at: string | null
  placement?: JobStepPlacement | null
  dependencies?: JobStepDependencies | null
  details: unknown
  warnings: WorkflowWarning[]
  latest: boolean
  runs_total?: number
  runs_displayed?: number
  runs_truncated?: boolean
  runs: JobRun[]
}

export type WorkflowOutcomeOverrideCandidate = {
  job_id: number
  workflow_id: number
  step_id: number
  gate_kind: string
  gate_identity: string
  candidate_head_sha: string
  evidence_digest: string
  fingerprint_digest: string
  label: string
  consequence: string
  policy: "allow" | "ask" | "deny"
  technically_overridable: boolean
}

export function fetchWorkflowOutcomeOverrideCandidates(jobId: number) {
  return getJson<{
    candidates: WorkflowOutcomeOverrideCandidate[]
    denied_reviews: { step_id: number; label: string; reason_code: string; message: string }[]
  }>(`/api/v1/app/jobs/${jobId}/workflow_outcome_overrides`)
}

export function createWorkflowOutcomeOverride(jobId: number, fingerprintDigest: string, reason: string) {
  return postJson<{ override: { id: number; effective_state: string } }>(`/api/v1/app/jobs/${jobId}/workflow_outcome_overrides`, {
    fingerprint_digest: fingerprintDigest,
    reason
  })
}

export type JobStepPlacement = {
  policy: string
  projected_target_label?: string | null
  projected_target_fingerprint?: string | null
  projected_resource_key?: string | null
  source_snapshot?: JobStepSourceSnapshot | null
  worker_hostname?: string | null
  worker_storage_key?: string | null
  worker_key?: string | null
  worker_slot_acquired_at?: string | null
  worker_slot_released_at?: string | null
  worker_slot_release_reason?: string | null
  prepare_cache?: Record<string, unknown> | null
  admission?: Record<string, unknown> | null
}

export type JobStepSourceSnapshot = {
  id?: number | null
  source_sha?: string | null
  source_ref?: string | null
  tree_sha?: string | null
  fingerprint?: string | null
}

export type JobStepDependencies = {
  depends_on_step_ids: number[]
  dependent_step_ids: number[]
  barrier_group?: string | null
  barrier_labels?: string[] | null
  barrier_progress?: JobStepBarrierProgress | null
}

export type JobStepBarrierProgress = {
  total: number
  completed: number
  queued: number
  running: number
  succeeded: number
  failed: number
  warning?: number
  cancelled: number
  skipped: number
}

// Generic, structural finding recorded via WorkflowWarnings.record! (e.g. a
// grader command that left uncommitted changes). Rendering is driven
// entirely by kind/title/evidence — no per-kind branching needed here.
export type WorkflowWarning = {
  action_revision?: string
  id: number
  kind: string
  severity: string
  title: string
  evidence: unknown
  suggested_prompt: string | null
  state: string
  created_job_id: number | null
  created_at: string | null
}

export type JobRun = {
  id: number
  entity_revision?: number
  state: string
  trigger_kind: string
  agent_provider: string | null
  agent_outcome: string | null
  agent_turns: number | null
  agent_pr_title: string | null
  agent_summary: string | null
  parent_session_id: string | null
  skill_source: string | null
  skill_resolved_path: string | null
  skill_resolved_class: string | null
  head_sha: string | null
  iteration: number | null
  started_at: string | null
  last_heartbeat_at: string | null
  finished_at: string | null
  created_at: string | null
  queued_at?: string | null
  updated_at: string | null
  cost_usd: number | null
  input_tokens: number | null
  output_tokens: number | null
  agent_diff_present: boolean
  agent_diff_bytes: number
  step_agent_diff_present: boolean
  step_agent_diff_bytes: number
  step_diff_matches_diff: boolean
  job_log_count: number
  rate_limited: boolean
  failure_classification?: RunFailureClassification | null
  run_diagnostic: { id: number; present: boolean; created_at: string | null; error_class?: string; error_message?: string } | null
  health_snapshots: Array<{
    id: number
    health_status: string | null
    hint: string | null
    run_state: string | null
    last_log_preview: string | null
    created_at: string | null
  }>
  active_process?: JobRunActiveProcess | null
  queue_wait?: JobRunQueueWait | null
  command_spans_total?: number
  command_spans_displayed?: number
  command_spans_truncated?: boolean
  command_spans?: JobCommandSpan[]
  worker_health_correlation?: RunWorkerHealthCorrelation | null
  agent_session: {
    session_id: string
    provider: string | null
    transcript_pruned: boolean
    transcript_bytes: number | null
    transcript_lines: number | null
  } | null
  can_stop: boolean
  can_diagnose: boolean
  can_resume: boolean
  app_artifacts_path: string
  app_stop_path: string
  app_diagnose_path: string
  app_resume_path: string
  app_grade_log_path: string | null
  grade_log_available?: boolean
  test_failure_summary?: RunTestFailureSummary | null
}

export type JobRunQueueWait = {
  kind:
    | "ready_waiting_for_slot"
    | "ready_no_consumer"
    | "concurrency_blocked"
    | "scheduled"
    | "claimed_not_started"
    | "no_run_job"
    | "no_live_workers"
    | "start_blocked"
    | "host_admission_deferred"
    | "unknown"
  details: {
    queue_name?: string
    live_worker_count?: number
    live_worker_queues?: string[]
    scheduled_at?: string
    reason?: string
    requirements?: Record<string, string[]>
    details?: Record<string, unknown>
    deferral_count?: number
    first_deferred_at?: string
    deferred_at?: string
    retry_at?: string
    resource_guard_binding_terms?: string[]
    active_compute_units?: number
    candidate_compute_units?: number
    host_compute_capacity?: number
    current_memory_bytes?: number
    active_reserved_memory_bytes?: number
    candidate_reserved_memory_bytes?: number
    active_memory_evidence_sources?: Record<string, number>
    candidate_memory_evidence_source?: string
    host_memory_budget_bytes?: number
    host_memory_effective_budget_bytes?: number
    grader_memory_reserve_bytes?: number
  }
}

export type RunTestFailureSummary = {
  grader_name: string
  failed_count: number
  omitted_count: number
  accepted_failure_reason?: string | null
  base_retry_status?: string | null
  failures: Array<{
    suite_name?: string | null
    name?: string | null
    file_path?: string | null
    failure_message?: string | null
    app_path?: string | null
  }>
}

export type JobRunActiveProcess = {
  id: number
  kind: string
  command: string | null
  workdir: string | null
  hostname: string | null
  pid: number | null
  started_at: string | null
  last_heartbeat_at: string | null
  wall_timeout_s: number | null
  silent_timeout_s: number | null
}

export type RunFailureClassification = {
  id: number
  classification: string
  confidence: number | null
  retryable: boolean
  reason: string | null
  diagnostic_summary: string | null
  classifier_inputs?: Record<string, unknown> | null
  classified_at: string | null
}

export type JobActions = {
  can_write: boolean
  can_manage_execution: boolean
  can_review: boolean
  can_administer: boolean
  recovery_decision?: JobRecoveryDecision | null
  recovery_timeline?: JobRecoveryIntervention[]
  recovery_action?: JobRetryAction | null
  releasable_work_unit_id?: number | null
  repair_availability?: Record<
    string,
    { operation: string; status: "available" | "disabled" | "hidden"; available: boolean; reason_code?: string; message?: string }
  >
  can_override_planned_execution?: boolean
  planned_execution_override_blocked_reason?: string | null
  can_submit_feedback?: boolean
  can_start: boolean
  can_release_from_backlog: boolean
  can_move_to_backlog?: boolean
  can_accept_triage?: boolean
  can_reject_triage?: boolean
  can_poll_feedback: boolean
  can_rebase: boolean
  can_check_mergeability: boolean
  can_recheck_pr_checks?: boolean
  can_retry_pr_ingestion: boolean
  can_retry: boolean
  can_retry_from_failed_step: boolean
  agent_retries?: Array<{ choice: string; label: string; path: string }>
  rerun_graders_action?: JobRetryAction | null
  retry_from_source_action?: (JobRetryAction & { guidance_required: boolean }) | null
  retry_failed_step_action?: JobRetryAction | null
  retry_failed_step_blocker?: JobRetryBlocker | null
  retry_implementation_action?: JobRetryAction | null
  can_restart: boolean
  reset_job_action?: JobResetAction | null
  can_cancel: boolean
  can_stop_landing: boolean
  can_approve: boolean
  can_unapprove: boolean
  can_close_investigation: boolean
  can_reopen: boolean
  can_unland?: boolean
  can_mark_valid: boolean
  can_start_chat: boolean
  can_open_in_local_mode: boolean
  can_cancel_local_mode: boolean
  linked_chat_id: number | null
  can_claim: boolean
  can_unclaim: boolean
  can_override_dependencies: boolean
  can_view_timeline: boolean
  can_view_resource_admission_diagnostics: boolean
  can_manage_tags: boolean
  can_open_in_coding_mode: boolean
  open_in_coding_mode_blocked_reason?: string | null
  can_start_preview: boolean
  can_deploy: boolean
  can_run_visual_review: boolean
  can_run_visual_diff: boolean
  can_override_pr_checks_landing_blocker?: boolean
  can_override_inherited_pr_checks: boolean
  can_send_job_upstream: boolean
  send_job_upstream_blocked_reason?: string | null
  feedback_agent_options: string[]
  rebase_agent_options: string[]
  retry_agent_options: string[]
}

export type JobRecoveryDecision = {
  kind: string
  outcome?: "measured_failure" | "no_verdict" | "interrupted" | "restart_required" | "operator_needed"
  headline?: string
  recommended_action:
    | "close_no_change"
    | "abandon"
    | "rerun_unchanged"
    | "retry_fresh_session"
    | "resume"
    | "repair_with_guidance"
    | "restart_grade_loop"
    | "answer_question"
    | "run_branch"
    | "rebuild_unit"
    | "fresh_implementation"
    | "wait"
    | "operator_only"
  mode: string
  explanation: string
  guidance?: string | null
  measured_failures?: string[]
  inconclusive_infrastructure_failures?: Array<{
    name?: string
    classification?: string
    affected_decision?: boolean
  }>
  evidence: {
    source_workflow_id?: number
    source_loop_id?: string
    source_step_id?: number
    source_run_id?: number
    source_revision?: string
    failure_classification?: string
    compared_iterations?: Record<string, number>
    measured_failure_identities?: string[]
    rounds?: number
  }
}

export type JobRecoveryIntervention = {
  id: number
  action: string
  actor: string
  actor_type: string
  origin: string
  reason?: string | null
  guidance?: string | null
  source_revision?: string | null
  resulting_revision?: string | null
  performed_at?: string | null
}

export type JobResetAction = {
  path: string
  destroys: { open_pr_number?: number; branch?: string; checkpoints?: number; active_workflows?: number[] }
}

export type JobRetryAction = {
  key: string
  label: string
  path: string
  body?: Record<string, unknown>
  workflow_id?: number
  step_id?: number
  step_kind?: string
  step_label?: string
}

export type JobRetryBlocker = {
  reason_code: "active_work_lock"
  workflow_id?: number
  workflow_slug?: string
  work_unit_id?: number
  message: string
}

export type JobPrLinkRole = "local" | "upstream_export" | "promotion" | "hotfix_sync" | "external_ingest"

export type JobPrLink = {
  id: number
  role: JobPrLinkRole
  source_repository_slug: string | null
  source_ref: string | null
  target_repository_slug: string | null
  target_ref: string | null
  pr_number: number | null
  pr_url: string | null
  pr_state: string | null
  created_at: string | null
  updated_at: string | null
}

export type JobPaths = {
  job_path: string
  source_path: string
  app_detail_path: string
  app_source_path: string
  app_timeline_path: string
  app_start_path: string
  app_release_from_backlog_path: string
  app_move_to_backlog_path?: string
  app_accept_triage_path?: string
  app_override_planned_execution_path?: string
  app_reject_triage_path?: string
  app_run_again_path: string
  app_restart_path: string
  app_cancel_path: string
  app_stop_landing_path: string
  app_approve_path: string
  app_unapprove_path: string
  app_close_investigation_path: string
  app_reopen_path: string
  app_unland_path?: string | null
  app_poll_feedback_path: string
  app_rebase_path: string
  app_recheck_pr_checks_path?: string
  app_check_mergeability_path: string
  app_retry_pr_ingestion_path: string
  app_resume_path: string
  app_tags_path: string
  app_claim_path: string
  app_owner_path?: string
  app_dependencies_path: string
  app_dependency_options_path?: string
  app_dependency_override_path: string
  app_epic_dependencies_path: string
  app_stack_base_path: string
  app_mark_valid_path: string
  app_attachments_path: string
  app_start_chat_path: string
  app_pin_path: string
  app_pending_feedback_path?: string
  app_open_in_coding_mode_path: string
  app_open_in_local_mode_path: string
  app_cancel_local_mode_path: string
  app_priority_path: string
  app_provider_setting_path?: string
  app_preview_path: string
  app_preview_logs_path: string
  app_deploy_path: string
  app_visual_review_path: string
  app_visual_diff_path: string
  app_ref_movement_actions_path: string
  admin_resource_admission_path: string
}

export type PreviewEnvironmentRecord = {
  id: number
  state: "starting" | "seeding" | "running" | "stopping" | "stopped" | "failed"
  url: string | null
  expires_at: string | null
  error_message: string | null
  error_reason: "not_reachable" | null
  project_id?: string | null
  project_label?: string | null
}

export type PreviewProjectRecord = {
  id: string
  label: string
  path: string
  owner_config_path: string | null
}

export type PreviewStatusPayload = {
  preview: PreviewEnvironmentRecord | null
  preview_projects?: PreviewProjectRecord[]
  unavailable_reason?: string | null
}

export type PreviewLogRecord = {
  path: string
  content: string
  missing: boolean
  // Byte size of the file when read; send these back as `since` for incremental reads.
  size?: number | null
  // True when `content` is only the bytes appended after the requested offset.
  incremental?: boolean
}

export type PreviewLogsPayload = {
  preview: PreviewEnvironmentRecord
  logs: PreviewLogRecord[]
}

export type PreviewActionPayload = {
  preview: PreviewEnvironmentRecord
  preview_projects?: PreviewProjectRecord[]
  message: string
}

export type DeployWorkflowRecord = {
  id: number
  state: "queued" | "running" | "succeeded" | "failed" | "cancelled" | "blocked"
  failure_reason: string | null
  created_at: string | null
  started_at: string | null
  finished_at: string | null
  /** Values a typed deploy collected, e.g. `zealot_release_url`. Empty for untyped deploys. */
  outputs?: Record<string, string>
  path: string
}

export type DeployStatusPayload = {
  deploy: DeployWorkflowRecord | null
}

export type DeployActionPayload = {
  deploy: DeployWorkflowRecord
  message: string
}

export type JobDetailPayload = {
  ui_panels?: Array<{ id: string; component: string; order: number; props?: Record<string, unknown> }>
  ui_tabs?: Array<{ id: string; component: string; order: number; key?: string; label?: string; label_key?: string; props?: Record<string, unknown> }>
  ui_workflow_actions?: Array<{ id: string; component: string; order: number; props?: Record<string, unknown> }>
  message?: string | null
  job: JobRecord
  repository: JobRepository
  epic: JobEpic | null
  merge_train_status?: MergeTrainStatus | null
  origin_chat: JobOriginChat | null
  pinned: boolean
  tags: JobTag[]
  tag_options: JobTag[]
  dependencies: JobDependency[]
  dependents: JobDependent[]
  unsatisfied_dependencies: JobDependency[]
  dependency_target_options: JobOption[]
  epic_dependency_target_options: Array<{ label: string; value: number }>
  attachments: JobAttachment[]
  attachments_count?: number
  pr_links: JobPrLink[]
  typed_artifacts: TypedArtifact[]
  review_artifacts?: string[]
  review_contributions?: import("../pluginReviewContributions").ReviewContribution[]
  visual_evidence?: JobVisualEvidenceGallery
  coverage: { workflow_id: number; coverage: CoverageArtifact } | null
  summary: JobSummary | null
  test_plan: JobTestPlan | null
  report: JobInvestigationReport | null
  feedback_history: JobFeedbackHistoryEntry[]
  classification_attempts?: JobClassificationAttempt[]
  pending_feedback?: PendingFeedbackComment[]
  authorization_requests?: JobAuthorizationRequest[]
  landing_queue_entry: JobLandingQueueEntry | null
  preview: PreviewEnvironmentRecord | null
  preview_projects?: PreviewProjectRecord[]
  preview_unavailable_reason?: string | null
  deploy: DeployWorkflowRecord | null
  current_intent?: JobWorkIntent | null
  active_work?: JobWorkUnit | null
  work_units?: JobWorkUnit[]
  active_affecting_workflows?: JobAffectingWorkflow[]
  workflows: JobWorkflow[]
  workflows_pagination: JobWorkflowsPagination
  deployment_stages?: JobDeploymentStage[]
  feature_flags?: Record<string, boolean>
  actions: JobActions
  paths: JobPaths
}

export type JobVisualEvidence = {
  id: string
  workflow_id: number
  run_id: number
  sequence: number
  status: "draft" | "submitted"
  captured_at: string
  page?: { path?: string; title?: string } | null
  viewport?: { width?: number; height?: number; device_scale_factor?: number } | null
  device?: string | null
  submission_failed: boolean
  image_url?: string
  original_url: string
  thumbnail_url: string
}

export type JobVisualEvidenceGallery = {
  captured_count: number
  submitted_count: number
  screenshots: JobVisualEvidence[]
}

export type JobUnlandPlan = {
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

export type JobUnlandResult = {
  message: string
  rollback_job_id: number
  rollback_job_slug: string
  rollback_job_path: string
}

export type JobFeedbackHistoryEntry = {
  kind: "chat_feedback" | "pr_comment" | "external_pr_feedback"
  body: string
  created_at: string | null
  state: string
  feedback_source: string | null
  workflow_id?: number
  workflow_slug?: string
  workflow_path?: string
}

export type JobDeploymentStage = {
  name: string
  label: string
  scope?: "repository"
  reached: boolean
  reached_at: string | null
  tag_sha: string | null
}

export type JobWorkflowsPayload = Pick<JobDetailPayload, "workflows" | "workflows_pagination" | "ui_workflow_actions" | "active_affecting_workflows">
export type JobTabPayload = Partial<JobDetailPayload>

export type PendingFeedbackPayload = {
  job_id: number
  feedback_policy: string
  comments: PendingFeedbackComment[]
}
export type JobProviderRoutingPayload = {
  scope: { scope_type: string; scope_id: number; job_id?: number }
  provider_routing_rules: ProviderRoutingRule[]
  inherited_provider_routing_context: ProviderRoutingInheritedContext[]
  job: Pick<
    JobRecord,
    | "job_provider_setting_options"
    | "provider_routing_options"
    | "provider_routing_rules"
    | "inherited_provider_routing_context"
    | "provider_routing_resolution"
    | "active_provider_routing_holds"
  >
}

export type JobWorkflowDetailPayload = { workflow: JobWorkflow }

export type JobTimelinePayload = {
  job_id: number
  events: Array<{
    at: string | null
    kind: string
    source: string
    transition_source: string | null
    title: string
    detail: string | null
    ref: Record<string, unknown> | string | null
    ref_label: string | null
    workflow_path: string | null
  }>
  pagination: {
    page: number
    per: number
    total: number
    total_pages: number
  }
}

// Non-admin-safe per-Workflow execution waterfall (see App::JobWaterfallPayload)
// backing the Job detail page's Timeline tab -- distinct from JobTimelinePayload
// above, which is the admin-only Job Backlog lifecycle-events timeline.
export type JobWaterfallRun = {
  id: number
  status: string
  iteration: number
  started_at: string | null
  finished_at: string | null
  last_heartbeat_at: string | null
}

export type JobWaterfallStep = {
  id: number
  kind: string
  status: string
  position: number
  iteration: number
  started_at: string | null
  finished_at: string | null
  hostname?: string | null
  pid?: number | null
  runs: JobWaterfallRun[]
}

export type JobWaterfallWorkflow = {
  id: number
  job_id: number
  trigger_kind: string
  status: string
  started_at: string | null
  finished_at: string | null
  hostname?: string | null
  pid?: number | null
}

export type JobWaterfallPayload = {
  workflow: JobWaterfallWorkflow
  steps: JobWaterfallStep[]
}

export type JobSourcePayload = {
  job_id: number
  repository: Pick<JobRepository, "id" | "slug" | "default_branch" | "repository_path">
  branch_name: string | null
  default_ref: string
  selected_ref: string
  resolved_sha?: string | null
  selected_path: string | null
  tree_path: string
  merge_base_sha: string | null
  branch_commits: Array<{ sha: string; short_sha: string; message: string; date: string | null }>
  tree_items: Array<{ path: string; name: string; size: number; language: string; type: "directory" | "file" | "symlink" | "submodule" | "external" }>
  tree_truncated: boolean
  file: { path: string; name: string; size: number; language: string; content: string } | null
  source_error: string | null
  file_error: string | null
  paths: Pick<JobPaths, "job_path" | "source_path" | "app_source_path">
}

export type DiffReviewVersion = {
  id: number
  job_id?: number
  version_index: number
  base_sha: string
  head_sha: string
  base_ref: string | null
  head_ref: string | null
  workflow_id: number | null
  workflow: { id: number; trigger_kind: string; state: string } | null
  run_id: number | null
  trigger_kind: string | null
  label: string | null
  reason: string | null
  truncated: boolean
  files_count: number
  comments_count: number
  metadata?: Record<string, unknown>
  created_at: string | null
}

export type DiffReviewAnnotationAction = {
  id?: string | number
  label?: string | null
  href?: string | null
  method?: string | null
  component?: string | null
  title?: string | null
  props?: Record<string, unknown>
}

export type DiffReviewAnnotation = {
  id?: string | number
  title?: string | null
  body?: string | null
  tone?: "default" | "info" | "warning" | "danger" | "success" | string
  component?: string | null
  marker_component?: string | null
  inline_component?: string | null
  path?: string | null
  props?: Record<string, unknown>
  actions?: DiffReviewAnnotationAction[]
}

export type DiffReviewAnnotationRange = DiffReviewAnnotation & {
  side: "old" | "new"
  start_line: number
  end_line: number
}

export type DiffReviewAnnotationPanel = {
  id?: string | number
  diff_review_version_id?: number | null
  title?: string | null
  body?: string | null
  tone?: "default" | "info" | "warning" | "danger" | "success" | string
  component?: string | null
  props?: Record<string, unknown>
}

export type DiffReviewAnnotationCount = {
  id?: string | number
  label?: string | null
  value?: number | string | null
  tone?: "default" | "info" | "warning" | "danger" | "success" | string
}

export type DiffReviewAnnotationsPayload = {
  annotations: Record<string, Record<string, DiffReviewAnnotation[]>>
  ranges: Record<string, DiffReviewAnnotationRange[]>
  panels: DiffReviewAnnotationPanel[]
  sidebar_panels?: DiffReviewAnnotationPanel[]
  actions: DiffReviewAnnotationAction[]
  counts: DiffReviewAnnotationCount[]
  sidebar_counts?: DiffReviewAnnotationCount[]
}

export type CoverageDiffAnnotationStatus = "covered" | "uncovered" | "not_executable"

export type CoverageDiffAnnotationsPayload = Record<string, Record<string, CoverageDiffAnnotationStatus>>

export type JobSourceDiffPayload = {
  job_id: number
  base_ref: string | null
  head_ref: string | null
  base_sha: string | null
  head_sha: string | null
  merge_base_sha: string | null
  default_ref: string
  branch_commits: Array<{ sha: string; short_sha: string; message: string; date: string | null }>
  files: Array<{
    path: string
    previous_path?: string | null
    status: string
    additions: number
    deletions: number
    patch?: string | null
    is_image?: boolean
    generated?: boolean
    generated_reason?: string | null
    generated_source?: string | null
    patch_status?: "binary" | "oversized" | null
    patch_bytes?: number | null
  }>
  truncated: boolean
  diff_error: string | null
  step_diff_fallback?: boolean
  version: DiffReviewVersion | null
  /** @deprecated Accepted by older fixtures/responses; versions are loaded from diff_review_versions. */
  versions?: DiffReviewVersion[]
  review_annotations: DiffReviewAnnotationsPayload
  coverage_annotations?: CoverageDiffAnnotationsPayload
}

export type DiffReviewVersionsPayload = {
  job_id: number
  versions: DiffReviewVersion[]
  latest_version_id: number | null
}

export type DiffReviewVersionPayload = DiffReviewVersion & {
  job_id: number
  default_ref: string
  files: JobSourceDiffPayload["files"]
  diff_error: string | null
  review_annotations?: DiffReviewAnnotationsPayload
  coverage_annotations?: CoverageDiffAnnotationsPayload
}

export type DiffReviewCommentState = "draft" | "submitted" | "resolved" | "superseded"
export type DiffReviewCommentAnchorKind = "line" | "review"

export type DiffReviewComment = {
  id: number
  job_id: number
  diff_review_version_id: number
  diff_review_version?: {
    id: number
    version_index: number
    base_sha: string
    head_sha: string
    base_ref: string | null
    head_ref: string | null
    trigger_kind: string | null
    label: string | null
    reason: string | null
  } | null
  parent_id: number | null
  user_id: number
  user: { id: number; display_name: string; email_address: string; avatar_url: string | null } | null
  workflow_id: number | null
  workflow: { id: number; trigger_kind: string; state: string } | null
  run_id: number | null
  surface: string
  base_ref: string | null
  head_ref: string | null
  anchor_kind: DiffReviewCommentAnchorKind
  path: string | null
  side: "left" | "right" | null
  old_line: number | null
  new_line: number | null
  anchor_key: string
  diff_hunk: string | null
  context: Record<string, unknown>
  body: string
  state: DiffReviewCommentState
  created_at: string | null
  updated_at: string | null
  submitted_at: string | null
  resolved_at: string | null
  superseded_at: string | null
}

export type DiffReviewCommentsPayload = {
  job_id?: number
  diff_review_version_id?: number | null
  latest_version_id?: number | null
  diff_review_version?: DiffReviewVersion | null
  users?: Record<string, NonNullable<DiffReviewComment["user"]>>
  workflows?: Record<string, NonNullable<DiffReviewComment["workflow"]>>
  comments: DiffReviewComment[]
}

export type DiffReviewCommentInput = {
  surface: string
  diff_review_version_id?: number | null
  base_ref?: string | null
  head_ref?: string | null
  workflow_id?: number | null
  run_id?: number | null
  anchor_kind?: DiffReviewCommentAnchorKind
  path?: string
  side?: "left" | "right"
  old_line?: number | null
  new_line?: number | null
  diff_hunk?: string | null
  body: string
  state?: DiffReviewCommentState
  context?: Record<string, unknown>
}

export type DiffReviewCommentsSubmitPayload = {
  message: string
  workflow: { id: number; trigger_kind: string; state: string }
  comments: DiffReviewComment[]
}

export type DiffReviewCommentDeletePayload = {
  job_id: number
  deleted_id: number
}

export type JobCommandPayload = {
  message?: string | null
  redirect_to?: string
  job?: Partial<JobRecord> & { id: number }
  actions?: JobActions
}

export type JobDiscussionChatPayload = {
  redirect_to: string
}

export type JobGradeLogPayload = {
  job_id: number
  run_id: number
  name: string
  contents: string
}

export type JobRunArtifactsPayload = {
  job_id: number
  workflow_id: number | null
  run_id: number
  run_state: string
  complete: boolean
  diff_review_version_id: number | null
  base_ref: string | null
  head_ref: string | null
  artifact: "transcript" | "agent_diff" | "step_agent_diff"
  prompt?: string | null
  agent_diff?: string | null
  agent_diff_bytes?: number
  step_agent_diff?: string | null
  step_agent_diff_bytes?: number
  agent_diff_truncated?: boolean
  step_agent_diff_truncated?: boolean
  logs_count?: number
  logs_page?: number
  logs_per_page?: number
  logs_total_pages?: number
  logs_has_older?: boolean
  logs_has_newer?: boolean
  logs_max_sequence?: number | null
  logs?: Array<{
    id: number
    sequence: number
    kind: string | null
    chunk: string
    tool_name?: string | null
    tool_input?: unknown | null
    tool_use_id?: string | null
    tool_result_content?: unknown | null
    tool_result_error?: boolean | null
    created_at: string | null
  }>
}

export function fetchJobRun(jobId: string, runId: string) {
  return getJson<{ id: number; state: string; workflow_id: number; job_id: number; job_title: string }>(`/api/v1/app/jobs/${jobId}/runs/${runId}`)
}

export function fetchJobDetail(id: string, search = "", options: { signal?: AbortSignal } = {}) {
  return getJson<JobDetailPayload>(`/api/v1/app/jobs/${id}${search}`, options)
}

export function fetchJobTab(id: string, tab: string) {
  return getJson<JobTabPayload>(`/api/v1/app/jobs/${id}/tabs/${tab}`)
}

export function fetchPendingFeedback(id: string) {
  return getJson<PendingFeedbackPayload>(`/api/v1/app/jobs/${id}/pending_feedback`)
}

export function fetchJobProviderRouting(id: string) {
  return getJson<JobProviderRoutingPayload>(`/api/v1/app/jobs/${id}/provider_routing_rules`)
}

export function fetchJobUnlandPlan(path: string) {
  return getJson<JobUnlandPlan>(path)
}

export function startJobUnland(path: string) {
  return postJson<JobUnlandResult>(path, {})
}

export async function fetchJobWorkflows(id: string, search = "") {
  const payload = await getJsonWithEtag<JobWorkflowsPayload>(`/api/v1/app/jobs/${id}/workflows${search}`)
  return { ...payload, workflows: payload.workflows.map((workflow) => deriveWorkflowPaths(workflow, id)) }
}

export async function fetchWorkflowDetail(jobId: number, workflowId: number, signal?: AbortSignal) {
  const payload = await getJson<JobWorkflowDetailPayload>(`/api/v1/app/workflows/${workflowId}/detail`, { signal })
  return deriveWorkflowPaths(payload.workflow, String(jobId))
}

function deriveWorkflowPaths(workflow: JobWorkflow, jobId: string): JobWorkflow {
  const workflowBase = `/api/v1/app/jobs/${jobId}/workflows/${workflow.id}`
  return {
    ...workflow,
    app_retry_step_path: `${workflowBase}/retry_step`,
    app_push_commits_path: `${workflowBase}/push_commits`,
    app_force_push_branch_path: `${workflowBase}/force_push_branch`,
    app_discard_branch_output_path: `${workflowBase}/discard_branch_output`,
    app_dismiss_path: `${workflowBase}/dismiss`,
    steps: workflow.steps.map((step) =>
      Object.prototype.hasOwnProperty.call(step, "runs")
        ? {
            ...step,
            runs: step.runs.map((run) => ({
              ...run,
              app_artifacts_path: `/api/v1/app/jobs/${jobId}/runs/${run.id}/artifacts`,
              app_stop_path: `/api/v1/app/jobs/${jobId}/runs/${run.id}/stop`,
              app_diagnose_path: `/api/v1/app/jobs/${jobId}/runs/${run.id}/diagnose`,
              app_resume_path: `/api/v1/app/jobs/${jobId}/resume`,
              app_grade_log_path: deriveGradeLogPath(run, step, workflow.id, jobId)
            }))
          }
        : step
    )
  }
}

function deriveGradeLogPath(run: JobRun, step: JobStep, workflowId: number, jobId: string) {
  if (!run.grade_log_available || (step.kind !== "grade" && step.kind !== "grader")) return null

  const details = step.details && typeof step.details === "object" ? (step.details as Record<string, unknown>) : null
  if (typeof details?.name !== "string" || !details.name) return null

  const query = new URLSearchParams({ name: details.name, workflow_id: String(workflowId) })
  return `/api/v1/app/jobs/${jobId}/runs/${run.id}/grade_log?${query}`
}

export function fetchJobDependencyOptions(path: string, query = "", limit = 25) {
  const url = new URL(path, window.location.origin)
  if (query.trim()) url.searchParams.set("q", query.trim())
  url.searchParams.set("limit", String(limit))
  return getJson<JobDependencyOptionsPayload>(`${url.pathname}${url.search}`)
}

export function fetchJobTimeline(id: string, page = 1) {
  const params = page > 1 ? `?page=${page}` : ""
  return getJson<JobTimelinePayload>(`/api/v1/app/jobs/${id}/timeline${params}`)
}

export function fetchJobWaterfall(id: string, workflowId: number) {
  return getJson<JobWaterfallPayload>(`/api/v1/app/jobs/${id}/waterfall?workflow_id=${workflowId}`)
}

export function fetchJobSource(id: string, search = "") {
  return getJson<JobSourcePayload>(`/api/v1/app/jobs/${id}/source${search}`)
}

// Agent Conversation tab: node/edge graph of everything that fed into a
// Job's implementation (agent sessions, deterministic checks, external
// triggers). See App::AgentConversationPayload for the builder.
export type AgentConversationNodeKind = "agent_session" | "deterministic_check" | "external_trigger"

export type AgentConversationNode = {
  id: string
  kind: AgentConversationNodeKind
  workflow_id: number
  trigger_kind: string | null
  step_id: number | null
  step_kind: string | null
  run_id?: number
  role?: string
  agent_provider?: string
  agent_model?: string | null
  iteration?: number
  label: string
  state: string | null
  started_at: string | null
  finished_at: string | null
  agentic: boolean
  summary: string | null
  detail: Record<string, unknown>
  detail_path?: string
}

export type AgentConversationEdge = {
  from_id: string
  to_id: string
}

export type AgentConversationWorkflow = {
  id: number
  slug: string
  trigger_kind: string
  trigger_label: string
  state: string
  created_at: string | null
  started_at: string | null
  finished_at: string | null
}

export type AgentConversationGraph = {
  job_id: number
  selected_workflow_id: number | null
  workflows: AgentConversationWorkflow[]
  nodes: AgentConversationNode[]
  edges: AgentConversationEdge[]
}

export function fetchJobAgentConversation(id: string | number, workflowId?: string | number | null) {
  const params = workflowId ? `?workflow_id=${encodeURIComponent(String(workflowId))}` : ""
  return getJson<AgentConversationGraph>(`/api/v1/app/jobs/${id}/agent_conversation${params}`)
}

export function fetchJobAgentConversationNode(path: string) {
  return getJson<{ node: AgentConversationNode }>(path)
}

// Full current file text at a given ref, for on-demand diff-context expansion
// (hidden hunk context, "load whole file"). Reuses the existing source-browser
// endpoint rather than a dedicated one, so it's fetched only when a reviewer
// actually asks for more context on one specific file.
export function fetchJobSourceFileContent(id: string | number, ref: string, path: string) {
  return fetchJobSourceFile(id, ref, path).then((payload) => payload.file?.content ?? null)
}

export function fetchJobSourceFile(id: string | number, ref: string, path: string) {
  const params = new URLSearchParams({ ref, path })
  return getJson<Pick<JobSourcePayload, "file" | "file_error">>(`/api/v1/app/jobs/${id}/source_file?${params.toString()}`)
}

export function fetchJobSourceDiff(id: string, search = "") {
  return getJson<JobSourceDiffPayload>(`/api/v1/app/jobs/${id}/source_diff${search}`)
}

function sourceFileDiffParams(base: string, head: string, path: string, previousPath?: string | null) {
  return new URLSearchParams({ base, head, path, ...(previousPath ? { previous_path: previousPath } : {}) }).toString()
}

export async function fetchJobSourceFileDiff(id: string | number, base: string, head: string, path: string, previousPath?: string | null) {
  const response = await fetch(`/api/v1/app/jobs/${id}/source_file_diff?${sourceFileDiffParams(base, head, path, previousPath)}`, {
    credentials: "same-origin"
  })
  const body = await response.json()
  checkApiVersion(body)
  if (response.ok) return { patch: body.patch as string }
  if (body?.error?.code === "interactive_diff_limit") return { limitMessage: body.error.message as string }
  throw new Error(body?.error?.message || "Unable to load full diff")
}

export function jobSourceFileDiffDownloadUrl(id: string | number, base: string, head: string, path: string, previousPath?: string | null) {
  return `/api/v1/app/jobs/${id}/source_file_diff_download?${sourceFileDiffParams(base, head, path, previousPath)}`
}

// Direct <img src> URL for a raw file's bytes at a given ref -- the browser's
// existing session cookie authenticates the request, so no separate fetch is
// needed to render an image diff thumbnail.
export function jobSourceImageUrl(id: string | number, ref: string, path: string) {
  const params = new URLSearchParams({ ref, path })
  return `/api/v1/app/jobs/${id}/source_image?${params.toString()}`
}

export function fetchDiffReviewVersions(jobId: string | number) {
  return getJson<DiffReviewVersionsPayload>(`/api/v1/app/jobs/${jobId}/diff_review_versions`)
}

export function fetchDiffReviewVersion(jobId: string | number, versionId: number) {
  return getJson<DiffReviewVersionPayload>(`/api/v1/app/jobs/${jobId}/diff_review_versions/${versionId}`)
}

export function fetchDiffReviewComments(jobId: string | number, search = ""): Promise<DiffReviewCommentsPayload> {
  return getJson<DiffReviewCommentsPayload>(`/api/v1/app/jobs/${jobId}/diff_review_comments${search}`).then((payload) => ({
    ...payload,
    comments: payload.comments.map((comment) => ({
      ...comment,
      diff_review_version:
        comment.diff_review_version_id === payload.diff_review_version?.id ? payload.diff_review_version : (comment.diff_review_version ?? null),
      user: payload.users?.[String(comment.user_id)] ?? comment.user ?? null,
      workflow: comment.workflow_id == null ? null : (payload.workflows?.[String(comment.workflow_id)] ?? comment.workflow ?? null)
    }))
  }))
}

export function createDiffReviewComment(jobId: string | number, input: DiffReviewCommentInput) {
  return postJson<DiffReviewCommentsPayload>(`/api/v1/app/jobs/${jobId}/diff_review_comments`, { diff_review_comment: input })
}

export function updateDiffReviewComment(jobId: string | number, commentId: number, input: Partial<DiffReviewCommentInput>, revision?: string | null) {
  return patchJson<DiffReviewCommentsPayload>(diffReviewCommentPath(jobId, commentId, input.diff_review_version_id, undefined, revision), {
    diff_review_comment: input
  })
}

export function resolveDiffReviewComment(jobId: string | number, commentId: number, diffReviewVersionId?: number | null, revision?: string | null) {
  return postJson<DiffReviewCommentsPayload>(diffReviewCommentPath(jobId, commentId, diffReviewVersionId, "resolve", revision))
}

export function replyToDiffReviewComment(
  jobId: string | number,
  commentId: number,
  body: string,
  diffReviewVersionId?: number | null,
  revision?: string | null
) {
  return postJson<DiffReviewCommentsPayload>(diffReviewCommentPath(jobId, commentId, diffReviewVersionId, "reply", revision), { body })
}

export function deleteDiffReviewComment(jobId: string | number, commentId: number, diffReviewVersionId?: number | null, revision?: string | null) {
  return deleteJson<DiffReviewCommentDeletePayload>(diffReviewCommentPath(jobId, commentId, diffReviewVersionId, undefined, revision))
}

export function submitDiffReviewComments(
  jobId: string | number,
  commentIds: number[],
  diffReviewVersionId?: number | null,
  allVersions = false,
  actionRevisions?: Record<string, string | null>
) {
  return postJson<DiffReviewCommentsSubmitPayload>(`/api/v1/app/jobs/${jobId}/diff_review_comments/submit`, {
    comment_ids: commentIds,
    action_revisions: actionRevisions,
    ...(allVersions ? { all_versions: true } : { diff_review_version_id: diffReviewVersionId })
  })
}

export type JobDiscussionChatMessage = string | { context: string; draftNote: string }

export function startJobDiscussionChat(jobId: string | number, message?: JobDiscussionChatMessage) {
  const body = typeof message === "string" ? { message } : message ? { message_context: message.context, draft_note: message.draftNote } : undefined
  return postJson<JobDiscussionChatPayload>(`/api/v1/app/jobs/${jobId}/start_chat`, body)
}

function diffReviewCommentPath(jobId: string | number, commentId: number, diffReviewVersionId?: number | null, action?: string, revision?: string | null) {
  const path = `/api/v1/app/jobs/${jobId}/diff_review_comments/${commentId}${action ? `/${action}` : ""}`
  if (!diffReviewVersionId) return path

  const params = new URLSearchParams({ diff_review_version_id: String(diffReviewVersionId) })
  if (revision !== undefined) params.set("action_revision", revision ?? "")
  return path + "?" + params.toString()
}

export function fetchJobGradeLog(path: string) {
  return getJson<JobGradeLogPayload>(path)
}

export function fetchJobRunArtifacts(
  path: string,
  artifact: JobRunArtifactsPayload["artifact"] = "transcript",
  page = 1,
  afterSequence?: number,
  full = false
) {
  const separator = path.includes("?") ? "&" : "?"
  const after = afterSequence == null ? "" : `&after_sequence=${encodeURIComponent(String(afterSequence))}`
  const fullQuery = full ? "&full=true" : ""
  return getJson<JobRunArtifactsPayload>(`${path}${separator}artifact=${artifact}&page=${page}${after}${fullQuery}`)
}

// ── Typed artifacts ───────────────────────────────────────────────────────────
// TypedArtifact, SchemaErdPayload, MigrationDiffPayload, and the Erd/*
// component types live in "./artifacts" so non-Job API clients (e.g. chats.ts)
// can import them without depending on this module.

export type CoverageArtifact = {
  project?: CoverageProjectIdentity
  summary?: { lines_pct: number | null; branches_pct: number | null; functions_pct: number | null }
  files?: Record<string, { lines_pct: number | null; branches_pct: number | null }>
  diff_annotations?: Record<string, Record<string, "covered" | "uncovered" | "not_executable">>
  pr_delta?: { covered: number; total: number; pct: number | null; uncovered_files: string[] }
  threshold_miss?: boolean
  threshold_miss_details?: { lines_pct: number | null; threshold_lines: number | null; pr_delta_pct: number | null; threshold_pr_lines: number | null }
  coverage_unavailable?: boolean
  sources_status?: Array<{ artifact: string; found: boolean; lines_pct: number | null }>
  hit_map_attached?: boolean
  projects?: CoverageArtifact[]
}

export type CoverageProjectIdentity = {
  id: string
  label: string
  path: string
  coverage_base_path?: string | null
  owner_config_path?: string | null
  target_label?: string | null
}

// Latest sccache compiler-cache stats capture for the Job , mirrors
// Workflow::SccacheArtifact entries normalized through SccacheStatsSummary.
// `summary` fields are individually nullable since the raw
// `sccache --show-stats` shape isn't guaranteed across sccache versions.

export type WorkflowCoverageHitMapPayload = {
  hit_map_attached: boolean
  file: string
  lines: Record<string, number>
}

export function fetchWorkflowCoverageHitMap(workflowId: number, file: string) {
  const params = new URLSearchParams({ file })
  return getJson<WorkflowCoverageHitMapPayload>(`/api/v1/app/workflows/${workflowId}/coverage_hit_map?${params}`)
}

export function postJobCommand(path: string, body?: unknown) {
  return postJson<JobCommandPayload>(path, body)
}

export function patchJobCommand(path: string, body?: unknown) {
  return patchJson<JobCommandPayload>(path, body)
}

export function deleteJobCommand(path: string) {
  return deleteJson<JobCommandPayload>(path)
}

export async function submitJobFeedback(jobId: number, body: string, expectedRevision?: number): Promise<void> {
  await postJson(`/api/v1/app/jobs/${jobId}/chat_feedback`, { body, expected_revision: expectedRevision })
}

export function openJobInCodingMode(path: string, feedback?: string) {
  return postJson<JobCommandPayload>(path, feedback ? { feedback } : undefined)
}

export type PendingFeedbackActionPayload = {
  message: string
  workflow?: { id: number; state: string }
}

export function applyPendingFeedback(jobId: number, commentId: number) {
  return postJson<PendingFeedbackActionPayload>(`/api/v1/app/jobs/${jobId}/pending_feedback/${commentId}/apply`)
}

export function ignorePendingFeedback(jobId: number, commentId: number) {
  return postJson<JobCommandPayload>(`/api/v1/app/jobs/${jobId}/pending_feedback/${commentId}/ignore`)
}

export function replacePendingFeedback(jobId: number, commentId: number, body: string) {
  return postJson<PendingFeedbackActionPayload>(`/api/v1/app/jobs/${jobId}/pending_feedback/${commentId}/replace`, { body })
}

export function retryPendingFeedback(jobId: number, commentId: number) {
  return postJson<PendingFeedbackActionPayload>(`/api/v1/app/jobs/${jobId}/pending_feedback/${commentId}/retry`)
}

export function updateJobPriority(path: string, priority: string) {
  return patchJson<JobCommandPayload>(path, { priority })
}

export function updateJobProviderSetting(path: string, values: { jobProviderSetting: string; model?: string | null; effortLevel?: string | null }) {
  return patchJson<JobCommandPayload>(path, {
    job_provider_setting: values.jobProviderSetting,
    model: values.model || "",
    effort_level: values.effortLevel || ""
  })
}

export function createJobAttachments(path: string, values: { files: File[] }) {
  const formData = new FormData()
  values.files.forEach((file) => formData.append("job_attachment[files][]", file))
  return postForm<JobCommandPayload>(path, formData)
}

export type PickerJobRecord = {
  id: number
  slug?: string
  title: string
  issue_title: string
  state: string
  repository_slug: string
  pr_url: string | null
}

export type PickerJobsPayload = {
  count?: number
  jobs: PickerJobRecord[]
}

export function fetchPickerJobs(params: { state?: string; repo?: string; q?: string; withPr?: boolean; limit?: number } = {}) {
  const searchParams = new URLSearchParams()
  if (params.state) searchParams.set("state", params.state)
  if (params.repo) searchParams.set("repo", params.repo)
  if (params.q) searchParams.set("q", params.q)
  if (params.withPr) searchParams.set("with_pr", "true")
  searchParams.set("fields", "picker")
  searchParams.set("include_active_work", "true")
  searchParams.set("limit", String(params.limit ?? 50))
  return getJson<PickerJobsPayload>(`/api/v1/app/jobs?${searchParams}`)
}

// Path-based — used for both job-scoped previews (JobDetail) and
// repository-scoped "preview main" previews (RepositoryDetail); see
// components/PreviewPanel.tsx.
export function fetchPreview(path: string, options: { includeProjects?: boolean } = {}) {
  // The project list is static while polling; callers that already hold it opt out.
  const url = options.includeProjects === false ? `${path}${path.includes("?") ? "&" : "?"}projects=0` : path
  return getJson<PreviewStatusPayload>(url)
}

export function fetchPreviewLogs(path: string, since?: Record<string, number>) {
  if (!since || Object.keys(since).length === 0) return getJson<PreviewLogsPayload>(path)

  return getJson<PreviewLogsPayload>(`${path}${path.includes("?") ? "&" : "?"}since=${encodeURIComponent(JSON.stringify(since))}`)
}

// Folds an incremental logs response into the previous accumulated one: files
// answered with `incremental` content are appended to what we already have
// (bounded to maxChars); everything else replaces it.
export function mergePreviewLogs(previous: PreviewLogsPayload | undefined, next: PreviewLogsPayload, maxChars = 200_000): PreviewLogsPayload {
  const previousByPath = new Map((previous?.logs ?? []).map((log) => [log.path, log]))
  const logs = next.logs.map((log) => {
    const before = previousByPath.get(log.path)
    if (!log.incremental || !before) return log

    const content = `${before.content}${log.content}`
    return { ...log, content: content.length > maxChars ? content.slice(-maxChars) : content, incremental: false }
  })
  return { ...next, logs }
}

export function previewLogCursor(payload: PreviewLogsPayload | undefined): Record<string, number> {
  const cursor: Record<string, number> = {}
  for (const log of payload?.logs ?? []) {
    if (typeof log.size === "number" && !log.missing) cursor[log.path] = log.size
  }
  return cursor
}

export function startPreview(path: string, projectId?: string | null) {
  return postJson<PreviewActionPayload>(path, projectId ? { project_id: projectId } : undefined)
}

export function stopPreview(path: string) {
  return deleteJson<PreviewActionPayload>(path)
}

export function fetchDeploy(path: string) {
  return getJson<DeployStatusPayload>(path)
}

export function startDeploy(path: string) {
  return postJson<DeployActionPayload>(path)
}
