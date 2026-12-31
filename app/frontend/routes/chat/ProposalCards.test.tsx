import { jsonResponse } from "../../testSupport"
import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { MemoryRouter } from "react-router-dom"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { ChatJobStatusPanel } from "../ChatJobStatusPanel"
import { applyAppEvent } from "../../lib/appEvents"
import { PendingActionCard, PendingActionGroupCard, ProposalCard, ProposalEditModal } from "./ProposalCards"
import type { ChatMediaPayload, ChatPayload, ChatPendingAction, ChatPendingActionGroup, ChatProposal } from "../../api/chats"
import type { SmartPermissionOption } from "../../api/permissionRequests"
import type { ChatQueryKey } from "./constants"
import { setSlugReferenceRegistryForTests, type SlugReferenceRegistryEntry } from "../../lib/slugReferenceRegistry"

function registryEntry(overrides: Partial<SlugReferenceRegistryEntry> & Pick<SlugReferenceRegistryEntry, "prefix" | "type">): SlugReferenceRegistryEntry {
  return {
    displayLabel: overrides.prefix,
    copyable: true,
    linkable: true,
    previewAvailable: false,
    linkifiesGeneratedText: true,
    hrefTemplate: null,
    mobileInteractionHints: {},
    pluginPreviewComponent: null,
    ...overrides,
    prefix: overrides.prefix,
    type: overrides.type
  }
}

beforeEach(() => {
  setSlugReferenceRegistryForTests([registryEntry({ prefix: "JOB", type: "job", hrefTemplate: "/jobs/JOB-:id" })])
})

afterEach(() => {
  setSlugReferenceRegistryForTests(null)
})

function pendingAction(overrides: Partial<ChatPendingAction> = {}): ChatPendingAction {
  return {
    id: 501,
    label: "Rebase JOB-825",
    detail: null,
    state: "failed",
    action: "rebase_job",
    action_type: null,
    execution_error: "GitHub API timed out.",
    app_confirm_path: "/api/v1/app/chats/122/pending_actions/501/confirm",
    app_reject_path: "/api/v1/app/chats/122/pending_actions/501/reject",
    app_cancel_path: "/api/v1/app/chats/122/pending_actions/501",
    ...overrides
  }
}

function renderCard(action: ChatPendingAction, onNotice = vi.fn()) {
  const queryKey: ChatQueryKey = ["chats", "122", ""]
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  client.setQueryData(queryKey, { messages: [], pending_actions: [action] })
  render(
    <MemoryRouter>
      <QueryClientProvider client={client}>
        <PendingActionCard onNotice={onNotice} pendingAction={action} queryKey={queryKey} />
      </QueryClientProvider>
    </MemoryRouter>
  )
  return { client, onNotice }
}

function pendingActionGroup(overrides: Partial<ChatPendingActionGroup> = {}): ChatPendingActionGroup {
  return {
    id: 7,
    label: "Reopen job (2)",
    state: "pending",
    members: [
      { id: 501, label: "Reopen JOB-262", state: "pending" },
      { id: 502, label: "Reopen JOB-263", state: "pending" }
    ],
    app_confirm_path: "/api/v1/app/chats/122/pending_action_groups/7/confirm",
    app_reject_path: "/api/v1/app/chats/122/pending_action_groups/7/reject",
    app_dismiss_path: "/api/v1/app/chats/122/pending_action_groups/7",
    ...overrides
  }
}

function renderGroupCard(group: ChatPendingActionGroup, onNotice = vi.fn()) {
  const queryKey: ChatQueryKey = ["chats", "122", ""]
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  client.setQueryData(queryKey, { messages: [], pending_action_groups: [group] })
  render(
    <MemoryRouter>
      <QueryClientProvider client={client}>
        <PendingActionGroupCard onNotice={onNotice} pendingActionGroup={group} queryKey={queryKey} />
      </QueryClientProvider>
    </MemoryRouter>
  )
  return { client, onNotice }
}

describe("PendingActionGroupCard", () => {
  afterEach(() => vi.restoreAllMocks())

  it("renders the group label and reveals its member targets on expand", () => {
    renderGroupCard(pendingActionGroup())

    expect(document.getElementById("pending-action-group-7")).toBeInTheDocument()
    expect(screen.getByText("Reopen job (2)")).toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "JOB-262" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Show 2 targets" }))

    expect(screen.getByRole("link", { name: "JOB-262" })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "JOB-263" })).toBeInTheDocument()
  })

  it("renders the shared justification when the group has a reason", () => {
    renderGroupCard(pendingActionGroup({ reason: "Both jobs were closed by the same bad merge-train run." }))

    expect(screen.getByText("Both jobs were closed by the same bad merge-train run.")).toBeInTheDocument()
  })

  it("omits the reason line when the group has no reason", () => {
    renderGroupCard(pendingActionGroup())

    expect(screen.queryByText("Reason:")).not.toBeInTheDocument()
  })

  it("confirms every member on Confirm all and surfaces the per-item outcome", async () => {
    const confirmed = pendingActionGroup({
      state: "confirmed",
      members: [
        { id: 501, label: "Reopen JOB-262", state: "confirmed", outcome: "applied" },
        { id: 502, label: "Reopen JOB-263", state: "failed", outcome: "failed", execution_error: "Job isn't closed." }
      ]
    })
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        messages: [],
        pending_action_groups: [],
        message: "Batch result: 1 applied, 0 skipped/ineligible, 1 failed."
      })
    )
    const { client, onNotice } = renderGroupCard(pendingActionGroup())

    fireEvent.click(screen.getByRole("button", { name: "Confirm all" }))

    await waitFor(() => expect(onNotice).toHaveBeenCalledWith("Batch result: 1 applied, 0 skipped/ineligible, 1 failed."))
    expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/chats/122/pending_action_groups/7/confirm", expect.objectContaining({ method: "POST" }))
    expect((client.getQueryData(["chats", "122", ""]) as ChatPayload).pending_action_groups).toEqual([])
  })

  it("distinguishes skipped or ineligible members from failures", () => {
    renderGroupCard(
      pendingActionGroup({
        state: "confirmed",
        members: [
          { id: 501, label: "Repair JOB-262", state: "confirmed", outcome: "applied" },
          { id: 502, label: "Repair JOB-263", state: "failed", outcome: "skipped", execution_error: "State changed." },
          { id: 503, label: "Repair JOB-264", state: "failed", outcome: "failed", execution_error: "Worker error." }
        ]
      })
    )

    expect(screen.getByText("Applied")).toBeInTheDocument()
    expect(screen.getByText("Skipped/ineligible")).toBeInTheDocument()
    expect(screen.getByText("Failed: Worker error.")).toBeInTheDocument()
    expect(screen.getByText("1 applied, 1 skipped/ineligible, 1 failed.")).toBeInTheDocument()
  })

  it("shows Design Doc titles and per-document archive outcomes", () => {
    renderGroupCard(
      pendingActionGroup({
        label: "Delete design doc (3)",
        reason: "The designs have shipped.",
        state: "confirmed",
        members: [
          { id: 501, label: "Archive DOC-42", detail: "Checkout design", state: "confirmed", outcome: "applied" },
          { id: 502, label: "Archive DOC-43", detail: "Review design", state: "failed", outcome: "skipped", execution_error: "DOC-43 is already archived" },
          { id: 503, label: "Archive DOC-44", detail: "Landing design", state: "failed", outcome: "failed", execution_error: "Authorization changed" }
        ]
      })
    )

    expect(screen.getByText((_, element) => element?.textContent === "Archive DOC-42")).toBeInTheDocument()
    expect(screen.getByText("Checkout design")).toBeInTheDocument()
    expect(screen.getByText("Skipped/ineligible")).toBeInTheDocument()
    expect(screen.getByText("Failed: Authorization changed")).toBeInTheDocument()
    expect(screen.getByText("1 applied, 1 skipped/ineligible, 1 failed.")).toBeInTheDocument()
  })

  it("rejects every member on Reject all", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        pending_action_groups: [],
        message: "Rejected 2 pending actions."
      })
    )
    const { onNotice } = renderGroupCard(pendingActionGroup())

    fireEvent.click(screen.getByRole("button", { name: "Reject all" }))

    await waitFor(() => expect(onNotice).toHaveBeenCalledWith("Rejected 2 pending actions."))
    expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/chats/122/pending_action_groups/7/reject", expect.objectContaining({ method: "POST" }))
  })

  it("does not show Confirm/Reject controls once the group is resolved", () => {
    renderGroupCard(pendingActionGroup({ state: "rejected" }))

    expect(screen.queryByRole("button", { name: "Confirm all" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Reject all" })).not.toBeInTheDocument()
    expect(screen.getByText("Rejected")).toBeInTheDocument()
  })

  it("dismisses a resolved group through its dismiss path", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        pending_action_groups: [],
        message: "Pending action group dismissed."
      })
    )
    const { onNotice } = renderGroupCard(pendingActionGroup({ state: "confirmed" }))

    fireEvent.click(screen.getByRole("button", { name: "Dismiss batch pending action" }))

    await waitFor(() => expect(onNotice).toHaveBeenCalledWith("Pending action group dismissed."))
    expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/chats/122/pending_action_groups/7", expect.objectContaining({ method: "DELETE" }))
  })

  it("does not show a dismiss button before a group is resolved", () => {
    renderGroupCard(pendingActionGroup({ state: "pending" }))

    expect(screen.queryByRole("button", { name: "Dismiss batch pending action" })).not.toBeInTheDocument()
  })
})

