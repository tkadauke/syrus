import type { EpicStage, WorkStatusPayload } from "../lib/workStatus"
import { ApiError, deleteJson, getJson, patchJson, postForm, postJson } from "./client"
import type { ProviderAvailability } from "./providerAvailability"
import type { TypedArtifact } from "./artifacts"
import type { RuleDraftPreview } from "./permissionRuleDrafts"
import type { PermissionAuthorityReference, PermissionPresentation, SmartPermissionOption } from "./permissionRequests"
import type { Proposer } from "./proposers"
import { readInitialBootstrap } from "./bootstrap"

export type ChatRepository = {
  id: number
  slug: string
  repository_path?: string
}

export type ChatMode = "planning" | "coding" | "local"
export type ChatConversationKind = "direct" | "group"
export type ChatType = "agent" | "group" | "external"

export type ChatParticipant = {
  id: number
  name: string
  avatar_url: string | null
  role: string
}

export type ChatRecord = {
  id: number
  entity_revision?: number
  current_user_id?: number
  user_id?: number
  read_only?: boolean
  title: string | null
  title_pending: boolean
  system_kind?: string | null
  conversation_kind?: ChatConversationKind
  origin_platform?: string | null
  opened_by_coworker?: { id: number; handle: string; name: string } | null
  chat_type?: ChatType
  participants?: ChatParticipant[]
  pinned: boolean
  pinned_context: string | null
  chat_provider?: string | null
  effective_chat_provider?: string
  effective_chat_provider_label?: string
  provider_availability?: ProviderAvailability
  chat_provider_options?: ChatProviderOption[]
  chat_model?: string | null
  available_chat_models?: ChatModelOption[]
  mode?: ChatMode | null
  local_daemon_state?: "connected" | "disconnected" | null
  local_daemon_repo?: string | null
  local_daemon_branch?: string | null
  chat_path: string
  repository: ChatRepository | null
  turn_in_flight?: boolean
  agent_busy?: boolean
  agent_activity?: ChatAgentActivity | null
  turn_retry_state?: ChatTurnRetryState | null
  stop_requested_at: string | null
  last_message_at?: string | null
  suggested_next_step?: string | null
  cumulative_input_tokens: number
  cumulative_output_tokens: number
  cumulative_cost_usd: number
  pending_proposal_count?: number
  confirmed_proposal_count?: number
  active_goal?: ChatGoal | null
  linked_direct_job_count?: number
  scratchpad_items_count?: number
  whiteboard_snapshot_count?: number
  typed_artifact_count?: number
  chat_image_count?: number
  has_chat_images?: boolean
  coding_checkout_uncommitted?: boolean
  coding_checkout_branch?: string | null
  runtime_session_count?: number
  chat_effort?: string | null
  agent_appearance?: ChatAgentAppearance
}

export type ChatAgentAppearance = {
  name: string
  accent_hex: string
  avatar_key: string | null
  avatar_url: string | null
  coworker_id?: number
  coworker_chat_role?: "main" | "side" | "mention"
  side_chat_action_path?: string
}
export type ChatAgentRosterItem = ChatAgentAppearance & {
  id: number
  handle: string
  removable: boolean
  after_reply: "wake" | "quiet"
}

export type ChatMentionable = {
  id: number | string
  handle: string
  display_name: string
  subtitle: string | null
  kind: "human" | "coworker" | "syrus"
  avatar_url: string | null
  avatar_key: string | null
  accent_hex: string | null
  add_to_chat: boolean
}

export type ChatAgentActivity = {
  label: string
  raw_name: string | null
  in_flight: boolean
  elapsed_seconds: number | null
  idle_seconds: number | null
  transcript_bytes: number | null
}