describe("PendingActionCard emergency land", () => {
  it("renders emergency land as a distinct warning confirmation", () => {
    renderCard(
      pendingAction({
        label: "Emergency land JOB-5118",
        state: "pending",
        action: "emergency_land",
        detail: null,
        execution_error: null
      })
    )

    const card = screen.getByRole("heading", { name: "Emergency land JOB-5118" }).closest("article")
    expect(card?.className).toContain("border-warning-border")
    expect(card?.className).toContain("bg-warning-surface")
    expect(screen.getAllByText("Emergency land")[0]).toHaveClass("bg-warning")
    expect(screen.getByText("This skips Syrus graders, adversarial review, and visual review, then merges the PR directly through GitHub.")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Confirm" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Decline" })).toBeInTheDocument()
  })
})

function proposal(overrides: Partial<ChatProposal> = {}): ChatProposal {
  return {
    id: 17,
    kind: "syrus_issue",
    kind_label: "Syrus issue",
    state: "proposed",
    state_label: "Proposed",
    title: "Show media",
    slug: "show-media",
    body: "Use the attached mockup.",
    proposed: true,
    resolved: false,
    epic_bundle: false,
    scoped_repository_slug: "tkadauke/syrus",
    dependency_slugs: [],
    dependencies: [],
    has_dependencies: false,
    target_epic_id: null,
    target_epic_label: null,
    route_to_backlog: false,
    route_label: "Start normally",
    priority: "medium",
    app_update_path: "/api/v1/app/chats/122/proposals/17",
    app_confirm_path: "/api/v1/app/chats/122/proposals/17/confirm",
    app_reject_path: "/api/v1/app/chats/122/proposals/17/reject",
    depends_on_job_ids: [],
    depends_on_epic_ids: [],
    media_ids: [],
    materialized_label: null,
    materialized_path: null,
    materialized: null,
    materialized_epic_state: null,
    materialized_epic_state_path: null,
    ...overrides
  }
}

function payloadFor(queryKey: ChatQueryKey, p: ChatProposal): ChatPayload {
  return {
    chat: {
      id: Number(queryKey[1]),
      title: "Planning",
      title_pending: false,
      pinned: false,
      pinned_context: null,
      chat_path: "/chats/122",
      repository: null,
      stop_requested_at: null,
      cumulative_input_tokens: 0,
      cumulative_output_tokens: 0,
      cumulative_cost_usd: 0
    },
    chat_available: true,
    switching_provider: false,
    has_more_older: false,
    messages: [
      { type: "message", id: 9, role: "assistant", text: "Proposal", content: {}, bookmarkable: true, created_at: "2026-08-30T00:00:00Z", proposal: p }
    ],
    bookmarks: [],
    recent_chats: [],
    pending_actions: [],
    agent_questions: [],
    queued_messages: [],
    scratchpad_items: [],
    video_walkthroughs: [],
    preview_panels: [],
    workspace_tabs: [],
    gemini_configured: false,
    coding_mode_enabled: false,
    local_mode_enabled: false,
    local_tunnel_connected: false,
    whiteboard: { version: 1, elements: [], appState: {}, files: {} },
    paths: {
      credentials_path: "/credentials",
      repositories_path: "/repositories",
      app_messages_path: "/api/v1/app/chats/122/messages",
      app_message_path: "/api/v1/app/chats/122/messages/:id",
      app_rename_path: "/api/v1/app/chats/122",
      app_clear_path: "/api/v1/app/chats/122/clear",
      app_branch_path: "/api/v1/app/chats/122/branch",
      app_share_path: "/api/v1/app/chats/122/share",
      app_enqueue_message_path: "/api/v1/app/chats/122/queued_messages",
      app_scheduled_messages_path: "/api/v1/app/chats/122/scheduled_messages",
      app_stop_path: "/api/v1/app/chats/122/stop",
      app_daemon_connection_path: "/api/v1/app/chats/122/daemon_connection",
      app_switch_provider_path: "/api/v1/app/chats/122/provider",
      app_bookmarks_path: "/api/v1/app/chats/122/bookmarks",
      app_video_walkthroughs_path: "/api/v1/app/chats/122/video_walkthroughs",
      app_whiteboard_path: "/api/v1/app/chats/122/whiteboard",
      app_scratchpad_reorder_path: "/api/v1/app/chats/122/scratchpad/reorder"
    }
  }
}

const mediaPayload: ChatMediaPayload = {
  snapshots: [{ id: 42, name: "Annotated layout", snapshot_kind: "manual", element_count: 3, created_at: "2026-08-30T00:00:00Z" }],
  chat_images: [
    { id: 77, title: "Safari capture", filename: "capture.png", content_type: "image/png", image_url: "/api/v1/app/credentials/documents/77/file" }
  ],
  typed_artifacts: [],
  whiteboard_has_unsaved_content: false
}

function renderProposalCard(
  p: ChatProposal,
  onNotice = vi.fn(),
  options: { currentUser?: Record<string, unknown>; onSelectWorkspaceTab?: () => void; chatOverrides?: Record<string, unknown> } = {}
) {
  const queryKey: ChatQueryKey = ["chats", "122", ""]
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  const payload = payloadFor(queryKey, p)
  client.setQueryData(queryKey, options.chatOverrides ? { ...payload, chat: { ...payload.chat, ...options.chatOverrides } } : payload)
  client.setQueryData(["bootstrap"], { current_user: { id: 1, role: "developer", admin: true, ...options.currentUser } })
  client.setQueryData(["chat_media", "122"], mediaPayload)
  render(
    <MemoryRouter>
      <QueryClientProvider client={client}>
        <ProposalCard onNotice={onNotice} prefix="" proposal={p} queryKey={queryKey} onSelectWorkspaceTab={options.onSelectWorkspaceTab} />
      </QueryClientProvider>
    </MemoryRouter>
  )
  return { client, onNotice, queryKey }
}

function renderProposalEditModal(p: ChatProposal, onNotice = vi.fn()) {
  const queryKey: ChatQueryKey = ["chats", "122", ""]
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  client.setQueryData(queryKey, payloadFor(queryKey, p))
  client.setQueryData(["chat_media", "122"], mediaPayload)
  render(
    <MemoryRouter>
      <QueryClientProvider client={client}>
        <ProposalEditModal chatId="122" onClose={vi.fn()} onNotice={onNotice} proposal={p} queryKey={queryKey} search="" />
      </QueryClientProvider>
    </MemoryRouter>
  )
  return { client, onNotice, queryKey }
}