export type ChatTurnRetryState = {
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

export type AttachedCodingJob = {
  id: number
  slug: string
  title: string | null
  state: string
  branch_name: string | null
  checkout_branch: string | null
  checkout_uncommitted: boolean
  can_submit: boolean
  can_cancel: boolean
  app_path: string
}

export type ChatProviderOption = {
  value: string
  label: string
  configured: boolean
  effective_provider: string
  effective_label: string
}

export type ChatModelOption = {
  value: string
  label: string
}

export type ChatNavRecord = {
  id: number
  current_user_id?: number
  user_id?: number
  title: string | null
  title_pending: boolean
  pinned: boolean
  effective_chat_provider?: string
  provider_availability?: ProviderAvailability
  conversation_kind?: ChatConversationKind
  mode?: ChatMode | null
  chat_path: string
  repository: ChatRepository | null
  turn_in_flight?: boolean
  agent_busy?: boolean
  active_goal?: Pick<ChatGoal, "id" | "status"> | null
  coding_checkout_uncommitted?: boolean
  current?: boolean
  unread?: boolean
  pending_proposal_count?: number
  scratchpad_items_count?: number
  job_summary?: ChatJobSummary
  agent_appearance?: ChatAgentAppearance
  last_message_at?: string | null
  created_at?: string
  updated_at?: string
  chat_type?: ChatType
  origin_platform?: string | null
  archived_at?: string | null
  independently_archivable?: boolean
}

export type ChatJobSummary = {
  active_count: number
  outcome: "failed" | "ready" | null
  jobs: ChatJobSummaryRow[]
  epics: Record<string, ChatJobSummaryEpic>
}

export type ChatJobSummaryEpic = {
  id: number
  slug: string
  title?: string | null
  total: number
  state_counts: Record<string, number>
  needs_attention: boolean
}

export type ChatJobSummaryRow = {
  id: number
  epic_id?: number
  slug: string
  state: string
  work_status?: WorkStatusPayload
  step?: string
  group?: "running" | "failed" | "ready"
  started_at?: string
  finished_at?: string
  app_path: string
}

export type ChatSystemMessage = {
  tone: "success" | "warning" | "error" | "neutral"
  label: string
  body: string
  body_format?: "plain" | "markdown"
  prominent?: boolean
  cta?: {
    label: string
    path: string
  }
}

export type ChatMcpHealth = {
  name: string
  status: string
  available_tools: string[]
  pending_tools: string[]
  unavailable_tools: string[]
}

export type ChatProposalInsertion = {
  insert_after_job_id: number
  insert_after_slug: string | null
  insert_before_job_id: number | null
  insert_before_slug: string | null
}

export type ChatProposal = {
  id: number
  kind: string
  kind_label: string
  state: string
  state_label: string
  title: string
  slug: string
  body: string
  body_path?: string
  proposed: boolean
  resolved: boolean
  epic_bundle: boolean
  scoped_repository_slug: string | null
  dependency_slugs?: string[]
  dependencies: ChatProposalDependency[]
  has_dependencies: boolean
  target_epic_id: number | null
  target_epic_label: string | null
  insertion?: ChatProposalInsertion | null
  route_to_backlog?: boolean
  route_label?: string
  investigation?: boolean
  provider_setting?: string | null
  priority?: string
  planned_execution?: PlannedExecution | null
  app_update_path: string
  app_confirm_path: string
  app_reject_path: string
  depends_on_job_ids?: number[]
  dependency_requirements?: ChatProposalDependencyRequirement[]
  depends_on_epic_ids?: number[]
  goal_provenance?: GoalProvenance | null
  proposer?: Proposer | null
  media_ids?: string[]
  materialized_label: string | null
  materialized_path: string | null
  materialized?: ChatProposalMaterialized | null
  materialized_epic_state?: string | null
  materialized_epic_state_path?: string | null
  active_children_count?: number
  children?: ChatProposalChild[]
}

export type ChatProposalDependency = {
  epic_id?: number
  slug: string
  title: string
  display_label?: string
  state: string
  confirmed: boolean
  anchor_message_id?: number | null
  materialized_label?: string | null
  materialized_path?: string | null
}

export type ChatProposalMaterialized =
  | { kind: "job"; job_id: number; job_title: string | null; job_state: string | null }
  | { kind: "epic"; epic_id: number; epic_title: string | null; child_jobs: Array<{ job_id: number | null; title: string | null }> }
  | { kind: "rejected"; reason: string }

export type ChatProposalChild = {
  id: number
  title: string
  slug: string
  body: string
  body_path?: string
  state: string
  state_label: string
  proposed: boolean
  repository_slug: string | null
  dependencies: string[]
  depends_on_job_ids?: number[]
  dependency_requirements?: ChatProposalDependencyRequirement[]
  depends_on_epic_ids?: number[]
  provider_setting?: string | null
  priority?: string
  planned_execution?: PlannedExecution | null
  goal_provenance?: GoalProvenance | null
  proposer?: Proposer | null
  media_ids?: string[]
  dependency_details?: ChatProposalChildDependency[]
  app_update_path: string
  app_reject_path: string
}

export type PlannedExecution = {
  project_label?: string | null
  target_label?: string | null
  capabilities?: Record<string, string[] | null | undefined> | null
  source?: string | null
}

export type GoalProvenance = {
  chat_goal_id: number
  prompt_snapshot: {
    prompt?: string | null
    completion_condition?: string | null
    mode_snapshot?: Record<string, unknown>
    approval_policy?: string | null
    auto_file_proposals?: boolean
    auto_submit_jobs?: boolean
    [key: string]: unknown
  }
}

export type ChatGoal = {
  id: number
  chat_session_id: number
  user_id: number
  repository_id: number | null
  prompt: string
  completion_condition: string | null
  mode_snapshot: Record<string, unknown>
  status: "active" | "paused" | "completed" | "cancelled" | "blocked"
  approval_policy: "manual" | "auto"
  auto_file_proposals: boolean
  auto_submit_jobs: boolean
  iteration_count: number
  terminal_at: string | null
  terminal_reason: string | null
  terminal_details: Record<string, unknown> | null
  created_at: string
  updated_at: string
}

export type ChatGoalInput = {
  prompt?: string
  completion_condition?: string | null
  approval_policy?: ChatGoal["approval_policy"]
  auto_file_proposals?: boolean
  auto_submit_jobs?: boolean
  repository_id?: number | string | null
}

export type ChatProposalUpdateInput = {
  title: string
  body: string
  dependency_slugs: string[]
  depends_on_job_ids: number[]
  dependency_requirements?: ChatProposalDependencyRequirement[]
  depends_on_epic_ids: number[]
  media_ids?: string[]
  target_epic_id?: number | null
  route_to_backlog?: boolean
}

export type ChatProposalDependencyRequirement = {
  job_id?: number
  proposal_slug?: string
  satisfaction_mode: "success" | "landed" | "closed" | "deployment_stage"
  required_deployment_stage_name?: string | null
}

export type ChatMediaSnapshot = {
  id: number
  name: string | null
  snapshot_kind: "manual" | "auto_clear" | "auto_before_load"
  element_count: number
  created_at: string
}

export type ChatMediaImage = {
  id: number
  title: string
  filename: string | null
  content_type: string
  image_url: string
  thumbnail_url?: string | null
  // Legacy tool-result payloads can still carry this alias. The media API no
  // longer emits it.
  file_path?: string | null
}

export type ChatMediaPagination = {
  offset: number
  limit: number
  has_more: boolean
  next_offset: number | null
}

export type ChatMediaArtifactSummary = Omit<TypedArtifact, "payload"> & Partial<Pick<TypedArtifact, "payload">>

export type ChatMediaPayload = {
  snapshots: ChatMediaSnapshot[]
  chat_images: ChatMediaImage[]
  typed_artifacts: ChatMediaArtifactSummary[]
  pagination?: {
    chat_images: ChatMediaPagination
    typed_artifacts: ChatMediaPagination
  }
  whiteboard_has_unsaved_content: boolean
}

export type ChatProposalSearchResult = {
  job_target: boolean
  id: number
  slug: string
  title: string
  state?: string
}

export type ChatJobDependencySearchResult = {
  id: number
  title?: string | null
  issue_title?: string | null
}

export type ChatEpicDependencySearchResult = {
  id: number
  number?: number
  title: string
  display_number?: string
}

export type ChatProposalChildDependency = {
  slug: string
  title: string
  scope: "sibling" | "cross_card"
  confirmed: boolean
  materialized_label?: string | null
  materialized_path?: string | null
}

export type ChatStructuredTool = {
  name: string
  raw_name: string
  display_label: string
  argument_summary: string
  raw_payload: unknown
  result_kind?: ChatToolResultKind
  result_summary?: string
  summary_metadata?: ChatToolSummaryMetadata
  payload: unknown
  proposal_reference: string | null
  proposal_state_label: string | null
}

export type ChatToolResultKind = "empty" | "text" | "json" | "list" | "record" | "error" | "unknown"

export type ChatToolSummaryMetadata = Record<string, string | number | boolean | null>

export type ChatCrossChatBridgeDirection = "outbound" | "inbound" | "closed"

export type ChatCrossChatBridge = {
  thread_id: number
  direction: ChatCrossChatBridgeDirection
  counterpart_chat_session_id: number
  counterpart_chat_title: string | null
}

export type ChatMessageItem = {
  type: "message"
  id: number
  entity_revision?: number
  role: "user" | "assistant" | "tool_use" | "tool_result" | "system"
  tool_name?: string | null
  content?: unknown
  text: string
  mentions?: ChatMessageMention[]
  bookmarkable: boolean
  pinnable?: boolean
  created_at?: string
  attachments?: ChatAttachmentRef[]
  video_walkthrough_id?: number
  chat_shell_command?: ChatShellCommandResult | null
  proposal?: ChatProposal | null
  pending_action?: ChatPendingActionInline | null
  pending_action_retired?: boolean
  pending_action_retirement_hides_message?: boolean
  sender_user?: { id: number; name: string } | null
  sidechain?: boolean
  parent_tool_use_id?: string | null
  cross_chat_bridge?: ChatCrossChatBridge | null
  client_idempotency_key?: string
  plugin_message?: { component: string; data?: unknown } | null
  scoped_event_turn?: ChatScopedEventTurn | null
}

export type ChatScopedEventTurn = {
  id: number
  disposition: "active" | "delivered" | "dismissed" | "failed"
  dismissal_reason: string | null
  subject: { kind: "job" | "epic" | "workflow"; id: number; label: string; path: string } | null
  created_at: string | null
  dismissed_at: string | null
}

export type TruncatedChatMessageContent = {
  truncated: true
  content_path: string
}

export type FullChatMessageContent = {
  content: unknown
  chat_shell_command_output: string | null
}

export type ChatMessageMention = {
  kind: "human" | "coworker" | "syrus"
  id: number | string
  handle: string
  start: number
  end: number
}

export type ChatPendingActionInline = {
  id: number
  action: string | null
  state: ChatPendingActionState
  label: string
  detail: string | null
  execution_status?: string | null
  execution_step?: string | null
  execution_error?: string | null
  reason?: string | null
  before_snapshot?: Record<string, unknown>
  after_snapshot?: Record<string, unknown>
  outcome?: Record<string, unknown>
  review?: Record<string, unknown>
  request_kind?: "legacy_action" | "authorization_request"
  authorization_items?: ChatAuthorizationItem[]
  authorization_presentation?: PermissionPresentation
  /** Readable canonical preview of a permission-management call (grant/deny/lease). */
  permission_rule_preview?: RuleDraftPreview | null
  resource_title?: string
  resource_url?: string
  document?: ChatPendingActionDocument
  app_confirm_path: string
  app_update_path?: string | null
  app_reject_path: string
  app_cancel_path?: string
}

export type ChatRenderMessageItem = ChatMessageItem & {
  tool?: ChatStructuredTool
  system?: ChatSystemMessage
}

export type ChatToolGroupCall = {
  message_id: number
  content_path?: string
  tool_name: string
  raw_name: string
  detail: string
  display_label: string
  progress_label: string
  raw_payload: unknown
  result_body: string
  result_settled?: boolean
  // Stamped by ChatDanglingToolCallCloser on a synthetic result it wrote to
  // close a tool call that never returned. True means ordinary bookkeeping
  // (the turn ended or the operator cancelled); false means the turn failed
  // and the reader needs to see it. Absent on rows written before the closer
  // stamped it.
  result_benign_cleanup?: boolean
  // Best-effort JSON.parse of the tool result's complete, untruncated text
  // (see fullResultBodyUnbounded) -- `result_body` itself is a
  // display-bounded preview (fullResultBody/toolResultPreview) that can cut
  // a long single-line JSON result mid-object, so plugin tool cards must
  // parse from here, not from result_body . Undefined for
  // builders (e.g. the admin transcript grouper) that haven't computed it;
  // treat that the same as null.
  result_json?: unknown
  // Bounded, normalized results from earlier calls that dedicated cards may
  // use for display context (for example resolving a tag id from list_tags).
  prior_results?: Readonly<Record<string, unknown>>
  result_error: boolean
  result_kind: ChatToolResultKind
  result_summary: string
  context_calls?: ChatToolContextCall[]
  summary_metadata?: ChatToolSummaryMetadata
  // Live current state of the ChatPendingAction this call's tool_use
  // message is anchored to (ChatPendingAction::anchor_to_tool_call! always
  // anchors onto the tool_use message, not the paired tool_result;
  // message.pending_action is re-serialized fresh on every fetch) --
  // undefined until the tool_use message is processed, null once settled
  // if the call never created a pending action.
  pending_action?: ChatPendingActionInline | null
  // Nested subagent tool-call groups spawned by this call (e.g. an Agent/Task
  // invocation whose own Read/Bash/Grep calls interleave with its result).
  nested?: ChatToolGroupItem[]
  scoped_event_turn?: ChatScopedEventTurn | null
}

export type ChatToolContextCall = { tool_name: string; input: unknown; result: unknown }

export type ChatToolGroupItem = {
  type: "tool_group"
  tool: string
  calls: ChatToolGroupCall[]
  summary_label?: string
  outcome_label?: string
  prominent?: boolean
  collapsed_by_default?: boolean
  scoped_event_turn?: ChatScopedEventTurn | null
}

export type ChatScopedEventAuditItem = {
  type: "scoped_event_audit"
  event: ChatScopedEventTurn
  items: Array<ChatRenderMessageItem | ChatToolGroupItem>
}

export type ChatRenderItem = ChatRenderMessageItem | ChatToolGroupItem

export type ChatBookmark = {
  id: number
  label: string
  chat_message_id: number
  anchor_message_id?: number
}

export type ChatMessagePin = {
  id: number
  chat_message_id: number
  text: string
  role: string
  created_at: string
}

export type ChatPendingAction = {
  id: number
  label: string
  detail: string | null
  state: ChatPendingActionState
  action: string | null
  action_type: string | null
  execution_status?: string | null
  execution_step?: string | null
  execution_error?: string | null
  reason?: string | null
  outcome?: Record<string, unknown>
  review?: Record<string, unknown>
  request_kind?: "legacy_action" | "authorization_request"
  authorization_items?: ChatAuthorizationItem[]
  authorization_presentation?: PermissionPresentation
  /** Readable canonical preview of a permission-management call (grant/deny/lease). */
  permission_rule_preview?: RuleDraftPreview | null
  before_snapshot?: Record<string, unknown>
  after_snapshot?: Record<string, unknown>
  chat_message_id?: number | null
  resource_title?: string
  resource_url?: string
  document?: ChatPendingActionDocument
  app_confirm_path: string
  app_update_path?: string | null
  app_reject_path: string
  app_cancel_path: string
}

export type ChatAuthorizationItem = {
  id: number
  kind: "capability_possession" | "operation"
  state: "pending" | "approved" | "denied" | "cancelled" | "non_actionable"
  capability: string
  operation?: string | null
  effects: string[]
  prerequisite_ids: number[]
  presentation?: PermissionPresentation
  smart_option?: SmartPermissionOption | null
  smart_options?: SmartPermissionOption[]
  resulting_authority?: PermissionAuthorityReference | null
  app_decision_path: string
  app_smart_decision_path?: string
}

export type ChatPendingActionDocument = {
  id: number
  title: string
  repository_id?: number | null
  repository_slug?: string | null
  content_type?: string | null
  size_bytes?: number | null
  url?: string | null
}

export type ChatPendingActionState = "queued" | "pending" | "confirming" | "confirmed" | "rejected" | "cancelled" | "failed"

export type ChatPendingActionGroupState = "pending" | "confirming" | "confirmed" | "rejected" | "dismissed"

export type ChatPendingActionGroupMember = {
  id: number
  label: string
  detail?: string | null
  state: ChatPendingActionState
  outcome?: "applied" | "skipped" | "failed" | null
  chat_message_id?: number | null
  execution_error?: string | null
}

export type ChatPendingActionGroup = {
  id: number
  label: string
  state: ChatPendingActionGroupState
  reason?: string | null
  chat_message_id?: number | null
  members: ChatPendingActionGroupMember[]
  app_confirm_path: string
  app_reject_path: string
  app_dismiss_path: string
}

export type ChatAgentSubQuestion = {
  question: string
  options: string[] | null
  multiple: boolean
}

export type ChatAgentQuestion = {
  id: number
  chat_scoped_event_id?: number | null
  questions: ChatAgentSubQuestion[]
  asked_at: string | null
  app_answer_path: string
}

// Index-aligned with ChatAgentQuestion.questions: a string for single-select
// or free-text sub-questions, a non-empty string array for multi-select ones.
export type ChatAgentQuestionAnswer = string | string[]

export type ChatQueuedMessage = {
  id: number
  text: string
  attachments?: ChatDraftAttachment[]
  created_at: string | null
  app_update_path: string
  app_delete_path: string
}

export type ChatScratchpadItem = {
  id: number
  content: string
  text?: string
  attachments?: ChatDraftAttachment[]
  app_update_path: string
  app_delete_path: string
}

export type ChatDraftAttachment = {
  id: number
  name: string
  mime_type: string
  size: number
  url: string
}

export type ChatDraftMessage = {
  text: string
  attachments?: ChatDraftAttachment[]
}

type ChatDraftMessageInput = {
  text: string
  attachments?: Array<ChatMessageAttachmentInput | ChatDraftAttachment>
}

export type ChatDocumentScope = {
  id: number
  title: string
  repository_slug: string | null
}

export type ChatWhiteboardElement = Record<string, unknown>
export type ChatWhiteboardAppState = Record<string, unknown>
export type ChatWhiteboardFiles = Record<string, Record<string, unknown>>

export type ChatWhiteboardPayload = {
  scene_json: ChatWhiteboardScene
  version: number
}
export type ChatWhiteboardVersionPayload = { version: number }

export type ChatWhiteboardScene = {
  elements: ChatWhiteboardElement[]
  appState: ChatWhiteboardAppState
  files: ChatWhiteboardFiles
}

export type WhiteboardSnapshot = {
  id: number
  name: string | null
  snapshot_kind: "manual" | "auto_clear" | "auto_before_load"
  element_count: number
  created_at: string
  scene_json?: ChatWhiteboardScene
}

export type WhiteboardSnapshotsPayload = {
  whiteboard_snapshots: WhiteboardSnapshot[]
  pagination?: { page: number; per_page: number; total: number; total_pages: number; has_next_page: boolean; has_previous_page: boolean }
}

export type CreateChatInput = {
  // Omit this to let the backend choose the default repository. Pass null or
  // an empty picker value to create an explicitly repositoryless chat.
  repositoryId?: string | number | null
  text: string
  attachments?: ChatMessageAttachmentInput[]
  chatProvider?: string | null
}

export type NewChatPayload = {
  default_repository_id: number | null
  repositories: ChatRepository[]
  effective_chat_provider?: string | null
  effective_chat_provider_label?: string | null
  chat_provider_options?: ChatProviderOption[]
}

export type ChatMessageAttachmentInput = {
  id: number
  name: string
  mimeType: string
  size: number
  url: string
}

export type ChatAttachmentRef = { id?: number; name: string; mime_type: string; size?: number; url: string }

export type ChatCreatedPayload = {
  message: string
  redirect_to: string
  chat: ChatNavRecord
  agent_appearances?: Record<string, ChatAgentAppearance>
}

export const NEW_CHAT_PICKER_STALE_TIME = 10 * 60 * 1000

export type ChatBranchPayload = {
  id: number
  app_path: string
}

export type ChatGroupRecord = {
  key: string
  label: string
  repository_id: number | null
  group_by?: ChatSidebarGroupBy | "shared" | "plugin"
  group_value?: string | null
  chats: ChatNavRecord[]
  has_more: boolean
}

export type ChatSidebarGroupBy = "date" | "repository" | "status" | "mode" | "chat_type" | "agent"
export type ChatSidebarSortBy = "name" | "date_created" | "last_activity"
export type ChatSidebarPerGroup = 5 | 10 | 15 | 20

export type ChatSidebarAgentOption = {
  value: string
  label: string
}

export type ChatSidebarSettings = {
  show_archived: boolean
  group_by: ChatSidebarGroupBy
  chat_types: ChatType[]
  sort_by: ChatSidebarSortBy
  show_empty_groups: boolean
  unread_only: boolean
  per_group: ChatSidebarPerGroup
}

export const DEFAULT_CHAT_SIDEBAR_SETTINGS: ChatSidebarSettings = {
  show_archived: false,
  group_by: "repository",
  chat_types: [],
  sort_by: "last_activity",
  show_empty_groups: false,
  unread_only: false,
  per_group: 10
}

export type ChatsIndexPayload = {
  groups: ChatGroupRecord[]
  groups_has_more?: boolean
  groups_next_offset?: number | null
  available_chat_types?: ChatType[]
  available_agents?: ChatSidebarAgentOption[]
  repositories?: ChatRepository[]
  agent_appearances?: Record<string, ChatAgentAppearance>
  provider_availability?: Record<string, ProviderAvailability>
}

export type MoreChatsPayload = {
  chats: ChatNavRecord[]
  has_more: boolean
  agent_appearances?: Record<string, ChatAgentAppearance>
  provider_availability?: Record<string, ProviderAvailability>
}

export type ChatShellCommandOutcome = "succeeded" | "failed" | "killed" | "error"

// Embedded on the completion message a `!` command posts to the chat
// transcript (App::ChatMessagePayload#chat_shell_command_json, the chat shell-command cancellation feature).
// Unlike ChatShellCommandRecord below, this is always a finished command —
// there is no `running`/`cancellable` state to track once it's rendered here.
export type ChatShellCommandResult = {
  id: number
  command: string
  output: string | null
  output_truncated?: boolean
  output_path?: string
  outcome: ChatShellCommandOutcome | null
  exit_status: number | null
  started_at: string | null
  finished_at: string | null
}

// Mirrors ChatShellCommandsController#shell_command_json (the chat shell-command cancellation feature).
export type ChatShellCommandRecord = {
  id: number
  chat_session_id: number
  command: string
  output: string | null
  outcome: ChatShellCommandOutcome | null
  exit_status: number | null
  started_at: string | null
  finished_at: string | null
  running: boolean
  cancellable: boolean
}

export type ChatWalkthroughMedia = {
  id: number
  title: string
  state: string
  duration_seconds: number | null
  byte_size: number | null
  error_message: string | null
  has_video: boolean
  created_at: string
}

export type ChatPreviewPanelVersion = {
  id: number
  created_at: string
  entry_path: string
  entry_content_type: string
  entry_viewer_kind: ChatPreviewPanelViewerKind
}

export type PreviewExecutionMode = "static" | "interactive"
export type ChatPreviewPanelVisibility = "private" | "public"
export type ChatPreviewPanelViewerKind = "html" | "markdown" | "pdf" | "image" | "unsupported"

export type PreviewPanelPayload = {
  id: number
  title: string
  file_count: number
  url: string
  visibility: ChatPreviewPanelVisibility
  app_visibility_path: string
  app_export_path: string
  app_file_base_path: string
  app_token_path: string
  current_version_id: number | null
  entry_path: string
  entry_content_type: string
  entry_viewer_kind: ChatPreviewPanelViewerKind
  // Server-owned execution policy: the default mode and, per mode, the iframe
  // `sandbox` attribute the frame must use. Optional so older cached payloads
  // fall back to the strictest interactive sandbox.
  execution_mode?: PreviewExecutionMode
  execution_modes?: Record<PreviewExecutionMode, string>
  versions: ChatPreviewPanelVersion[]
}

export type ChatPreviewPanel = PreviewPanelPayload & {
  app_close_path: string
}

export type ChatPreviewPanelFileContent = {
  content: string | null
  binary: boolean
  too_large: boolean
  content_type: string
}

export type ChatPreviewPanelAccessToken = {
  token: string
  // The disposable origin this token is valid on.
  url: string
  expires_in: number
  // Value for the iframe `allow` attribute: the device features granted when
  // this token was minted (empty unless the user granted one).
  allow?: string
}

export type ChatWorkspaceTab = {
  id: string
  label: string
  label_key: string | null
  component: string
  order: number
  closable?: boolean
  data?: Record<string, unknown>
}

export type CodingFilesPayload = {
  files: string[]
  checkout_branch: string | null
}

export type CodingCommit = {
  sha: string
  date: string
  message: string
}

export type CodingCommitsPayload = {
  commits: CodingCommit[]
}

export type CodingFileContentPayload = {
  path: string
  content: string | null
  binary: boolean
  too_large: boolean
  size?: number
  preview_kind?: "markdown" | "image" | "pdf" | "html"
}

export type RepositoryHtmlPreviewPayload = {
  panel: PreviewPanelPayload
  execution_mode: PreviewExecutionMode
  mode_source: "default" | "override"
  revision: string
  version_id: number
  root: string
  entry: string
  skipped: { path: string; reason: string }[]
  truncated: boolean
}

// Snapshots a checked-in HTML file (at `ref`, or the live checkout) behind the
// shared preview engine. Without `mode` the server applies the user's stored
// repository default and answers 409 `preview_mode_required` for "ask".
export function openCodingHtmlPreview(path: string, filePath: string, ref?: string | null, mode?: PreviewExecutionMode | null) {
  const params = new URLSearchParams({ path: filePath })
  if (ref) params.set("ref", ref)
  if (mode) params.set("mode", mode)
  return postJson<RepositoryHtmlPreviewPayload>(`${path}?${params}`)
}

// Ends one mounted preview frame's session: its session-only and unused
// once-grants stop being honored. Standing ("always") grants are untouched.
export function endPreviewViewerSession(viewerId: string) {
  return deleteJson<void>(`/api/v1/app/preview_capabilities/sessions/${encodeURIComponent(viewerId)}`)
}

export function codingFilePreviewUrl(basePath: string, filePath: string, ref?: string | null) {
  const params = new URLSearchParams({ path: filePath })
  if (ref) params.set("ref", ref)
  return `${basePath}?${params}`
}

export type CodingDiffPayload = {
  diff: string
  mode: "cumulative" | "turn"
  checkout_branch: string | null
}

export type ChatPayload = {
  additional_resolved?: number
  message?: string | null
  chat_capabilities?: { mode_selection?: boolean }
  agent_appearance?: ChatAgentAppearance
  agent_roster?: ChatAgentRosterItem[]
  chat: ChatRecord
  chat_available: boolean
  chat_provider_display_name?: string
  // Coding Mode only (the chat shell-command cancellation feature): the chat session's currently-running `!`
  // command, if any, so the composer can rehydrate its command-mode stop
  // control across a remount (e.g. a desktop/mobile breakpoint crossing)
  // instead of relying solely on its own local state.
  chat_shell_command_in_flight?: ChatShellCommandRecord | null
  switching_provider: boolean
  has_more_older: boolean
  pending_proposal_count?: number
  active_goal?: ChatGoal | null
  attached_coding_job?: AttachedCodingJob | null
  messages: ChatMessageItem[]
  bookmarks: ChatBookmark[]
  recent_chats: ChatNavRecord[]
  pending_actions: ChatPendingAction[]
  pending_action_groups?: ChatPendingActionGroup[]
  agent_questions: ChatAgentQuestion[]
  queued_messages: ChatQueuedMessage[]
  scratchpad_items: ChatScratchpadItem[]
  // Contributed by the video_walkthroughs plugin; absent when it is off, which
  // is what hides the composer's video intake.
  video_walkthroughs?: ChatWalkthroughMedia[]
  preview_panels: ChatPreviewPanel[]
  workspace_tabs: ChatWorkspaceTab[]
  documents_in_scope?: ChatDocumentScope[]
  whiteboard?: {
    version: number
    elements: ChatWhiteboardElement[]
    appState: ChatWhiteboardAppState
    files: ChatWhiteboardFiles
    loaded?: boolean
  }
  speech_to_text?: ChatSpeechToTextCapability
  paths: {
    credentials_path: string
    repositories_path: string
    app_messages_path: string
    app_message_path: string
    app_rename_path: string
    app_delete_path?: string
    app_clear_path: string
    app_branch_path: string
    app_share_path: string
    app_enqueue_message_path: string
    app_scheduled_messages_path: string
    app_retry_turn_path?: string
    app_stop_path: string
    app_daemon_connection_path: string
    app_switch_provider_path: string
    app_bookmarks_path: string
    app_bookmarks_index_path?: string
    app_video_walkthroughs_path?: string
    app_video_walkthrough_retry_path?: string
    app_speech_to_text_batch_path?: string
    app_speech_to_text_stream_path?: string
    app_create_coding_handoff_path?: string
    app_whiteboard_path: string
    app_scratchpad_reorder_path: string
    app_cancel_coding_checkout_path?: string
    app_coding_files_path?: string
    app_coding_relay_refresh_path?: string
    app_coding_commits_path?: string
    app_coding_file_path?: string
    app_coding_file_preview_path?: string
    app_coding_html_preview_path?: string
    app_coding_diff_path?: string
    app_source_file_path?: string
    app_source_file_raw_path?: string
  }
  gemini_configured?: boolean
  coding_mode_enabled: boolean
  local_mode_enabled: boolean
  local_tunnel_connected: boolean
}

export type ChatMetadataUpdatePayload = {
  message?: string | null
  chat: Partial<ChatRecord> & Pick<ChatRecord, "id">
} & Partial<Omit<ChatPayload, "chat" | "message" | "messages">>

export type ChatPayloadUpdate = ChatPayload | ChatMetadataUpdatePayload

export type ChatProposalMutationPayload = {
  message?: string | null
  proposal?: ChatProposal | null
  messages?: ChatMessageItem[]
  pending_proposal_count?: number
}

export type ChatProposalUpdatePayload = ChatPayloadUpdate & { proposal?: ChatProposal | null; parent_proposal?: ChatProposal }

export type ChatSpeechToTextCapability = {
  enabled: boolean
  backend?: {
    configured: boolean
    unavailable_reason?: string
  }
  modes: {
    backend_streaming: { available: boolean; unavailable_reason?: string }
    backend_batch: { available: boolean; unavailable_reason?: string }
    browser: { available: boolean }
  }
}

export type ChatMessagesPayload = {
  has_more_older: boolean
  messages: ChatMessageItem[]
}

export type SharedChatPayload = {
  chat: {
    id: number
    title: string | null
  }
  messages: ChatMessageItem[]
  // Mockup panels with chat-scoped, share-token-bearing token/file paths.
  preview_panels?: ChatPreviewPanel[]
  has_more_older: boolean
  before_id: number | null
}

export type ShareChatPayload = {
  share_url: string
}

export type ChatShareTarget = {
  id?: number
  target_type: string
  target_id: number
  user_id?: number
  kind: string
  name: string
  handle: string | null
  avatar_url: string | null
  repository_access_warning: boolean
}

export function fetchChatShares(chatId: number | string) {
  return getJson<{ shares: ChatShareTarget[] }>(`/api/v1/app/chats/${chatId}/shares`)
}

export function fetchChatShareCandidates(chatId: number | string, query: string) {
  return getJson<{ targets: ChatShareTarget[] }>(`/api/v1/app/chats/${chatId}/share_candidates?q=${encodeURIComponent(query)}`)
}

export function fetchChatMentionables(chatId: number | string, query: string) {
  return getJson<{ mentionables: ChatMentionable[] }>(`/api/v1/app/chats/${chatId}/mentionables?q=${encodeURIComponent(query)}`)
}

export function addChatAgent(chatId: number | string, coworkerId: number) {
  return postJson<{ agent: ChatAgentRosterItem }>(`/api/v1/app/chats/${chatId}/agents/${coworkerId}`)
}

export function removeChatAgent(chatId: number | string, coworkerId: number) {
  return deleteJson<void>(`/api/v1/app/chats/${chatId}/agents/${coworkerId}`)
}

export function updateChatAgent(chatId: number | string, coworkerId: number, afterReply: "wake" | "quiet") {
  return patchJson<{ agent: ChatAgentRosterItem }>(`/api/v1/app/chats/${chatId}/agents/${coworkerId}`, { after_reply: afterReply })
}

export function createChatShare(chatId: number | string, target: Pick<ChatShareTarget, "target_type" | "target_id">) {
  return postJson<{ shares: ChatShareTarget[] }>(`/api/v1/app/chats/${chatId}/shares`, target)
}

export function deleteChatShare(chatId: number | string, shareId: number) {
  return deleteJson<{ shares: ChatShareTarget[] }>(`/api/v1/app/chats/${chatId}/shares/${shareId}`)
}

export type ChatSearchMatch = {
  message_id: number
  role: "user" | "assistant" | "tool_use" | "tool_result" | "system" | string
  snippet: string | null
  created_at: string | null
  author?: { id: number; name: string; handle?: string; accent_hex?: string; avatar_key?: string | null; avatar_url?: string | null }
}

export type ChatSearchResult = {
  chat_session_id: number
  chat_title: string
  badges: ChatResultBadge[]
  top_matches?: ChatSearchMatch[]
  total_match_count?: number
  has_more_matches?: boolean
}

export type ChatResultBadge = {
  kind: string
  id: number | string
  name: string
}

export type ChatSearchPayload = {
  results: ChatSearchResult[]
  total: number
  page: number
  per_page: number
}

export type ChatSearchMessagesPayload = {
  matches: ChatSearchMatch[]
  has_more: boolean
}

export function fetchChat(id: string, search = "") {
  return getJson<ChatPayload>(`/api/v1/app/chats/${id}${search}`).then((payload) => {
    const capabilities = readInitialBootstrap()?.chat_capabilities
    const legacy = payload as ChatPayload & {
      turn_in_flight?: boolean
      agent_busy?: boolean
      agent_activity?: ChatAgentActivity | null
      turn_retry_state?: ChatTurnRetryState | null
    }
    return {
      ...payload,
      // Full chat responses always include this collection, but normalize at
      // the network boundary so mixed-version deploys and stale cached
      // responses cannot crash consumers before the next refresh.
      recent_chats: Array.isArray(payload.recent_chats) ? payload.recent_chats : [],
      chat: {
        ...payload.chat,
        chat_provider_options: capabilities?.chat_provider_options ?? payload.chat.chat_provider_options,
        available_chat_models: capabilities?.available_chat_models?.[payload.chat.effective_chat_provider || ""] ?? payload.chat.available_chat_models,
        turn_in_flight: payload.chat.turn_in_flight ?? legacy.turn_in_flight ?? false,
        agent_busy: payload.chat.agent_busy ?? legacy.agent_busy ?? false,
        agent_activity: payload.chat.agent_activity ?? legacy.agent_activity ?? null,
        turn_retry_state: payload.chat.turn_retry_state ?? legacy.turn_retry_state ?? null
      },
      paths: payload.paths?.app_message_path ? payload.paths : { ...chatPaths(payload.chat.id), ...(payload.paths || {}) },
      speech_to_text: capabilities?.speech_to_text ?? payload.speech_to_text,
      coding_mode_enabled: capabilities?.coding_mode_enabled ?? payload.coding_mode_enabled ?? false,
      local_mode_enabled: capabilities?.local_mode_enabled ?? payload.local_mode_enabled ?? false
    }
  })
}

export function fetchFullChatMessageContent(path: string) {
  return getJson<FullChatMessageContent>(path)
}

export function chatPaths(chatId: string | number): ChatPayload["paths"] {
  const base = `/api/v1/app/chats/${encodeURIComponent(String(chatId))}`
  return {
    credentials_path: "/credentials",
    repositories_path: "/repositories",
    app_messages_path: `${base}/messages`,
    app_message_path: `${base}/message`,
    app_rename_path: `${base}/rename`,
    app_delete_path: base,
    app_clear_path: `${base}/messages`,
    app_branch_path: `${base}/branch`,
    app_share_path: `${base}/share`,
    app_enqueue_message_path: `${base}/queued_messages`,
    app_scheduled_messages_path: `${base}/scheduled_messages`,
    app_retry_turn_path: `${base}/retry_turn`,
    app_stop_path: `${base}/stop`,
    app_daemon_connection_path: `${base}/daemon_connection`,
    app_switch_provider_path: `${base}/switch_provider`,
    app_bookmarks_path: `${base}/bookmarks`,
    app_bookmarks_index_path: `${base}/bookmarks`,
    app_scratchpad_reorder_path: `${base}/scratchpad_items/reorder`,
    app_speech_to_text_batch_path: `${base}/speech_to_text`,
    app_speech_to_text_stream_path: `${base}/speech_to_text/stream`,
    app_create_coding_handoff_path: `${base}/coding_handoff`,
    app_whiteboard_path: `${base}/whiteboard`,
    app_cancel_coding_checkout_path: `${base}/coding_checkout`,
    app_coding_files_path: `${base}/coding_files`,
    app_coding_relay_refresh_path: `${base}/coding_relay_refresh`,
    app_coding_commits_path: `${base}/coding_commits`,
    app_coding_file_path: `${base}/coding_file`,
    app_coding_file_preview_path: `${base}/coding_file_preview`,
    app_coding_html_preview_path: `${base}/coding_html_preview`,
    app_coding_diff_path: `${base}/coding_diff`,
    app_source_file_path: `${base}/source_file`,
    app_source_file_raw_path: `${base}/source_file/raw`
  }
}

// Slim payload for the CHAT-<id> hover preview card — mirrors fetchJobDetail
// / fetchEpicDetail, but backed by a lightweight endpoint instead of the
// heavy #show/chat_payload transcript fetch.
export type ChatPreviewPayload = {
  id: number
  chat_slug: string
  title: string | null
  title_pending: boolean
  participants: ChatParticipant[]
  pending_proposal_count: number
  pending_actions_count: number
}

export function fetchChatPreview(id: string, options: { signal?: AbortSignal } = {}) {
  return getJson<ChatPreviewPayload>(`/api/v1/app/chats/${id}/preview`, options)
}

export function fetchChatBookmarks(path: string, options: { signal?: AbortSignal } = {}) {
  return getJson<{ bookmarks: ChatBookmark[] }>(path, options)
}

export function fetchSharedChat(token: string, beforeId?: number | null) {
  const search = beforeId == null ? "" : `?before_id=${encodeURIComponent(String(beforeId))}`
  return getJson<SharedChatPayload>(`/api/v1/app/shared_chats/${encodeURIComponent(token)}${search}`)
}

export function markChatRead(id: string | number) {
  return patchJson<{ chat: ChatNavRecord }>(`/api/v1/app/chats/${id}/mark_read`)
}

export function markChatUnread(id: string | number) {
  return patchJson<{ chat: ChatNavRecord }>(`/api/v1/app/chats/${id}/mark_unread`)
}

function chatSidebarSearchParams(settings?: Partial<ChatSidebarSettings>, groupOffset?: number | null, activeChatId?: number | null) {
  const search = new URLSearchParams()
  if (groupOffset != null && groupOffset > 0) search.set("group_offset", String(groupOffset))
  if (!settings) return search

  if (settings.show_archived === true) search.set("include_archived", "1")
  if (settings.group_by && settings.group_by !== "repository") search.set("group_by", settings.group_by)
  if (settings.chat_types && settings.chat_types.length > 0) search.set("chat_types", settings.chat_types.join(","))
  if (settings.sort_by && settings.sort_by !== "last_activity") search.set("sort_by", settings.sort_by)
  if (settings.show_empty_groups === true) search.set("show_empty_groups", "1")
  if (settings.unread_only === true) {
    search.set("unread_only", "1")
    if (activeChatId != null) search.set("active_chat_id", String(activeChatId))
  }
  if (settings.per_group && settings.per_group !== 10) search.set("per_group", String(settings.per_group))
  return search
}

export function fetchChats(settings?: Partial<ChatSidebarSettings>, activeChatId?: number | null) {
  const search = chatSidebarSearchParams(settings, null, activeChatId).toString()
  return getJson<ChatsIndexPayload>(`/api/v1/app/chats${search ? `?${search}` : ""}`).then(withChatNavAppearances)
}

export function fetchChatGroupsPage(settings: Partial<ChatSidebarSettings>, groupOffset: number, activeChatId?: number | null) {
  const search = chatSidebarSearchParams(settings, groupOffset, activeChatId).toString()
  return getJson<ChatsIndexPayload>(`/api/v1/app/chats${search ? `?${search}` : ""}`).then(withChatNavAppearances)
}

export function fetchNewChat() {
  return getJson<NewChatPayload>("/api/v1/app/chats/new")
}

export function fetchMoreChatsForGroup(
  group: Pick<ChatGroupRecord, "group_by" | "group_value" | "repository_id">,
  beforeChatId: number,
  settings?: Partial<ChatSidebarSettings>,
  activeChatId?: number | null
) {
  const search = chatSidebarSearchParams(settings, null, activeChatId)
  const groupBy = group.group_by || "repository"
  const groupValue = group.group_value ?? (group.repository_id == null ? "general" : String(group.repository_id))
  search.set("group_by", groupBy)
  search.set("group_key", groupValue)
  search.set("before_id", String(beforeChatId))
  return getJson<MoreChatsPayload>(`/api/v1/app/chats/more?${search.toString()}`).then(withChatNavAppearances)
}

export function createChatFromAction(path: string) {
  return postJson<{ chat_path: string }>(path)
}

export type CoworkerChatLink = { id: number; role: "main" | "side" | "mention"; title: string | null; path: string }

export function fetchCoworkerChatsFromAction(path: string) {
  return getJson<{ chats: CoworkerChatLink[] }>(path)
}

function withChatNavAppearances<
  T extends { agent_appearances?: Record<string, ChatAgentAppearance>; provider_availability?: Record<string, ProviderAvailability> } & (
    { groups: ChatGroupRecord[] } | { chats: ChatNavRecord[] }
  )
>(payload: T): T {
  const appearances = payload.agent_appearances || {}
  const availability = payload.provider_availability || {}
  const attach = (chat: ChatNavRecord) => ({
    ...chat,
    agent_appearance: appearances[String(chat.id)],
    provider_availability: chat.effective_chat_provider ? availability[chat.effective_chat_provider] : undefined
  })
  if ("groups" in payload) return { ...payload, groups: payload.groups.map((group) => ({ ...group, chats: group.chats.map(attach) })) }
  return { ...payload, chats: payload.chats.map(attach) }
}

export function fetchChatSearch(search = "", options: { signal?: AbortSignal } = {}) {
  return getJson<ChatSearchPayload>(`/api/v1/app/chats/search${search}`, options)
}

export function fetchChatSearchMessages(search = "", options: { signal?: AbortSignal } = {}) {
  return getJson<ChatSearchMessagesPayload>(`/api/v1/app/chats/search/messages${search}`, options)
}

export function fetchChatMessages(path: string, before: number) {
  return getJson<ChatMessagesPayload>(`${path}?before=${encodeURIComponent(String(before))}`)
}

export async function fetchChatWhiteboard(path: string) {
  const [basePath, search] = path.split("?", 2)
  const filesPath = `${basePath}/files${search ? `?${search}` : ""}`
  const [scene, filePayload] = await Promise.all([
    getJson<Omit<ChatWhiteboardPayload, "scene_json"> & { scene_json: Omit<ChatWhiteboardScene, "files"> }>(path),
    getJson<{ files: ChatWhiteboardFiles }>(filesPath)
  ])
  return { ...scene, scene_json: { ...scene.scene_json, files: filePayload.files } }
}

export function fetchChatWhiteboardVersion(path: string) {
  const separator = path.includes("?") ? "&" : "?"
  return getJson<ChatWhiteboardVersionPayload>(`${path}${separator}fields=version`)
}

export async function fetchWhiteboardSnapshots(chatSessionId: string | number) {
  const path = `/api/v1/app/chats/${encodeURIComponent(String(chatSessionId))}/whiteboard_snapshots`
  const firstPage = await getJson<WhiteboardSnapshotsPayload>(path)
  const totalPages = firstPage.pagination?.total_pages ?? 1
  if (totalPages <= 1) return firstPage

  const remainingPages = await Promise.all(
    Array.from({ length: totalPages - 1 }, (_, index) => {
      return getJson<WhiteboardSnapshotsPayload>(`${path}?page=${index + 2}`)
    })
  )
  return {
    ...firstPage,
    whiteboard_snapshots: [firstPage, ...remainingPages].flatMap((page) => page.whiteboard_snapshots)
  }
}

export function fetchWhiteboardSnapshot(chatSessionId: string | number, snapshotId: string | number) {
  return getJson<WhiteboardSnapshot>(
    `/api/v1/app/chats/${encodeURIComponent(String(chatSessionId))}/whiteboard_snapshots/${encodeURIComponent(String(snapshotId))}`
  )
}

export function fetchChatMedia(chatId: string | number, offsets: { chatImages?: number; typedArtifacts?: number } = {}) {
  const params = new URLSearchParams()
  if (offsets.chatImages != null) params.set("chat_images_offset", String(offsets.chatImages))
  if (offsets.typedArtifacts != null) params.set("typed_artifacts_offset", String(offsets.typedArtifacts))
  const query = params.size > 0 ? `?${params.toString()}` : ""
  return getJson<ChatMediaPayload>(`/api/v1/app/chats/${encodeURIComponent(String(chatId))}/media${query}`)
}

export function fetchChatMediaArtifact(chatId: string | number, artifactType: string) {
  return getJson<{ typed_artifact: TypedArtifact }>(
    `/api/v1/app/chats/${encodeURIComponent(String(chatId))}/media/typed_artifacts/${encodeURIComponent(artifactType)}`
  )
}

export function postSnapshotPng(jobAttachmentsPath: string, blob: Blob, filename: string) {
  const formData = new FormData()
  formData.append("job_attachment[files][]", blob, filename)
  return postForm<unknown>(jobAttachmentsPath, formData)
}

export function uploadChatAttachment(chatId: string | number, file: File) {
  const formData = new FormData()
  formData.append("file", file)
  return postForm<ChatAttachmentRef & { id: number; size: number }>(`/api/v1/app/chats/${encodeURIComponent(String(chatId))}/attachments`, formData)
}

export function createWhiteboardSnapshot(
  chatSessionId: string | number,
  input: { scene_json: ChatWhiteboardScene; snapshot_kind: WhiteboardSnapshot["snapshot_kind"]; name?: string | null }
) {
  return postJson<WhiteboardSnapshot>(`/api/v1/app/chats/${encodeURIComponent(String(chatSessionId))}/whiteboard_snapshots`, input)
}

export async function patchChatWhiteboard(path: string, input: ChatWhiteboardScene & { expected_version: number }) {
  try {
    return { status: 200 as const, payload: await patchJson<ChatWhiteboardVersionPayload>(path, input) }
  } catch (error) {
    if (error instanceof ApiError && error.status === 409) {
      return { status: 409 as const, payload: error.payload as ChatWhiteboardPayload }
    }

    throw error
  }
}

export function createChat(values: CreateChatInput) {
  return postJson<ChatCreatedPayload>("/api/v1/app/chats", {
    ...(values.repositoryId === undefined ? {} : { repository_id: values.repositoryId === "" ? null : values.repositoryId }),
    ...(values.chatProvider ? { chat_provider: values.chatProvider } : {}),
    ...chatMessagePayload(values.text, values.attachments || [])
  })
}

export function createEmptyChat(repositoryId?: number | string | null, chatProvider?: string | null) {
  const payload = {
    ...(repositoryId === undefined || repositoryId === "" ? {} : { repository_id: repositoryId }),
    ...(chatProvider ? { chat_provider: chatProvider } : {})
  }
  return postJson<ChatCreatedPayload>("/api/v1/app/chats", Object.keys(payload).length === 0 ? undefined : payload)
}

export type InvitableUser = {
  id: number
  name: string
  avatar_url: string | null
}

export function fetchInvitableUsers(excludeChatId?: number | string | null, query?: string, limit = 20) {
  const params = new URLSearchParams()
  if (excludeChatId != null) params.set("exclude_chat_id", String(excludeChatId))
  if (query?.trim()) params.set("q", query.trim())
  params.set("limit", String(limit))
  const search = params.toString()
  return getJson<{ users: InvitableUser[] }>(`/api/v1/app/users/invitable?${search}`).then((payload) => payload.users)
}

export function createGroupChat(participantUserIds: number[], repositoryId?: number | string | null) {
  const payload: { participant_user_ids: number[]; repository_id?: number | string | null } = {
    participant_user_ids: participantUserIds,
    ...(repositoryId === undefined ? {} : { repository_id: repositoryId === "" ? null : repositoryId })
  }
  return postJson<ChatCreatedPayload>("/api/v1/app/chats", payload)
}

export function addChatParticipant(chatId: number | string, userId: number) {
  return postJson<{ participants: ChatParticipant[] }>(`/api/v1/app/chats/${chatId}/participants`, { user_id: userId })
}

export function removeChatParticipant(chatId: number | string, userId: number) {
  return deleteJson<{ participants: ChatParticipant[] }>(`/api/v1/app/chats/${chatId}/participants/${userId}`)
}

// Create the first-run onboarding chat (seeded so the agent greets the
// operator and walks them through their first Epic).
export function startOnboardingChat() {
  return postJson<ChatCreatedPayload>("/api/v1/app/chats/onboarding")
}

export function sendChatMessage(
  path: string,
  text: string,
  attachments: ChatMessageAttachmentInput[] = [],
  chatProvider?: string | null,
  clientIdempotencyKey?: string
) {
  return postJson<ChatPayload>(path, {
    ...(chatProvider ? { chat_provider: chatProvider } : {}),
    ...(clientIdempotencyKey ? { client_idempotency_key: clientIdempotencyKey } : {}),
    ...chatMessagePayload(text, attachments)
  })
}

export function chatMessageWasDelivered(chatId: number | string, clientIdempotencyKey: string) {
  const params = new URLSearchParams({ client_idempotency_key: clientIdempotencyKey })
  return getJson<{ delivered: boolean }>(`/api/v1/app/chats/${chatId}/message_delivery?${params}`).then((result) => result.delivered)
}

export function renameChat(path: string, title: string) {
  return patchJson<ChatPayloadUpdate>(path, { chat: { title } })
}

export function updateChatPinned(id: number | string, pinned: boolean) {
  return patchJson<ChatPayloadUpdate>(`/api/v1/app/chats/${id}`, { chat: { pinned } })
}

export function updateChatRepository(id: number | string, repositoryId: string | number | null) {
  return patchJson<ChatPayloadUpdate>(`/api/v1/app/chats/${id}`, { chat: { repository_id: repositoryId ?? "" } })
}

export function switchChatProvider(path: string, chatProvider: string) {
  return postJson<{ message: string }>(path, { provider: chatProvider })
}

export function retryChatTurn(path: string) {
  return postJson<ChatPayload>(path)
}

export function updateChatMode(id: number | string, mode: ChatMode | null) {
  return patchJson<ChatPayloadUpdate>(`/api/v1/app/chats/${id}`, { chat: { mode: mode ?? "" } })
}

export function updateChatModel(id: number | string, chatModel: string | null) {
  return patchJson<ChatPayloadUpdate>(`/api/v1/app/chats/${id}`, { chat: { chat_model: chatModel ?? "" } })
}

export function updateChatEffort(id: number | string, effort: string | null) {
  return patchJson<ChatPayloadUpdate>(`/api/v1/app/chats/${id}`, { chat: { chat_effort: effort ?? "" } })
}

export function upsertChatGoal(chatId: number | string, goal: ChatGoalInput & { prompt: string }) {
  return patchJson<ChatPayload>(`/api/v1/app/chats/${encodeURIComponent(String(chatId))}/goal`, { goal })
}

export function patchChatGoal(chatId: number | string, goal: ChatGoalInput) {
  return patchJson<ChatPayload>(`/api/v1/app/chats/${encodeURIComponent(String(chatId))}/goal`, { goal })
}

export function pauseChatGoal(chatId: number | string) {
  return postJson<ChatPayload>(`/api/v1/app/chats/${encodeURIComponent(String(chatId))}/goal/pause`)
}

export function resumeChatGoal(chatId: number | string) {
  return postJson<ChatPayload>(`/api/v1/app/chats/${encodeURIComponent(String(chatId))}/goal/resume`)
}

export function stopChatGoal(chatId: number | string) {
  return postJson<ChatPayload>(`/api/v1/app/chats/${encodeURIComponent(String(chatId))}/goal/stop`, { reason: "operator_stopped" })
}

export function cancelCodingCheckout(path: string) {
  return deleteJson<ChatPayload>(path)
}

export function createCodingHandoff(path: string) {
  return postJson<ChatPayload>(path)
}

export type LocalDaemonSession = {
  id: number
  chat_session_id: number
  connected: boolean
  daemon_repo: string | null
  daemon_branch: string | null
  last_heartbeat_at: string | null
  auth_token?: string
}

// Creates (or reuses) the pairing session the `syrus local` CLI needs to
// authenticate its Action Cable subscription; only this create response
// carries the auth_token.
export function createLocalDaemonSession(chatId: number | string) {
  return postJson<{ daemon_session: LocalDaemonSession }>(`/api/v1/app/chats/${chatId}/local_daemon_session`)
}

export function clearChatHistory(path: string) {
  return deleteJson<ChatPayloadUpdate>(path)
}

// Soft-deletes the chat while retaining its durable conversation data for
// audit. Any active agent or workspace preparation is stopped before the
// worker removes local workspace and search-index artifacts.
export function deleteChat(id: number | string) {
  return deleteJson<{ message: string }>(`/api/v1/app/chats/${id}`)
}

export function unarchiveChat(id: number | string) {
  return patchJson<{ chat: ChatNavRecord }>(`/api/v1/app/chats/${id}/unarchive`)
}

export function branchChat(path: string) {
  return postJson<ChatBranchPayload>(path)
}

export function shareChat(path: string) {
  return postJson<ShareChatPayload>(path)
}

export function enqueueChatMessage(path: string, text: string, attachments: ChatMessageAttachmentInput[] = [], clientIdempotencyKey?: string) {
  return postJson<ChatPayload>(path, {
    ...chatMessagePayload(text, attachments),
    ...(clientIdempotencyKey ? { client_idempotency_key: clientIdempotencyKey } : {})
  })
}

export function enqueueChatDraftMessage(path: string, draft: ChatDraftMessage) {
  return postJson<ChatPayload>(path, chatMessagePayload(draft.text, draft.attachments || []))
}

export function scheduleChatMessage(path: string, input: { body: string; fireAt: string }) {
  return postJson<{ id: number; body: string; fire_at: string; message: string }>(path, {
    scheduled_message: {
      body: input.body,
      fire_at: input.fireAt
    }
  })
}

export function updateQueuedChatMessage(path: string, text: string) {
  return patchJson<ChatPayload>(path, { chat_message: { text } })
}

export function deleteQueuedChatMessage(path: string) {
  return deleteJson<ChatPayload>(path)
}

export function createScratchpadItem(chatId: string | number, content: string | ChatDraftMessageInput, attachments: ChatMessageAttachmentInput[] = []) {
  const draft = draftMessageInput(content, attachments)
  return postJson<ChatPayload>(`/api/v1/app/chats/${chatId}/scratchpad_items`, { scratchpad_item: draftMessagePayload(draft.text, draft.attachments || []) })
}

export function updateScratchpadItem(path: string, content: string) {
  return patchJson<ChatPayload>(path, { scratchpad_item: { content } })
}

export function deleteScratchpadItem(path: string) {
  return deleteJson<ChatPayload>(path)
}

export function reorderScratchpadItems(chatId: string | number, ids: number[]) {
  return patchJson<ChatPayload>(`/api/v1/app/chats/${chatId}/scratchpad_items/reorder`, { ids })
}

export function stopChat(path: string) {
  return postJson<ChatPayload>(path)
}

// the chat shell-command cancellation feature `!` command mode: run/cancel a one-shot shell command against a
// Coding Mode chat session's persistent checkout. chatId is the numeric chat
// session id (not a paths.* entry) since these routes were added after the
// rest of the chat payload's path map was established.
export function createChatShellCommand(chatId: string | number, command: string) {
  return postJson<ChatShellCommandRecord>(`/api/v1/app/chats/${encodeURIComponent(String(chatId))}/shell_commands`, { command })
}

export function cancelChatShellCommand(chatId: string | number, id: number) {
  return postJson<ChatShellCommandRecord>(`/api/v1/app/chats/${encodeURIComponent(String(chatId))}/shell_commands/${id}/cancel`)
}

function chatMessagePayload(text: string, attachments: Array<ChatMessageAttachmentInput | ChatDraftAttachment>) {
  const chatMessage: {
    text: string
    attachments?: Array<{ id: number }>
  } = { text }

  if (attachments.length > 0) {
    chatMessage.attachments = attachments.map(attachmentPayload)
  }

  return { chat_message: chatMessage }
}

function draftMessageInput(
  content: string | ChatDraftMessageInput,
  attachments: Array<ChatMessageAttachmentInput | ChatDraftAttachment>
): ChatDraftMessageInput {
  return typeof content === "string" ? { text: content, attachments } : content
}

function draftMessagePayload(text: string, attachments: Array<ChatMessageAttachmentInput | ChatDraftAttachment>) {
  const scratchpadItem: {
    content: string
    attachments?: Array<{ id: number }>
  } = { content: text }

  if (attachments.length > 0) scratchpadItem.attachments = attachments.map(attachmentPayload)

  return scratchpadItem
}

function attachmentPayload(attachment: ChatMessageAttachmentInput | ChatDraftAttachment) {
  return { id: attachment.id }
}

export function createChatBookmark(path: string, messageId: number, label: string) {
  return postJson<ChatPayload>(path, {
    message_id: messageId,
    chat_bookmark: { label }
  })
}

export function createChatTopicBookmark(path: string, label: string) {
  return postJson<ChatPayload>(path, {
    chat_bookmark: { label, kind: "topic" }
  })
}

export function fetchChatMessagePins(path: string, options: { signal?: AbortSignal } = {}) {
  return getJson<{ pins: ChatMessagePin[] }>(path, options)
}

export function createChatMessagePin(path: string, messageId: number) {
  return postJson<ChatPayload>(path, { message_id: messageId })
}

export function deleteChatMessagePin(path: string, messageId: number) {
  return deleteJson<ChatPayload & { pins: ChatMessagePin[] }>(`${path}/${messageId}`)
}

export function closeChatPreviewPanel(path: string) {
  return deleteJson<ChatPayload>(path)
}

export function updateChatPreviewPanelVisibility(path: string, visibility: ChatPreviewPanelVisibility) {
  return patchJson<ChatPayload>(path, { visibility })
}

export function fetchChatPreviewPanelAccessToken(path: string, versionId?: number | null, mode?: string | null, viewerId?: string | null) {
  const params = new URLSearchParams()
  if (versionId) params.set("version_id", String(versionId))
  if (mode) params.set("mode", mode)
  if (viewerId) params.set("viewer_id", viewerId)
  const query = params.toString()
  const separator = path.includes("?") ? "&" : "?"
  return postJson<ChatPreviewPanelAccessToken>(query ? `${path}${separator}${query}` : path)
}

export function fetchPreviewPanelHistory(panelId: number) {
  return getJson<PreviewPanelPayload>(`/api/v1/app/preview_panels/${panelId}?include=versions`)
}

export function chatPreviewPanelFileUrl(basePath: string, filePath: string, versionId?: number | null, raw = false) {
  const encodedPath = filePath
    .split("/")
    .map((part) => encodeURIComponent(part))
    .join("/")
  const params = new URLSearchParams()
  if (versionId) params.set("v", String(versionId))
  if (raw) params.set("raw", "1")
  const query = params.toString()
  return `${basePath}/${encodedPath}${query ? `?${query}` : ""}`
}

export function fetchChatPreviewPanelFile(basePath: string, filePath: string, versionId?: number | null) {
  return getJson<ChatPreviewPanelFileContent>(chatPreviewPanelFileUrl(basePath, filePath, versionId))
}

// `start: true` asks the server to also move a materialized Epic to
// In progress and dispatch its ready child Jobs right after confirming.
// `route_to_backlog` is accepted only for direct Job proposal confirmation.
export function confirmChatProposal(path: string, options: { start?: boolean; route_to_backlog?: boolean } = {}) {
  const body: { start?: boolean; route_to_backlog?: boolean } = {}
  if (options.start) body.start = true
  if (options.route_to_backlog !== undefined) body.route_to_backlog = options.route_to_backlog

  return postJson<ChatPayload | ChatProposalMutationPayload>(path, Object.keys(body).length > 0 ? body : undefined)
}

type ProposalBatch = {
  id: number
  complete: boolean
  results: { proposal_id: number; error?: string }[]
}

export async function confirmChatProposalBatch(chatId: string | number, proposalIds: number[], backlog: boolean) {
  const path = `/api/v1/app/chats/${encodeURIComponent(String(chatId))}/proposal_batches`
  const body = { request_key: crypto.randomUUID(), proposal_ids: proposalIds, route_to_backlog: backlog }
  let batch: ProposalBatch | undefined
  let failures = 0
  while (!batch?.complete) {
    if (batch || failures) await new Promise((resolve) => setTimeout(resolve, 500))
    try {
      batch = batch ? await getJson<ProposalBatch>(`${path}/${batch.id}`) : await postJson<ProposalBatch>(path, body)
      failures = 0
    } catch (error) {
      // Retry ambiguous network failures with the original action key.
      if ((error instanceof ApiError && error.status >= 400 && error.status < 500 && error.status !== 408) || ++failures > 3) throw error
    }
  }
  return batch.results
}

export function rejectChatProposal(path: string) {
  return postJson<ChatPayload | ChatProposalMutationPayload>(path)
}

export function updateChatProposal(path: string, values: ChatProposalUpdateInput) {
  return patchJson<ChatProposalUpdatePayload>(path, { proposal: values })
}

export function searchChatProposals(
  chatId: string | number,
  query: string,
  excludeId: number | undefined,
  options: { signal?: AbortSignal; action?: { account: number; revision: string } } = {}
) {
  const params = new URLSearchParams({ q: query })
  if (excludeId !== undefined) params.set("exclude_id", String(excludeId))
  if (options.action) {
    params.set("account", String(options.action.account))
    params.set("chat_revision", options.action.revision)
  }
  return getJson<{ proposals: ChatProposalSearchResult[] }>(`/api/v1/app/chats/${chatId}/proposals/search?${params}`, options).then(
    (payload) => payload.proposals || []
  )
}

export function fetchChatProposal(path: string) {
  return getJson<{ proposal: { id: number; body: string } }>(path)
}

export function searchChatJobs(query: string, options: { signal?: AbortSignal } = {}) {
  const params = new URLSearchParams({ q: query, fields: "picker", include_active_work: "true", limit: "10" })
  return getJson<{ jobs: ChatJobDependencySearchResult[] }>(`/api/v1/app/jobs?${params}`, options).then((payload) => payload.jobs || [])
}

export function searchChatEpics(query: string, options: { signal?: AbortSignal } = {}) {
  const params = new URLSearchParams({ q: query, limit: "10" })
  return getJson<{ epics: ChatEpicDependencySearchResult[] }>(`/api/v1/app/epics?${params}`, options).then((payload) => payload.epics || [])
}

export function confirmPendingAction(path: string) {
  return postJson<ChatPayload>(path)
}

export function smartDecideAuthorizationItem(
  path: string,
  option: Pick<SmartPermissionOption, "duration" | "digest"> & Partial<Pick<SmartPermissionOption, "breadth" | "prefix">>
) {
  return postJson<ChatPayload>(path, {
    duration: option.duration,
    ...(option.breadth ? { breadth: option.breadth } : {}),
    digest: option.digest,
    ...(option.prefix ? { prefix: option.prefix.value } : {})
  })
}

export function decideAuthorizationItem(path: string, decision: "approved" | "denied") {
  return postJson<ChatPayload>(path, { decision })
}

export function rejectPendingAction(path: string) {
  return postJson<ChatPayload>(path)
}

export function cancelPendingAction(path: string) {
  return deleteJson<ChatPayload>(path)
}

export function answerAgentQuestion(path: string, answers: ChatAgentQuestionAnswer[]) {
  return postJson<ChatPayload>(path, { answers })
}

export function fetchCodingFileTree(path: string, ref?: string | null) {
  const params = new URLSearchParams()
  if (ref) params.set("ref", ref)
  const query = params.toString()
  return getJson<CodingFilesPayload>(query ? `${path}?${query}` : path)
}

export function refreshCodingRelay(path: string) {
  return postJson<{ status: "queued"; attempt: number }>(path)
}

export function fetchCodingCommits(path: string) {
  return getJson<CodingCommitsPayload>(path)
}

export function fetchCodingFileContent(basePath: string, filePath: string, ref?: string | null) {
  const params = new URLSearchParams({ path: filePath })
  if (ref) params.set("ref", ref)
  return getJson<CodingFileContentPayload>(`${basePath}?${params}`)
}

export function sourceFileUrl(basePath: string, filePath: string) {
  return `${basePath}?${new URLSearchParams({ path: filePath })}`
}

export function fetchSourceFileContent(basePath: string, filePath: string) {
  return getJson<CodingFileContentPayload>(sourceFileUrl(basePath, filePath))
}

export function fetchCodingDiff(path: string, mode: "cumulative" | "turn" = "cumulative", ref?: string | null) {
  const params = new URLSearchParams({ mode })
  if (ref) params.set("ref", ref)
  return getJson<CodingDiffPayload>(`${path}?${params}`)
}

export type ChatJobStatusBlocker = {
  reason: "awaiting_review" | "landing_failed" | "dependency_failed"
  description: string
}

export type ChatJobStatusActiveWorkflow = {
  id: number
  slug: string
  state: "queued" | "running" | string
  trigger_kind: string
  step: string | null
}

export type ChatJobStatusJobItem = {
  kind: "job"
  job_id: number
  slug: string
  title: string | null
  state: string
  work_status?: WorkStatusPayload
  workflow_step: string | null
  active_workflow: ChatJobStatusActiveWorkflow | null
  pr_number: number | null
  pr_url: string | null
  blocker: ChatJobStatusBlocker | null
  updated_at: string
}

export type ChatJobStatusRestrictedJobItem = {
  kind: "restricted_job"
  updated_at: string
}

export type ChatJobStatusEpicItem = {
  kind: "epic"
  epic_id: number
  slug: string
  title: string | null
  state: string
  work_status?: WorkStatusPayload<EpicStage>
  progress: { done: number; total: number }
  children: (ChatJobStatusJobItem | ChatJobStatusRestrictedJobItem)[]
  latest_updated_at: string
}

export type ChatJobStatusItem = ChatJobStatusEpicItem | ChatJobStatusJobItem | ChatJobStatusRestrictedJobItem

export type ChatJobStatusPendingProposal = {
  id: number
  kind: "job" | "syrus_issue" | "epic"
  title: string | null
  state: string
  anchor_message_id: number | null
  dependency_ids?: number[]
  active_children_count: number | null
  created_at: string | null
}

export type ChatJobStatusPayload = {
  pending_proposals: ChatJobStatusPendingProposal[]
  items: ChatJobStatusItem[]
  extensions?: { actions?: ChatJobStatusAction[] }
}

export type ChatJobStatusAction = { id: string; label_i18n_key: string; repository_id: number; repository_label: string; path: string }

export async function fetchChatJobStatus(chatId: string | number): Promise<ChatJobStatusPayload> {
  const payload = await getJson<Partial<ChatJobStatusPayload> | ChatJobStatusItem[]>(`/api/v1/app/chats/${encodeURIComponent(String(chatId))}/job_status`)
  if (Array.isArray(payload)) return { pending_proposals: [], items: payload, extensions: {} }

  return {
    pending_proposals: Array.isArray(payload?.pending_proposals) ? payload.pending_proposals : [],
    items: Array.isArray(payload?.items) ? payload.items : [],
    extensions: payload?.extensions && typeof payload.extensions === "object" ? payload.extensions : {}
  }
}

// DOC-17 Runtime Sessions (Coding Mode right-sidebar Runtime panel).
export type RuntimeControlLeaseOwner = "none" | "user" | "agent"
export type RuntimeControlLeaseMode = "observe_only" | "input" | "build" | "lifecycle"
export type RuntimeControlLeaseState = "active" | "released" | "cancelled" | "expired"

export type RuntimeControlLease = {
  id: number
  owner: RuntimeControlLeaseOwner
  owner_ref: string | null
  mode: RuntimeControlLeaseMode
  reason: string | null
  state: RuntimeControlLeaseState
  acquired_at: string | null
  expires_at: string | null
  cancellable: boolean
}

export type RuntimeSessionState = "starting" | "building" | "running" | "idle" | "failed" | "stopping" | "stopped"

export const RUNTIME_SESSION_ACTIVE_STATES: RuntimeSessionState[] = ["starting", "building", "running", "idle", "stopping"]

export type RuntimeSession = {
  id: number
  provider_key: string
  display_name: string
  state: RuntimeSessionState
  ownership?: {
    type: "chat" | "job"
    job_id?: number
    workflow_id?: number
    run_id?: number
    chat_session_id?: number
  }
  primary: boolean
  workspace_ref: string
  capabilities: Record<string, unknown>
  metadata: Record<string, unknown>
  stream_url: string | null
  latest_frame_url: string | null
  latest_frame_at: string | null
  last_error: string | null
  active_agent_input_lease: RuntimeControlLease | null
  active_user_input_lease?: RuntimeControlLease | null
}

export type RuntimeSessionLogs = {
  entries: string[]
  cursor: number | string
}

export type RuntimeInputEvent = Record<string, unknown> & {
  type: "pointer" | "touch" | "keyboard" | "text"
}

function runtimeSessionsBasePath(chatId: string | number) {
  return `/api/v1/app/chats/${encodeURIComponent(String(chatId))}/runtime_sessions`
}

export function fetchRuntimeSessions(chatId: string | number) {
  return getJson<{ runtime_sessions: RuntimeSession[] }>(runtimeSessionsBasePath(chatId))
}

export function fetchRuntimeSession(chatId: string | number, sessionId: number) {
  return getJson<RuntimeSession>(`${runtimeSessionsBasePath(chatId)}/${sessionId}`)
}

export function fetchRuntimeSessionLogs(chatId: string | number, sessionId: number, cursor?: number | string) {
  const params = new URLSearchParams()
  if (cursor !== undefined && cursor !== null) params.set("cursor", String(cursor))
  const query = params.toString()
  return getJson<RuntimeSessionLogs>(`${runtimeSessionsBasePath(chatId)}/${sessionId}/logs${query ? `?${query}` : ""}`)
}

export function captureRuntimeArtifact(chatId: string | number, sessionId: number) {
  return postJson<{ runtime_session: RuntimeSession }>(`${runtimeSessionsBasePath(chatId)}/${sessionId}/capture`)
}

export function takeRuntimeControl(
  chatId: string | number,
  sessionId: number,
  options: { mode?: RuntimeControlLeaseMode; reason?: string; duration_seconds?: number } = {}
) {
  return postJson<{ runtime_session: RuntimeSession; lease: RuntimeControlLease }>(`${runtimeSessionsBasePath(chatId)}/${sessionId}/take_control`, options)
}

export function releaseRuntimeControl(chatId: string | number, sessionId: number) {
  return postJson<{ runtime_session: RuntimeSession; released: RuntimeControlLease[] }>(`${runtimeSessionsBasePath(chatId)}/${sessionId}/release_control`)
}

// Heartbeat for a still-active operator lease -- see RuntimeControlLease#renew!.
export function renewRuntimeControl(chatId: string | number, sessionId: number, options: { duration_seconds?: number } = {}) {
  return postJson<{ runtime_session: RuntimeSession; lease: RuntimeControlLease }>(`${runtimeSessionsBasePath(chatId)}/${sessionId}/renew_control`, options)
}

export function sendRuntimeInput(chatId: string | number, sessionId: number, event: RuntimeInputEvent) {
  return postJson<{ runtime_session: RuntimeSession; result: unknown }>(`${runtimeSessionsBasePath(chatId)}/${sessionId}/input`, { event })
}