describe("PendingActionCard", () => {
  afterEach(() => vi.restoreAllMocks())

  it("shows only the execution progress indicator while confirming", () => {
    renderCard(
      pendingAction({
        state: "confirming",
        execution_status: "running",
        execution_step: "Creating feedback workflow...",
        execution_error: undefined
      })
    )

    const card = document.getElementById("pending-action-501")
    expect(card).not.toBeNull()
    expect(within(card as HTMLElement).queryByText("Working…")).not.toBeInTheDocument()
    expect(within(card as HTMLElement).getByText("Creating feedback workflow...")).toBeInTheDocument()
    expect(card?.querySelectorAll(".animate-spin")).toHaveLength(1)
  })

  it("shows a cosmetic hide button for a terminal pending action", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ messages: [], pending_actions: [], message: "Pending action hidden." }))
    const { client, onNotice } = renderCard(pendingAction())

    expect(document.getElementById("pending-action-501")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Hide completed action" }))

    await waitFor(() => expect(onNotice).toHaveBeenCalledWith("Pending action hidden."))
    expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/chats/122/pending_actions/501", expect.objectContaining({ method: "DELETE" }))
    expect((client.getQueryData(["chats", "122", ""]) as ChatPayload).pending_actions).toEqual([])
  })

  it("removes a confirmed action from the cached stream as soon as its outcome arrives", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ messages: [], pending_actions: [], message: "Pending action queued." }))
    const { client } = renderCard(pendingAction({ state: "pending", execution_error: undefined }))

    fireEvent.click(screen.getByRole("button", { name: "Confirm" }))

    await waitFor(() => expect((client.getQueryData(["chats", "122", ""]) as ChatPayload).pending_actions).toEqual([]))
  })

  it("does not show a dismiss button for a pending (not yet failed) action", () => {
    renderCard(pendingAction({ state: "pending" }))

    expect(screen.queryByRole("button", { name: "Hide completed action" })).not.toBeInTheDocument()
  })

  it.each(["confirmed", "rejected", "cancelled"] as const)("lets the operator hide a %s action", (state) => {
    renderCard(pendingAction({ state }))

    expect(screen.getByRole("button", { name: "Hide completed action" })).toBeInTheDocument()
  })

  it("warns that confirming recurring automation creates background work without waking chat", () => {
    renderCard(pendingAction({ action: "schedule_recurring", action_type: "schedule_recurring", state: "pending", execution_error: undefined }))

    expect(screen.getByText("Confirming creates background repository Jobs and Workflows. It will not wake this chat.")).toBeInTheDocument()
  })

  it("shows the agent's reason alongside the argument detail and target link", () => {
    renderCard(
      pendingAction({
        state: "pending",
        execution_error: undefined,
        label: "Reconcile state for JOB-825 (mark_implemented_from_ready_pr)",
        detail: "Mode: mark_implemented_from_ready_pr",
        reason: "Job is stuck ready with a merged PR.",
        resource_title: "Fix flaky spec",
        resource_url: "/jobs/2325"
      })
    )

    expect(screen.getByText("Mode: mark_implemented_from_ready_pr")).toBeInTheDocument()
    expect(screen.getByText("Reason:")).toBeInTheDocument()
    expect(screen.getByText("Job is stuck ready with a merged PR.")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Fix flaky spec" })).toHaveAttribute("href", "/jobs/2325")
  })

  it("shows coworker identity, tool name, and redacted arguments", () => {
    renderCard(
      pendingAction({
        action: "coworker_tool_call",
        state: "pending",
        execution_error: undefined,
        label: "Approve coworker action",
        detail: "Execute query",
        review: {
          tool_name: "execute_query",
          arguments: { sql: "SELECT 1", api_token: "secret-token-value" },
          actor: { name: "Gilfoyle", handle: "gilfoyle", avatar_key: "comet" }
        }
      })
    )

    expect(screen.getByText("Gilfoyle")).toBeInTheDocument()
    expect(screen.getByText("Execute query")).toBeInTheDocument()
    expect(screen.getAllByText("SELECT 1")).toHaveLength(2)
    expect(screen.getByText("[redacted]")).toBeInTheDocument()
    expect(screen.queryByText("secret-token-value")).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Confirm" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Decline" })).toBeInTheDocument()
  })

  it("decides compound coworker authorization items independently", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ pending_actions: [], message: "Permission decision recorded." }))
    const { onNotice } = renderCard(
      pendingAction({
        action: "coworker_tool_call",
        request_kind: "authorization_request",
        authorization_presentation: {
          statement: "Run a database query",
          agent: "Maya",
          origin: "Chat",
          requested_durations: ["This one time"],
          why_approval_required: "Your settings require your approval before an agent does this."
        },
        authorization_items: [
          {
            id: 41,
            kind: "capability_possession",
            state: "pending",
            capability: "database.read",
            operation: null,
            effects: [],
            presentation: { statement: "Allow permission to read the database" },
            prerequisite_ids: [],
            app_decision_path: "/api/v1/app/chats/122/pending_actions/501/authorization_items/41/decision"
          },
          {
            id: 42,
            kind: "operation",
            state: "pending",
            capability: "database.read",
            operation: "database.read/query",
            effects: ["confidential_read"],
            presentation: { statement: "Run a database query", scope: "Orders database", consequences: ["read confidential information"] },
            prerequisite_ids: [41],
            app_decision_path: "/api/v1/app/chats/122/pending_actions/501/authorization_items/42/decision"
          }
        ]
      })
    )

    expect(screen.queryByRole("button", { name: "Confirm" })).not.toBeInTheDocument()
    expect(screen.getByRole("heading", { name: "Allow permission to read the database?" })).toBeInTheDocument()
    expect(screen.getByText("Maya · Chat")).toBeInTheDocument()
    expect(screen.getByText("This one time")).toBeInTheDocument()
    expect(screen.getByText("Your settings require your approval before an agent does this.")).toBeInTheDocument()
    expect(screen.getByRole("heading", { name: "Allow: Run a database query?" })).toBeInTheDocument()
    expect(screen.getByText("Orders database")).toBeInTheDocument()
    expect(screen.getByText("read confidential information")).toBeInTheDocument()
    // Capability and operation names are implementation metadata, kept behind a collapsed disclosure.
    for (const details of screen.getAllByTestId("permission-technical-details") as HTMLDetailsElement[]) expect(details.open).toBe(false)
    expect(screen.getAllByText("database.read · database.read/query")).toHaveLength(1)
    fireEvent.click(screen.getAllByRole("button", { name: "Allow once" })[0])

    await waitFor(() => expect(onNotice).toHaveBeenCalledWith("Permission decision recorded."))
    expect(fetchSpy).toHaveBeenCalledWith(
      "/api/v1/app/chats/122/pending_actions/501/authorization_items/41/decision",
      expect.objectContaining({ method: "POST", body: JSON.stringify({ decision: "approved" }) })
    )
  })

  it("shows the redacted SSH invocation on an ordinary actor authorization card", () => {
    renderCard(
      pendingAction({
        action: "authorized_tool_call",
        request_kind: "authorization_request",
        review: {
          tool_name: "credential_store_ssh_exec",
          arguments: {
            credential_name: "production deploy",
            host: "app.example.test",
            user: "deploy",
            command: "curl -H 'Authorization: Bearer [redacted]' https://app.example.test/health"
          }
        },
        authorization_items: [
          {
            id: 42,
            kind: "operation",
            state: "pending",
            capability: "ssh.execute",
            operation: "ssh.execute/read",
            effects: ["network_read", "credential_use"],
            presentation: { statement: "Run a read-only SSH command", scope: "SSH deploy@app.example.test" },
            prerequisite_ids: [],
            app_decision_path: "/api/v1/app/chats/122/pending_actions/501/authorization_items/42/decision"
          }
        ]
      })
    )

    expect(screen.getByText("Credential store ssh exec")).toBeInTheDocument()
    expect(screen.getByText("production deploy")).toBeInTheDocument()
    expect(screen.getByText(/Authorization: Bearer \[redacted\]/)).toBeInTheDocument()
    expect(screen.getByText("SSH deploy@app.example.test")).toBeInTheDocument()
    // The raw invocation sits behind the Technical details disclosure.
    expect((screen.getByTestId("authorization-technical-details") as HTMLDetailsElement).open).toBe(false)
    expect(screen.getByRole("button", { name: "Allow once" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Deny" })).toBeInTheDocument()
  })

  it("renders a confirmed grant_permission call as a readable rule preview, not raw JSON", () => {
    renderCard(
      pendingAction({
        action: "grant_permission",
        label: "Grant permission",
        permission_rule_preview: {
          valid: true,
          errors: [],
          warnings: [],
          digest: "d",
          draft: {
            policy: "allow",
            duration: "permanent",
            role: "chat:planner",
            subject: { type: "interactive_chat", id: null, subject_type: null, repository_id: null },
            capability: "mail",
            operation: "mail/send",
            resource_scope: {},
            resource_scope_label: "",
            constraints: {},
            chat_session_id: null,
            job_id: null,
            expires_at: null,
            rationale: null
          },
          summary: { allows: ["Allows interactive chats to run mail/send until revoked."], excludes: ["Excludes every other operation and capability."] },
          ceiling: { maximum_autonomy: "permanent", maximum_duration_seconds: null, permanent_allowed: true, limited_by: null },
          examples: { matches: ["interactive chats running mail/send."], non_matches: ["Anyone other than interactive chats."] }
        }
      })
    )

    const preview = screen.getByTestId("permission-rule-preview")
    expect(preview).toHaveTextContent("Allows interactive chats to run mail/send until revoked.")
    expect(preview).toHaveTextContent("Representative non-matches")
    expect(screen.getByRole("link", { name: "Open in Permissions Hub" })).toHaveAttribute("href", "/settings/permissions")
  })

  it("names the operation in remembered-scope labels when only the request-level presentation carries the statement", () => {
    const option: SmartPermissionOption = {
      kind: "allow_chat",
      duration: "chat_session",
      breadth: "resource",
      digest: "chat-digest",
      summary: { allows: ["Allow screenshots in this chat."], excludes: [] },
      draft: {},
      ceiling: {},
      context: { coworker: "Maya", operation: "screen.capture", repository: "acme/app", resource_scope_label: "Screen", duration: "chat_session" }
    }
    renderCard(
      pendingAction({
        action: "coworker_tool_call",
        request_kind: "authorization_request",
        authorization_presentation: { statement: "capture a screenshot" },
        authorization_items: [
          {
            id: 42,
            kind: "operation",
            state: "pending",
            capability: "screen",
            operation: "screen.capture",
            effects: [],
            prerequisite_ids: [],
            app_decision_path: "/api/v1/app/chats/122/pending_actions/501/authorization_items/42/decision",
            app_smart_decision_path: "/api/v1/app/chats/122/pending_actions/501/authorization_items/42/smart_decision",
            smart_option: option,
            smart_options: [option]
          }
        ]
      })
    )

    const scope = screen.getByRole("combobox", { name: "Remember this decision" })
    expect(within(scope).getByRole("option", { name: /capture a screenshot/ })).toBeInTheDocument()
  })

  it("previews and confirms the adaptive permission through the smart decision endpoint", async () => {
    const fetchSpy = vi
      .spyOn(window, "fetch")
      .mockResolvedValue(jsonResponse({ pending_actions: [], additional_resolved: 4, message: "Permission decision recorded." }))
    const { client, onNotice } = renderCard(
      pendingAction({
        action: "coworker_tool_call",
        request_kind: "authorization_request",
        authorization_items: [
          {
            id: 42,
            kind: "operation",
            state: "pending",
            capability: "database.read",
            operation: "database.read/query",
            effects: [],
            prerequisite_ids: [],
            app_decision_path: "/api/v1/app/chats/122/pending_actions/501/authorization_items/42/decision",
            app_smart_decision_path: "/api/v1/app/chats/122/pending_actions/501/authorization_items/42/smart_decision",
            smart_option: {
              kind: "allow_chat",
              duration: "chat_session",
              breadth: "resource",
              digest: "abc123",
              summary: { allows: ["Maya may run database.read/query in this chat."], excludes: ["Other operations"] },
              draft: {},
              ceiling: {},
              context: {
                coworker: "Maya",
                operation: "database.read/query",
                repository: "acme/app",
                resource_scope_label: "All tables",
                duration: "chat_session"
              }
            },
            smart_options: [
              {
                kind: "always_allow_command",
                duration: "permanent",
                breadth: "resource",
                digest: "permanent-digest",
                summary: { allows: ["Always allow this exact SSH command."], excludes: ["Other commands"] },
                draft: {},
                ceiling: {},
                context: {
                  coworker: "Maya",
                  operation: "ssh.execute/read",
                  repository: "acme/app",
                  resource_scope_label: "SSH deploy@app.example.com",
                  duration: "permanent"
                }
              },
              {
                kind: "allow_chat",
                duration: "chat_session",
                breadth: "resource",
                digest: "chat-digest",
                summary: { allows: ["Allow this exact SSH command in this chat."], excludes: ["Other chats"] },
                draft: {},
                ceiling: {},
                context: {
                  coworker: "Maya",
                  operation: "ssh.execute/read",
                  repository: "acme/app",
                  resource_scope_label: "SSH deploy@app.example.com",
                  duration: "chat_session"
                }
              }
            ]
          }
        ]
      })
    )

    expect(screen.getByRole("button", { name: "Allow once" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Deny" })).toBeInTheDocument()
    // Remembered scopes live in one explicit scope control, not competing buttons.
    expect(screen.queryByRole("button", { name: /Always allow/ })).not.toBeInTheDocument()
    const scope = screen.getByRole("combobox", { name: "Remember this decision" })
    expect(within(scope).getByRole("option", { name: "Remember this decision…", selected: true })).toBeInTheDocument()
    expect(within(scope).getByRole("option", { name: "Allow this action for this chat" })).toHaveValue("chat_session:resource")
    expect(within(scope).getByRole("option", { name: "Always allow this action" })).toBeInTheDocument()
    fireEvent.change(scope, { target: { value: "chat_session:resource" } })
    expect(screen.getByText("Maya")).toBeInTheDocument()
    expect(screen.getByText("acme/app · SSH deploy@app.example.com")).toBeInTheDocument()
    expect(screen.getByText("This chat only")).toBeInTheDocument()
    expect(screen.getByText("Other chats")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Customize" })).toBeInTheDocument()
    expect(fetchSpy).not.toHaveBeenCalled()

    client.setQueryData(["permission_requests", "summary"], { requests: [] })
    fireEvent.click(screen.getByRole("button", { name: "Confirm" }))
    await waitFor(() => expect(onNotice).toHaveBeenCalledWith("Additional requests resolved: 4"))
    await waitFor(() => expect(client.getQueryState(["permission_requests", "summary"])?.isInvalidated).toBe(true))
    expect(fetchSpy).toHaveBeenCalledWith(
      "/api/v1/app/chats/122/pending_actions/501/authorization_items/42/smart_decision",
      expect.objectContaining({ method: "POST", body: JSON.stringify({ duration: "chat_session", breadth: "resource", digest: "chat-digest" }) })
    )
  })

  it("does not render a reason line when the action has none", () => {
    renderCard(pendingAction({ state: "pending", execution_error: undefined, reason: undefined }))

    expect(screen.queryByText("Reason:")).not.toBeInTheDocument()
  })
})

describe("ProposalCard layout", () => {
  it("shows the requested Job priority", () => {
    renderProposalCard(proposal({ kind: "job", kind_label: "Job", priority: "urgent" }))

    expect(screen.getByText("Priority")).toBeInTheDocument()
    expect(screen.getByText("urgent")).toBeInTheDocument()
  })

  it.each([
    ["Epic", { kind: "epic", kind_label: "Epic", epic_bundle: true }],
    ["GitHub issue", { kind: "github_issue", kind_label: "GitHub issue" }]
  ])("does not show a fabricated Job priority on %s proposals", (_label, overrides) => {
    renderProposalCard(proposal(overrides))

    expect(screen.queryByText("Priority")).not.toBeInTheDocument()
  })

  it("places the slug before dependencies and above the title", () => {
    renderProposalCard(
      proposal({
        title: "Search cards",
        slug: "search-cards",
        has_dependencies: true,
        dependencies: [
          {
            slug: "chat-search-fts5",
            title: "Chat FTS5 infrastructure",
            state: "confirmed",
            confirmed: true,
            anchor_message_id: null,
            materialized_path: null
          }
        ]
      })
    )

    const slug = screen.getByText("search-cards")
    const dependencyLabel = screen.getByText("Depends on:")
    const title = screen.getByRole("heading", { name: "Search cards" })

    expect(slug.compareDocumentPosition(dependencyLabel) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    expect(slug.compareDocumentPosition(title) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    expect(dependencyLabel.compareDocumentPosition(title) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
  })

  it("does not show a redundant state pill for a still-pending proposal", () => {
    renderProposalCard(proposal({ state: "proposed", state_label: "Proposed", proposed: true, resolved: false }))

    expect(screen.queryByTestId("proposal-state-pill")).not.toBeInTheDocument()
  })

  it("shows the state pill once a proposal is resolved", () => {
    renderProposalCard(proposal({ state: "confirmed", state_label: "Confirmed", proposed: false, resolved: true }))

    expect(screen.getByTestId("proposal-state-pill")).toHaveTextContent("Confirmed")
  })

  it("loads a resolved proposal body only when requested", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input) => {
      if (String(input) === "/api/v1/app/chats/122/proposals/17") {
        return Promise.resolve(jsonResponse({ proposal: { id: 17, body: "Full resolved body." } }))
      }
      return Promise.resolve(jsonResponse({}))
    })
    renderProposalCard(
      proposal({
        body: undefined as unknown as string,
        body_path: "/api/v1/app/chats/122/proposals/17",
        state: "confirmed",
        proposed: false,
        resolved: true
      })
    )

    expect(fetchMock.mock.calls.some(([path]) => path === "/api/v1/app/chats/122/proposals/17")).toBe(false)
    fireEvent.click(screen.getByRole("button", { name: "Show proposal body" }))

    await waitFor(() => expect(screen.getByText("Full resolved body.")).toBeInTheDocument())
    expect(fetchMock).toHaveBeenCalledWith("/api/v1/app/chats/122/proposals/17", expect.anything())
  })

  it("wraps long proposal titles inside the card", () => {
    const title = "HAWebhookNowPlayingUpdatesPlaybackStateBrowserDeepLinkToSpecificIntegrationSurfaceWithoutNaturalBreaks"
    renderProposalCard(proposal({ title }))

    expect(screen.getByRole("heading", { name: title })).toHaveClass("min-w-0", "break-words")
  })

  it("gives the dependency info a content-based flex basis so it wraps below a long slug instead of being squeezed onto its line", () => {
    // flex-1 (flex-basis: 0%) reports a zero hypothetical main size to the flex
    // line-wrapping algorithm, so the browser always packs it onto the slug's
    // line and then shrinks it to whatever sliver of space is left -- it never
    // gets promoted to its own line, no matter how little room remains. Using
    // flex-auto (flex-basis: auto) makes its real content size count, so it
    // wraps onto a new line when the slug leaves no room for it.
    renderProposalCard(
      proposal({
        title: "Remove Supervisor chat",
        slug: "remove-supervisor-chat-widen-wakeups",
        has_dependencies: false
      })
    )

    const dependencyInfo = screen.getByText("No dependencies")
    expect(dependencyInfo).toHaveClass("flex-auto")
    expect(dependencyInfo).not.toHaveClass("flex-1")
  })

  it("shows deployment-stage requirements on proposal dependency chips and metadata", () => {
    renderProposalCard(
      proposal({
        kind: "job",
        kind_label: "Job",
        has_dependencies: true,
        depends_on_job_ids: [1],
        dependencies: [
          {
            slug: "JOB-1",
            title: "Prepare release train",
            state: "open",
            confirmed: true,
            anchor_message_id: null,
            materialized_label: "JOB-1",
            materialized_path: "/jobs/1"
          }
        ],
        dependency_requirements: [
          {
            job_id: 1,
            satisfaction_mode: "deployment_stage",
            required_deployment_stage_name: "staging"
          }
        ]
      })
    )

    expect(screen.getByText("mode: deployment stage · stage: staging")).toBeInTheDocument()
    expect(screen.getByText("JOB-1 (mode: deployment stage · stage: staging)")).toBeInTheDocument()
  })

  it("shows dependency requirements on Epic child proposal Job dependencies", () => {
    renderProposalCard(
      proposal({
        kind: "epic",
        kind_label: "Epic",
        epic_bundle: true,
        children: [
          {
            id: 18,
            title: "Child",
            slug: "child",
            body: "Build it.",
            state: "proposed",
            state_label: "Proposed",
            proposed: true,
            repository_slug: "tkadauke/syrus",
            dependencies: ["first-child"],
            depends_on_job_ids: [1],
            dependency_requirements: [
              { proposal_slug: "first-child", satisfaction_mode: "success" },
              {
                job_id: 1,
                satisfaction_mode: "deployment_stage",
                required_deployment_stage_name: "staging"
              }
            ],
            depends_on_epic_ids: [],
            media_ids: [],
            dependency_details: [],
            app_update_path: "/api/v1/app/chats/122/proposals/18",
            app_reject_path: "/api/v1/app/chats/122/proposals/18/reject"
          }
        ]
      })
    )

    fireEvent.click(screen.getByText("Child"))

    expect(screen.getByText("mode: success").parentElement).toHaveTextContent("first-child")
    expect(screen.getByText("mode: deployment stage · stage: staging")).toBeInTheDocument()
  })

  it("shows planned execution capabilities on Job proposal metadata", () => {
    renderProposalCard(
      proposal({
        kind: "job",
        kind_label: "Job",
        planned_execution: {
          capabilities: { os: ["linux"], arch: ["x86_64"] },
          source: "operator"
        }
      })
    )

    expect(screen.getByText("Capabilities")).toBeInTheDocument()
    expect(screen.getByText("os: linux · arch: x86_64")).toBeInTheDocument()
  })

  it("shows planned execution capabilities on Epic child proposals", () => {
    renderProposalCard(
      proposal({
        kind: "epic",
        kind_label: "Epic",
        epic_bundle: true,
        children: [
          {
            id: 18,
            title: "Child",
            slug: "child",
            body: "Build it.",
            state: "proposed",
            state_label: "Proposed",
            proposed: true,
            repository_slug: "tkadauke/syrus",
            dependencies: [],
            depends_on_job_ids: [],
            dependency_requirements: [],
            depends_on_epic_ids: [],
            media_ids: [],
            dependency_details: [],
            planned_execution: {
              capabilities: { os: ["macos"], runtime: ["ios_simulator"] },
              source: "operator"
            },
            app_update_path: "/api/v1/app/chats/122/proposals/18",
            app_reject_path: "/api/v1/app/chats/122/proposals/18/reject"
          }
        ]
      })
    )

    fireEvent.click(screen.getByText("Child"))

    expect(screen.getByText("Capabilities: os: macos · runtime: ios_simulator")).toBeInTheDocument()
  })
})

describe("ProposalCard media", () => {
  afterEach(() => vi.restoreAllMocks())

  it("shows attached media as compact tiles above the action buttons", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(mediaPayload))

    renderProposalCard(proposal({ media_ids: ["snapshot:42"] }))

    await screen.findByText("Annotated layout")
    const tiles = screen.getByTestId("proposal-media-tiles")
    const actions = screen.getByTestId("proposal-action-footer")
    expect(within(tiles).getByText("Annotated layout")).toBeInTheDocument()
    expect(tiles.compareDocumentPosition(actions) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
  })

  it("renders attached image media as a clickable thumbnail preview", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(mediaPayload))

    renderProposalCard(proposal({ media_ids: ["chat_image:77"] }))

    const thumbnail = await screen.findByRole("img", { name: "Safari capture" })
    expect(thumbnail).toHaveAttribute("src", "/api/v1/app/credentials/documents/77/file")
    expect(screen.queryByText("image/png")).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Preview Safari capture" }))

    const preview = within(screen.getByRole("dialog")).getByRole("img", { name: "Safari capture" })
    expect(preview).toHaveAttribute("src", thumbnail.getAttribute("src"))
    expect(thumbnail).toBeInTheDocument()
    expect(preview).not.toBe(thumbnail)
  })

  it("lets proposal edits add and remove media refs", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url.endsWith("/media")) {
        return Promise.resolve(jsonResponse(mediaPayload))
      }
      if (init?.method === "PATCH") return Promise.resolve(jsonResponse(payloadFor(["chats", "122", ""], proposal({ media_ids: ["chat_image:77"] }))))

      return Promise.resolve(jsonResponse({}))
    })

    renderProposalCard(proposal({ media_ids: ["snapshot:42"] }))

    fireEvent.click(screen.getByRole("button", { name: "Edit show-media" }))
    await screen.findByRole("button", { name: "Remove Annotated layout" })
    fireEvent.click(screen.getByRole("button", { name: "Remove Annotated layout" }))
    fireEvent.click(await screen.findByRole("button", { name: "Attach Safari capture" }))
    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    await waitFor(() => {
      const patchCall = fetchSpy.mock.calls.find(([url, init]) => url === "/api/v1/app/chats/122/proposals/17" && init?.method === "PATCH")
      expect(patchCall).toBeTruthy()
      expect(JSON.parse(String(patchCall?.[1]?.body))).toMatchObject({
        proposal: { media_ids: ["chat_image:77"] }
      })
    })
  })
})

describe("ProposalCard provenance", () => {
  it("renders the coworker who authored the proposal", () => {
    renderProposalCard(proposal({ proposer: { type: "coworker", id: 7, label: "Maya", handle: "maya" } }))

    expect(screen.getByTestId("proposal-proposer")).toHaveTextContent("Proposed by Maya @maya")
  })

  it("does not add an authorship label to ordinary chat proposals", () => {
    renderProposalCard(proposal())

    expect(screen.queryByTestId("proposal-proposer")).not.toBeInTheDocument()
  })
})

describe("ProposalCard routing", () => {
  afterEach(() => vi.restoreAllMocks())

  it("shows the selected route on direct Job proposal cards", async () => {
    renderProposalCard(proposal({ kind: "job", kind_label: "Job", route_to_backlog: true, route_label: "Backlog" }))

    expect(screen.getByText("Route")).toBeInTheDocument()
    expect(screen.getAllByText("Backlog").length).toBeGreaterThan(0)
  })

  it("shows an investigation badge on investigation-flagged Job proposal cards", async () => {
    renderProposalCard(proposal({ kind: "job", kind_label: "Job", investigation: true }))

    expect(screen.getByText("Investigation")).toBeInTheDocument()
    expect(screen.getByText("Read-only, no PR expected")).toBeInTheDocument()
  })

  it("does not show an investigation badge on ordinary Job proposal cards", async () => {
    renderProposalCard(proposal({ kind: "job", kind_label: "Job", investigation: false }))

    expect(screen.queryByText("Investigation")).not.toBeInTheDocument()
  })

  it("labels the confirm action Investigate on investigation-flagged Job proposal cards", async () => {
    renderProposalCard(proposal({ kind: "job", kind_label: "Job", investigation: true }))

    const confirmButton = screen.getByRole("button", { name: "Confirm proposal and investigate" })
    expect(confirmButton).toHaveTextContent("Investigate")
    expect(screen.queryByRole("button", { name: "Confirm proposal and implement" })).not.toBeInTheDocument()
  })

  it("labels the confirm action Implement on ordinary Job proposal cards", async () => {
    renderProposalCard(proposal({ kind: "job", kind_label: "Job", investigation: false }))

    const confirmButton = screen.getByRole("button", { name: "Confirm proposal and implement" })
    expect(confirmButton).toHaveTextContent("Implement")
    expect(screen.queryByRole("button", { name: "Confirm proposal and investigate" })).not.toBeInTheDocument()
  })

  it.each(["job", "epic", "child_job"])("saves mixed %s modes and drops deleted edges and obsolete stages", async (kind) => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(mediaPayload)))
    renderProposalEditModal(
      proposal({
        kind,
        epic_bundle: kind === "epic",
        dependency_slugs: ["publish", "old"],
        depends_on_job_ids: [11, 12],
        dependency_requirements: [
          { proposal_slug: "publish", satisfaction_mode: "success" },
          { proposal_slug: "old", satisfaction_mode: "closed" },
          { job_id: 11, satisfaction_mode: "deployment_stage", required_deployment_stage_name: "staging" },
          { job_id: 12, satisfaction_mode: "landed" }
        ]
      })
    )
    expect(screen.getByRole("button", { name: "Remove JOB-11" })).toBeInTheDocument()
    expect(screen.getByLabelText("Mode for JOB-12")).toHaveValue("landed")
    expect(screen.getByLabelText("Upstream deployment stage for JOB-11")).toHaveValue("staging")
    fireEvent.change(screen.getByLabelText("Mode for JOB-11"), { target: { value: "closed" } })
    expect(screen.queryByLabelText("Upstream deployment stage for JOB-11")).toBeNull()
    fireEvent.click(screen.getByRole("button", { name: "Remove old" }))
    fireEvent.change(screen.getByLabelText("Mode for publish"), { target: { value: "deployment_stage" } })
    const stage = screen.getByLabelText("Upstream deployment stage for publish")
    expect(stage).toBeInvalid()
    fireEvent.change(stage, { target: { value: "production" } })
    fireEvent.click(screen.getByRole("button", { name: "Save" }))
    await waitFor(() => {
      const patch = fetchSpy.mock.calls.find(([, init]) => init?.method === "PATCH")
      expect(JSON.parse(String(patch?.[1]?.body)).proposal.dependency_requirements).toEqual([
        { job_id: 11, satisfaction_mode: "closed" },
        { job_id: 12, satisfaction_mode: "landed" },
        { proposal_slug: "publish", satisfaction_mode: "deployment_stage", required_deployment_stage_name: "production" }
      ])
    })
  })

  it("keeps the rejected stage editable and shows the upstream validation error", async () => {
    const message = "The release Job in acme/api has no canary stage."
    vi.spyOn(window, "fetch").mockImplementation((_, init) =>
      Promise.resolve(init?.method === "PATCH" ? jsonResponse({ error: { code: "validation_failed", message } }, 422) : jsonResponse(mediaPayload))
    )
    renderProposalEditModal(proposal({ dependency_slugs: ["release"] }))
    fireEvent.change(screen.getByLabelText("Mode for release"), { target: { value: "deployment_stage" } })
    const stage = screen.getByLabelText("Upstream deployment stage for release")
    fireEvent.change(stage, { target: { value: "canary" } })
    fireEvent.click(screen.getByRole("button", { name: "Save" }))
    expect(await screen.findByRole("alert")).toHaveTextContent(message)
    expect(stage).toHaveValue("canary")
  })

  it("keeps a resolved Epic separate from a Job with the same slug on the card and in edits", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(mediaPayload)))
    const card = proposal({
      kind: "epic",
      epic_bundle: true,
      has_dependencies: true,
      dependency_slugs: ["epic:42"],
      depends_on_epic_ids: [42],
      dependencies: [
        { slug: "epic:42", title: "Publish", state: "proposed", confirmed: false },
        { epic_id: 42, slug: "epic:42", title: "EPIC-42", display_label: "EPIC-42", state: "open", confirmed: true, materialized_path: "/epics/42" }
      ],
      dependency_requirements: [{ proposal_slug: "epic:42", satisfaction_mode: "landed" }]
    })
    renderProposalCard(card)
    expect(screen.getByText("mode: landed").parentElement).toHaveTextContent("Publish")
    expect(screen.getByRole("link", { name: "EPIC-42" })).toHaveAttribute("href", "/epics/42")
    cleanup()

    renderProposalEditModal(card)
    expect(screen.getByLabelText("Mode for epic:42")).toHaveValue("landed")
    expect(screen.getByText("Publish")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Remove epic:42" }))
    expect(screen.getByRole("button", { name: "Remove EPIC-42" })).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Save" }))
    await waitFor(() => {
      const patch = fetchSpy.mock.calls.find(([, init]) => init?.method === "PATCH")
      expect(JSON.parse(String(patch?.[1]?.body)).proposal).toMatchObject({
        dependency_slugs: [],
        dependency_requirements: [],
        depends_on_epic_ids: [42]
      })
    })
  })

  it("offers success for a new unfiled Job on a whole Epic and leaves Epic targets alone", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) =>
      Promise.resolve(
        jsonResponse(
          String(input).includes("proposals/search") ? { proposals: [{ id: 91, slug: "api", title: "Publish API", job_target: true }] } : mediaPayload
        )
      )
    )
    renderProposalEditModal(proposal({ kind: "epic", epic_bundle: true, dependency_slugs: ["earlier-epic"] }))
    expect(screen.queryByLabelText("Mode for earlier-epic")).toBeNull()
    fireEvent.change(screen.getByPlaceholderText("Search proposals"), { target: { value: "api" } })
    fireEvent.click(await screen.findByText("Publish API"))
    expect(screen.getByLabelText("Mode for api")).toHaveValue("success")
  })

  it("lets operators choose backlog routing before confirming a direct Job proposal", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url.endsWith("/media")) return Promise.resolve(jsonResponse(mediaPayload))
      if (init?.method === "PATCH")
        return Promise.resolve(jsonResponse(payloadFor(["chats", "122", ""], proposal({ kind: "job", route_to_backlog: true, route_label: "Backlog" }))))

      return Promise.resolve(jsonResponse({}))
    })

    renderProposalEditModal(proposal({ kind: "job", kind_label: "Job" }))
    const routeGroup = await screen.findByRole("group", { name: "Route" })
    fireEvent.click(within(routeGroup).getByRole("radio", { name: /Backlog/i }))
    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    await waitFor(() => {
      const patchCall = fetchSpy.mock.calls.find(([url, init]) => url === "/api/v1/app/chats/122/proposals/17" && init?.method === "PATCH")
      expect(patchCall).toBeTruthy()
      expect(JSON.parse(String(patchCall?.[1]?.body))).toMatchObject({
        proposal: { route_to_backlog: true }
      })
    })
  })

  it("lets operators confirm a direct Job proposal to backlog from the card", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (init?.method === "POST")
        return Promise.resolve(jsonResponse({ message: "Proposal confirmed.", proposal: proposal({ kind: "job", state: "confirmed", proposed: false }) }))

      return Promise.resolve(jsonResponse({}))
    })

    renderProposalCard(proposal({ kind: "job", kind_label: "Job" }))
    fireEvent.click(screen.getByRole("button", { name: "Confirm proposal to backlog" }))

    await waitFor(() => {
      const postCall = fetchSpy.mock.calls.find(([url, init]) => url === "/api/v1/app/chats/122/proposals/17/confirm" && init?.method === "POST")
      expect(postCall).toBeTruthy()
      expect(JSON.parse(String(postCall?.[1]?.body))).toMatchObject({ route_to_backlog: true })
    })
  })

  it("lets operators confirm a direct Job proposal for implementation from the card", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (init?.method === "POST")
        return Promise.resolve(jsonResponse({ message: "Proposal confirmed.", proposal: proposal({ kind: "job", state: "confirmed", proposed: false }) }))

      return Promise.resolve(jsonResponse({}))
    })

    renderProposalCard(proposal({ kind: "job", kind_label: "Job", route_to_backlog: true, route_label: "Backlog" }))
    fireEvent.click(screen.getByRole("button", { name: "Confirm proposal and implement" }))

    await waitFor(() => {
      const postCall = fetchSpy.mock.calls.find(([url, init]) => url === "/api/v1/app/chats/122/proposals/17/confirm" && init?.method === "POST")
      expect(postCall).toBeTruthy()
      expect(JSON.parse(String(postCall?.[1]?.body))).toMatchObject({ route_to_backlog: false })
    })
  })

  it("lets operators choose backlog or implementation from an Epic proposal card", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((_input, init) => {
      if (init?.method === "POST")
        return Promise.resolve(
          jsonResponse({ message: "Proposal confirmed.", proposal: proposal({ kind: "epic", epic_bundle: true, state: "confirmed", proposed: false }) })
        )

      return Promise.resolve(jsonResponse({}))
    })

    const epic = proposal({ kind: "epic", kind_label: "Epic", epic_bundle: true })
    renderProposalCard(epic)
    fireEvent.click(screen.getByRole("button", { name: "Confirm proposal to backlog" }))

    await waitFor(() => {
      const postCall = fetchSpy.mock.calls.find(([url, init]) => url === "/api/v1/app/chats/122/proposals/17/confirm" && init?.method === "POST")
      expect(JSON.parse(String(postCall?.[1]?.body))).toMatchObject({ route_to_backlog: true })
    })

    cleanup()
    fetchSpy.mockClear()
    renderProposalCard(epic)
    fireEvent.click(screen.getByRole("button", { name: "Confirm proposal and implement" }))

    await waitFor(() => {
      const postCall = fetchSpy.mock.calls.find(([url, init]) => url === "/api/v1/app/chats/122/proposals/17/confirm" && init?.method === "POST")
      expect(JSON.parse(String(postCall?.[1]?.body))).toMatchObject({ start: true, route_to_backlog: false })
    })
  })

  it("does not show route selection for Epic bundle child edits", async () => {
    renderProposalCard(
      proposal({
        kind: "epic",
        kind_label: "Epic",
        epic_bundle: true,
        children: [
          {
            id: 18,
            title: "Child",
            slug: "child",
            body: "Build it.",
            state: "proposed",
            state_label: "Proposed",
            proposed: true,
            repository_slug: "tkadauke/syrus",
            dependencies: [],
            depends_on_job_ids: [],
            depends_on_epic_ids: [],
            media_ids: [],
            dependency_details: [],
            app_update_path: "/api/v1/app/chats/122/proposals/18",
            app_reject_path: "/api/v1/app/chats/122/proposals/18/reject"
          }
        ]
      })
    )

    fireEvent.click(screen.getByRole("button", { name: "Edit child" }))

    expect(await screen.findByRole("dialog", { name: "Edit proposal" })).toBeInTheDocument()
    expect(screen.queryByRole("group", { name: "Route" })).not.toBeInTheDocument()
  })
})

describe("ProposalCard jobs tab attention callback", () => {
  afterEach(() => vi.restoreAllMocks())

  it("reports the confirmed jobs after confirming a Job proposal (never selects a tab)", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (init?.method === "POST")
        return Promise.resolve(jsonResponse({ message: "Proposal confirmed.", proposal: proposal({ kind: "job", state: "confirmed", proposed: false }) }))

      return Promise.resolve(jsonResponse({}))
    })

    const onSelectWorkspaceTab = vi.fn()
    renderProposalCard(proposal({ kind: "job", kind_label: "Job" }), vi.fn(), { onSelectWorkspaceTab })
    fireEvent.click(screen.getByRole("button", { name: "Confirm proposal and implement" }))

    await waitFor(() => expect(onSelectWorkspaceTab).toHaveBeenCalledWith(1))
  })

  it("reports the confirmed jobs after confirming an Epic proposal (never selects a tab)", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (init?.method === "POST")
        return Promise.resolve(
          jsonResponse({ message: "Proposal confirmed.", proposal: proposal({ kind: "epic", epic_bundle: true, state: "confirmed", proposed: false }) })
        )

      return Promise.resolve(jsonResponse({}))
    })

    const onSelectWorkspaceTab = vi.fn()
    renderProposalCard(proposal({ kind: "epic", kind_label: "Epic", epic_bundle: true }), vi.fn(), { onSelectWorkspaceTab })
    fireEvent.click(screen.getByRole("button", { name: "Confirm proposal and implement" }))

    await waitFor(() => expect(onSelectWorkspaceTab).toHaveBeenCalled())
  })

  it("reports the confirmed jobs after confirming a syrus_issue proposal (never selects a tab)", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (init?.method === "POST")
        return Promise.resolve(
          jsonResponse({ message: "Proposal confirmed.", proposal: proposal({ kind: "syrus_issue", state: "confirmed", proposed: false }) })
        )

      return Promise.resolve(jsonResponse({}))
    })

    const onSelectWorkspaceTab = vi.fn()
    renderProposalCard(proposal({ kind: "syrus_issue", kind_label: "Syrus issue" }), vi.fn(), { onSelectWorkspaceTab })
    fireEvent.click(screen.getByRole("button", { name: "Confirm proposal and implement" }))

    await waitFor(() => expect(onSelectWorkspaceTab).toHaveBeenCalled())
  })

  it("does not report jobs after confirming a github_issue proposal", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (init?.method === "POST")
        return Promise.resolve(
          jsonResponse({ message: "Proposal confirmed.", proposal: proposal({ kind: "github_issue", state: "confirmed", proposed: false }) })
        )

      return Promise.resolve(jsonResponse({}))
    })

    const onNotice = vi.fn()
    const onSelectWorkspaceTab = vi.fn()
    renderProposalCard(proposal({ kind: "github_issue", kind_label: "GitHub issue" }), onNotice, { onSelectWorkspaceTab })
    fireEvent.click(screen.getByRole("button", { name: "Confirm" }))

    await waitFor(() => expect(onNotice).toHaveBeenCalledWith("Proposal confirmed."))
    expect(onSelectWorkspaceTab).not.toHaveBeenCalled()
  })

  it("still reports newly confirmed jobs when the jobs tab is already visible", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (init?.method === "POST")
        return Promise.resolve(jsonResponse({ message: "Proposal confirmed.", proposal: proposal({ kind: "job", state: "confirmed", proposed: false }) }))

      return Promise.resolve(jsonResponse({}))
    })

    const onNotice = vi.fn()
    const onSelectWorkspaceTab = vi.fn()
    renderProposalCard(proposal({ kind: "job", kind_label: "Job" }), onNotice, { onSelectWorkspaceTab, chatOverrides: { confirmed_proposal_count: 1 } })
    fireEvent.click(screen.getByRole("button", { name: "Confirm proposal and implement" }))

    await waitFor(() => expect(onSelectWorkspaceTab).toHaveBeenCalledWith(1))
  })

  it("does not report jobs when rejecting a proposal", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (init?.method === "POST")
        return Promise.resolve(
          jsonResponse({ message: "Proposal rejected.", proposal: proposal({ kind: "job", state: "rejected", proposed: false, resolved: true }) })
        )

      return Promise.resolve(jsonResponse({}))
    })

    const onNotice = vi.fn()
    const onSelectWorkspaceTab = vi.fn()
    renderProposalCard(proposal({ kind: "job", kind_label: "Job" }), onNotice, { onSelectWorkspaceTab })
    fireEvent.click(screen.getByRole("button", { name: "Reject proposal" }))

    await waitFor(() => expect(onNotice).toHaveBeenCalledWith("Proposal rejected."))
    expect(onSelectWorkspaceTab).not.toHaveBeenCalled()
  })
})

describe("ProposalCard live sync", () => {
  afterEach(() => vi.restoreAllMocks())

  it("dispatches syrus:proposal-updated and patches the cache after confirming", async () => {
    const confirmed = proposal({ state: "confirmed", state_label: "Confirmed", proposed: false, resolved: true })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url.endsWith("/media")) return Promise.resolve(jsonResponse(mediaPayload))
      if (init?.method === "POST") return Promise.resolve(jsonResponse({ message: "Proposal confirmed.", proposal: confirmed }))

      return Promise.resolve(jsonResponse({}))
    })

    const dispatched: CustomEvent[] = []
    window.addEventListener("syrus:proposal-updated", (e) => dispatched.push(e as CustomEvent))

    const { client, queryKey } = renderProposalCard(proposal())
    fireEvent.click(screen.getByRole("button", { name: "Confirm proposal and implement" }))

    await waitFor(() => expect(dispatched).toHaveLength(1))
    expect(dispatched[0].detail).toEqual({ chatSessionId: "122", proposal: confirmed })

    const cached = client.getQueryData<ChatPayload>(queryKey)
    expect(cached?.messages[0].proposal?.state).toBe("confirmed")
  })

  function jobStatusSeed(ids: number[]) {
    return { items: [], pending_proposals: ids.map((id) => ({ id, kind: "job", state: "proposed", title: `P${id}` })) }
  }

  it.each([
    ["confirming", "Confirm proposal and implement", "confirmed"],
    ["rejecting", "Reject proposal", "rejected"]
  ])("removes the resolved proposal from this chat's job_status cache after %s, without any AppEvent", async (_label, buttonName, state) => {
    const resolved = proposal({ state, proposed: false, resolved: true })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url.endsWith("/media")) return Promise.resolve(jsonResponse(mediaPayload))
      if (init?.method === "POST") return Promise.resolve(jsonResponse({ message: "ok", proposal: resolved }))
      return Promise.resolve(jsonResponse({}))
    })

    const { client } = renderProposalCard(proposal())
    const otherChat = jobStatusSeed([resolved.id])
    client.setQueryData(["chats", "122", "job_status"], jobStatusSeed([resolved.id, 999]))
    client.setQueryData(["chats", "555", "job_status"], otherChat)
    fireEvent.click(screen.getByRole("button", { name: buttonName }))

    await waitFor(() => {
      const mine = client.getQueryData<{ pending_proposals: { id: number }[] }>(["chats", "122", "job_status"])
      expect(mine?.pending_proposals.map((entry) => entry.id)).toEqual([999])
    })
    expect(client.getQueryData(["chats", "555", "job_status"])).toBe(otherChat)
    expect(client.getQueryState(["chats", "122", "job_status"])?.isInvalidated).toBe(true)
    expect(client.getQueryState(["chats", "555", "job_status"])?.isInvalidated).toBe(false)
  })

  it("dispatches syrus:proposal-updated after rejecting", async () => {
    const rejected = proposal({ state: "rejected", state_label: "Rejected", proposed: false, resolved: true })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url.endsWith("/media")) return Promise.resolve(jsonResponse(mediaPayload))
      if (init?.method === "POST") return Promise.resolve(jsonResponse({ message: "Proposal rejected.", proposal: rejected }))

      return Promise.resolve(jsonResponse({}))
    })

    const dispatched: CustomEvent[] = []
    window.addEventListener("syrus:proposal-updated", (e) => dispatched.push(e as CustomEvent))

    renderProposalCard(proposal())
    fireEvent.click(screen.getByRole("button", { name: "Reject proposal" }))

    await waitFor(() => expect(dispatched).toHaveLength(1))
    expect(dispatched[0].detail).toEqual({ chatSessionId: "122", proposal: rejected })
  })

  it("dispatches syrus:proposal-updated after editing and saving a proposal", async () => {
    const updatedProposal = proposal({ title: "Updated title" })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url.endsWith("/media")) return Promise.resolve(jsonResponse(mediaPayload))
      if (init?.method === "PATCH") {
        return Promise.resolve(
          jsonResponse({
            ...payloadFor(["chats", "122", ""], updatedProposal),
            proposal: updatedProposal
          })
        )
      }

      return Promise.resolve(jsonResponse({}))
    })

    const dispatched: CustomEvent[] = []
    window.addEventListener("syrus:proposal-updated", (e) => dispatched.push(e as CustomEvent))

    renderProposalEditModal(proposal())
    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    await waitFor(() => expect(dispatched).toHaveLength(1))
    expect(dispatched[0].detail).toEqual({ chatSessionId: "122", proposal: updatedProposal })
  })
})

describe("ProposalCard with a mounted Jobs tab", () => {
  afterEach(() => vi.restoreAllMocks())

  const jobItem = {
    kind: "job",
    job_id: 8882,
    slug: "JOB-8882",
    title: "Materialized job",
    state: "open",
    workflow_step: null,
    active_workflow: null,
    pr_number: null,
    pr_url: null,
    blocker: null,
    updated_at: "2026-01-01T12:00:00Z"
  }
  const childJob = { ...jobItem, job_id: 8884, slug: "JOB-8884", title: "Epic child job" }
  const epicItem = {
    kind: "epic",
    epic_id: 77,
    slug: "EPIC-77",
    title: "Materialized epic",
    state: "in_progress",
    progress: { done: 0, total: 1 },
    children: [childJob],
    latest_updated_at: "2026-01-01T12:00:00Z"
  }
  const pendingEntry = { id: 17, kind: "job", title: "Show media", state: "proposed", anchor_message_id: null, active_children_count: null }

  // Renders the real conversation card and the real Jobs panel under ONE
  // QueryClient. No AppEvent is ever delivered: only the HTTP response of the
  // confirm/reject POST and the follow-up job_status GET can heal the panel.
  function renderCardAndJobsTab(materialized: unknown[], resolvedState: string, cardOverrides: Partial<ChatProposal> = {}) {
    let resolved = false
    let jobStatusFetches = 0
    const resolvedProposal = proposal({ ...cardOverrides, state: resolvedState, proposed: false, resolved: true })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url.endsWith("/media")) return Promise.resolve(jsonResponse(mediaPayload))
      if (init?.method === "POST") {
        resolved = true
        return Promise.resolve(jsonResponse({ message: "done", proposal: resolvedProposal }))
      }
      if (url.endsWith("/job_status")) {
        jobStatusFetches += 1
        return Promise.resolve(jsonResponse({ pending_proposals: resolved ? [] : [pendingEntry], items: resolved ? materialized : [] }))
      }
      return Promise.resolve(jsonResponse({}))
    })

    const queryKey: ChatQueryKey = ["chats", "122", ""]
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const card = proposal(cardOverrides)
    client.setQueryData(queryKey, payloadFor(queryKey, card))
    client.setQueryData(["bootstrap"], { current_user: { id: 1, role: "developer", admin: true } })
    client.setQueryData(["chat_media", "122"], mediaPayload)
    render(
      <MemoryRouter>
        <QueryClientProvider client={client}>
          <ProposalCard onNotice={vi.fn()} prefix="" proposal={card} queryKey={queryKey} />
          <ChatJobStatusPanel chatId="122" />
        </QueryClientProvider>
      </MemoryRouter>
    )
    return { client, jobStatusFetches: () => jobStatusFetches }
  }

  it("replaces the Proposed entry with the materialized Job without a remount", async () => {
    const { jobStatusFetches } = renderCardAndJobsTab([jobItem], "confirmed")
    const panel = await screen.findByLabelText("Proposed")
    expect(within(panel).getByText("Show media")).toBeInTheDocument()
    const before = jobStatusFetches()

    fireEvent.click(screen.getByRole("button", { name: "Confirm proposal and implement" }))

    expect(await screen.findByText("Materialized job")).toBeInTheDocument()
    expect(screen.queryByLabelText("Proposed")).not.toBeInTheDocument()
    expect(jobStatusFetches()).toBeGreaterThan(before)
  })

  it("shows a confirmed Epic bundle's materialized Epic and children", async () => {
    renderCardAndJobsTab([epicItem], "confirmed", { kind: "epic", kind_label: "Epic", epic_bundle: true })
    await screen.findByLabelText("Proposed")

    fireEvent.click(screen.getByRole("button", { name: "Confirm proposal and implement" }))

    expect(await screen.findByText("Materialized epic")).toBeInTheDocument()
    expect(screen.queryByLabelText("Proposed")).not.toBeInTheDocument()
    expect(await screen.findByText("Epic child job")).toBeInTheDocument()
  })

  it("drops a rejected proposal without creating anything in the Jobs tab", async () => {
    renderCardAndJobsTab([], "rejected")
    await screen.findByLabelText("Proposed")

    fireEvent.click(screen.getByRole("button", { name: "Reject proposal" }))

    await waitFor(() => expect(screen.queryByLabelText("Proposed")).not.toBeInTheDocument())
    expect(screen.queryByText("Materialized job")).not.toBeInTheDocument()
    expect(screen.getByText("No confirmed proposals yet.")).toBeInTheDocument()
  })

  it("still updates a secondary tab through the AppEvent path, including withdrawn proposals", async () => {
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ pending_proposals: [pendingEntry], items: [] }))
    render(
      <MemoryRouter>
        <QueryClientProvider client={client}>
          <ChatJobStatusPanel chatId="122" />
        </QueryClientProvider>
      </MemoryRouter>
    )
    expect(await screen.findByText("Show media")).toBeInTheDocument()
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ pending_proposals: [], items: [] }))

    act(() => {
      applyAppEvent(client, {
        type: "chat.updated",
        resource: "chat",
        id: 122,
        changed: ["proposal"],
        payload: { action: "update_proposal", proposal_id: 17, job_status_proposal: { ...pendingEntry, state: "withdrawn" } }
      })
    })

    await waitFor(() => expect(screen.queryByText("Show media")).not.toBeInTheDocument())
  })
})
