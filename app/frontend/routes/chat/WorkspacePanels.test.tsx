import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { afterAll, beforeAll, beforeEach, describe, expect, it, vi } from "vitest"
import { MemoryRouter } from "react-router-dom"
import { ChatSettingsDialog, ChatWorkspacePanel, PreviewPanelFrame } from "./WorkspacePanels"
import type { ChatPayload } from "../../api/chats"
import {
  closeChatPreviewPanel,
  fetchChatMedia,
  fetchChatMediaArtifact,
  fetchChatMessagePins,
  fetchChatPreviewPanelAccessToken,
  fetchChatPreviewPanelFile,
  fetchPreviewPanelHistory,
  fetchCodingCommits,
  fetchCodingDiff,
  fetchCodingFileContent,
  fetchCodingFileTree,
  refreshCodingRelay,
  fetchWhiteboardSnapshots,
  openCodingHtmlPreview,
  updateChatPreviewPanelVisibility,
  uploadChatAttachment
} from "../../api/chats"
import { ApiError } from "../../api/client"
import * as api from "../../api/client"
import { ActionScope } from "../../actions/ActionScope"

// jsdom has no Navigation API; interactive previews fail closed without it.
beforeAll(() => {
  Object.defineProperty(window, "navigation", {
    value: { addEventListener: () => {}, removeEventListener: () => {} },
    configurable: true
  })
})
afterAll(() => {
  delete (window as unknown as { navigation?: unknown }).navigation
})
import type { WorkspaceTab } from "./workspaceTabs"
import { clearDraftAttachments, getDraftAttachments } from "./attachmentDraftStore"
import { chatPinsQueryKey } from "./pins"
import { CHAT_DIFF_FILES_COLLAPSED_KEY, CHAT_DIFF_FILES_WIDTH_KEY, CHAT_FILES_TREE_COLLAPSED_KEY, CHAT_FILES_TREE_WIDTH_KEY } from "./constants"

const actionCable = vi.hoisted(() => {
  const createSubscription = vi.fn(() => ({ perform: vi.fn(), unsubscribe: vi.fn() }))
  const createConsumer = vi.fn(() => ({ subscriptions: { create: createSubscription } }))
  return { createConsumer, createSubscription }
})

vi.mock("@rails/actioncable", () => ({
  createConsumer: actionCable.createConsumer
}))

const previewCapabilityApi = vi.hoisted(() => ({
  checkPreviewCapability: vi.fn(),
  grantPreviewCapability: vi.fn(),
  spendPreviewCapability: vi.fn(),
  fetchBrokeredRequest: vi.fn()
}))
vi.mock("../../api/previewCapabilities", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../../api/previewCapabilities")>()),
  ...previewCapabilityApi
}))

vi.mock("../../api/chats", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../../api/chats")>()
  return {
    ...actual,
    closeChatPreviewPanel: vi.fn(),
    fetchChatMedia: vi.fn(),
    fetchChatMediaArtifact: vi.fn(),
    fetchChatMessagePins: vi.fn(),
    fetchChatPreviewPanelAccessToken: vi.fn(),
    fetchChatPreviewPanelFile: vi.fn(),
    fetchPreviewPanelHistory: vi.fn(),
    fetchCodingCommits: vi.fn(),
    fetchCodingDiff: vi.fn(),
    fetchCodingFileContent: vi.fn(),
    fetchCodingFileTree: vi.fn(),
    refreshCodingRelay: vi.fn(),
    fetchWhiteboardSnapshots: vi.fn(),
    openCodingHtmlPreview: vi.fn(),
    updateChatPreviewPanelVisibility: vi.fn(),
    uploadChatAttachment: vi.fn()
  }
})

vi.mock("../../pluginWorkspaceTabs", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../../pluginWorkspaceTabs")>()
  return {
    ...actual,
    pluginWorkspaceTabComponentFor: (key: string | null | undefined) =>
      key === "test_plugin/DemoTab"
        ? function DemoTab() {
            return <div>Demo tab content</div>
          }
        : actual.pluginWorkspaceTabComponentFor(key)
  }
})

function makePayload(overrides: Partial<ChatPayload["chat"]> = {}): ChatPayload {
  return {
    chat: {
      id: 1,
      title: "Test chat",
      title_pending: false,
      pinned: false,
      pinned_context: null,
      chat_path: "/chats/1",
      repository: { id: 2, slug: "acme/repo", repository_path: "/repositories/2" },
      mode: "planning",
      stop_requested_at: null,
      cumulative_input_tokens: 0,
      cumulative_output_tokens: 0,
      cumulative_cost_usd: 0,
      confirmed_proposal_count: 0,
      ...overrides
    },
    chat_available: true,
    switching_provider: false,
    has_more_older: false,
    messages: [],
    bookmarks: [],
    recent_chats: [],
    pending_actions: [],
    agent_questions: [],
    queued_messages: [],
    scratchpad_items: [],
    video_walkthroughs: [],
    preview_panels: [],
    workspace_tabs: [],
    attachment_groups: { repositories: [], epics: [], jobs: [], documents: [] },
    documents_in_scope: [],
    attachment_results: [],
    whiteboard: { version: 1, elements: [], appState: {}, files: {} },
    paths: {
      credentials_path: "/credentials",
      repositories_path: "/repositories",
      app_messages_path: "/api/v1/app/chats/1/messages",
      app_message_path: "/api/v1/app/chats/1/message",
      app_rename_path: "/api/v1/app/chats/1/rename",
      app_clear_path: "/api/v1/app/chats/1/messages",
      app_branch_path: "/api/v1/app/chats/1/branch",
      app_share_path: "/api/v1/app/chats/1/share",
      app_enqueue_message_path: "/api/v1/app/chats/1/queued_messages",
      app_scheduled_messages_path: "/api/v1/app/chats/1/scheduled_messages",
      app_stop_path: "/api/v1/app/chats/1/stop",
      app_daemon_connection_path: "/api/v1/app/chats/1/daemon_connection",
      app_switch_provider_path: "/api/v1/app/chats/1/switch_provider",
      app_bookmarks_path: "/api/v1/app/chats/1/bookmarks",
      app_attachments_path: "/api/v1/app/chats/1/attachments",
      app_video_walkthroughs_path: "/api/v1/app/chats/1/video_walkthroughs",
      app_whiteboard_path: "/api/v1/app/chats/1/whiteboard",
      app_scratchpad_reorder_path: "/api/v1/app/chats/1/scratchpad_items/reorder"
    },
    gemini_configured: false,
    walkthroughs_enabled: false,
    coding_mode_enabled: false,
    local_mode_enabled: false,
    local_tunnel_connected: false
  } as ChatPayload
}

function renderDialog(payload: ChatPayload, onClose = () => {}) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={client}>
      <MemoryRouter>
        <ChatSettingsDialog onClose={onClose} payload={payload} prefix="" queryKey={["chats", "1", ""] as const} />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function makeCodingPayload(overrides: Partial<ChatPayload> = {}, agentBusy = false): ChatPayload {
  const payload = makePayload({
    mode: "coding",
    coding_checkout_branch: "syrus/chat-1"
  })
  return {
    ...payload,
    ...overrides,
    chat: { ...payload.chat, ...overrides.chat, agent_busy: agentBusy },
    coding_mode_enabled: true,
    paths: {
      ...payload.paths,
      app_coding_files_path: "/api/v1/app/chats/1/coding_files",
      app_coding_relay_refresh_path: "/api/v1/app/chats/1/coding_relay_refresh",
      app_coding_commits_path: "/api/v1/app/chats/1/coding_commits",
      app_coding_file_path: "/api/v1/app/chats/1/coding_file",
      app_coding_file_preview_path: "/api/v1/app/chats/1/coding_file_preview",
      app_coding_diff_path: "/api/v1/app/chats/1/coding_diff",
      ...overrides.paths
    }
  }
}

// Unlike Coding Mode, the read-only file actions (coding_files/coding_file)
// work for a planning-mode chat's attached repository regardless of the
// coding_mode feature flag -- see readOnlyFilesTabVisible and the
// chats_controller.rb comment on #coding_files. The commits/diff paths are
// deliberately omitted: those stay Coding-Mode-only.
function makePlanningFilesPayload(overrides: Partial<ChatPayload> = {}): ChatPayload {
  const payload = makePayload({ mode: "planning" })
  return {
    ...payload,
    ...overrides,
    coding_mode_enabled: false,
    paths: {
      ...payload.paths,
      app_coding_files_path: "/api/v1/app/chats/1/coding_files",
      app_coding_file_path: "/api/v1/app/chats/1/coding_file",
      app_coding_file_preview_path: "/api/v1/app/chats/1/coding_file_preview",
      ...overrides.paths
    }
  }
}

function renderWorkspacePanel(
  payload: ChatPayload,
  options: {
    activeTab?: WorkspaceTab
    onSelectTab?: (tab: WorkspaceTab | null) => void
    onToggleCollapse?: () => void
    onBookmarkSelect?: (messageId: number) => void
    onNotice?: (message: string | null) => void
    contextFindOpenerRef?: { current: (() => boolean) | null }
  } = {}
) {
  // Queries that supply their own retry predicate should still exercise every
  // attempt, but production backoff delays do not add signal to component tests.
  const client = new QueryClient({ defaultOptions: { queries: { retry: false, retryDelay: 0 } } })
  if (options.activeTab !== "pinned") {
    client.setQueryData(chatPinsQueryKey(payload.chat.id, ""), { pins: [] })
  }
  return render(
    <QueryClientProvider client={client}>
      <MemoryRouter>
        <ChatWorkspacePanel
          activeTab={options.activeTab ?? "files"}
          contextFindOpenerRef={options.contextFindOpenerRef}
          onSelectTab={options.onSelectTab ?? (() => {})}
          payload={payload}
          queryKey={["chats", "1", ""] as const}
          onToggleCollapse={options.onToggleCollapse}
          onBookmarkSelect={options.onBookmarkSelect ?? (() => {})}
          onNotice={options.onNotice ?? (() => {})}
        />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("ChatSettingsDialog", () => {
  it("renders the Repository settings link", () => {
    renderDialog(makePayload())
    expect(screen.getByRole("link", { name: "Repository settings" })).toBeInTheDocument()
  })

  it("renders the Chat credentials link", () => {
    renderDialog(makePayload())
    expect(screen.getByRole("link", { name: "Chat credentials" })).toBeInTheDocument()
  })

  it("steps back from the recovery picker and dismisses only the active dialog", async () => {
    const onClose = vi.fn()
    const client = new QueryClient()
    const bootstrap = { current_user: { id: 1, role: "user", admin: true, locale: "en" as const }, app: {} }
    client.setQueryData(["bootstrap"], bootstrap)
    const discovery = vi.spyOn(api, "postJson").mockResolvedValue({ rows: [{ key: "reenqueue_work" }] })
    try {
      render(
        <QueryClientProvider client={client}>
          <MemoryRouter>
            <ActionScope bootstrap={bootstrap}>
              <ChatSettingsDialog onClose={onClose} payload={makePayload()} prefix="" queryKey={["chats", "1", ""]} />
            </ActionScope>
          </MemoryRouter>
        </QueryClientProvider>
      )
      const launcher = await screen.findByRole("button", { name: "Recovery" })
      launcher.focus()
      fireEvent.click(launcher)
      fireEvent.click(await screen.findByRole("button", { name: "Re-enqueue work" }))
      screen.getByLabelText("Target ID").focus()
      fireEvent.keyDown(document.activeElement!, { key: "Escape" })
      expect(onClose).not.toHaveBeenCalled()
      const row = screen.getByRole("button", { name: "Re-enqueue work" })
      expect(row).toHaveFocus()
      fireEvent.click(row)
      fireEvent.click(screen.getByRole("button", { name: "Back" }))
      expect(screen.getByRole("button", { name: "Re-enqueue work" })).toHaveFocus()
      fireEvent.keyDown(document, { key: "Escape" })
      expect(onClose).not.toHaveBeenCalled()
      expect(launcher).toHaveFocus()
      fireEvent.keyDown(document, { key: "Escape" })
      expect(onClose).toHaveBeenCalledOnce()
    } finally {
      discovery.mockRestore()
    }
  })

  it("closes on Escape", () => {
    const onClose = vi.fn()
    renderDialog(makePayload(), onClose)

    fireEvent.keyDown(document, { key: "Escape" })

    expect(onClose).toHaveBeenCalledTimes(1)
  })

  it("shows the fallback provider when no effective provider label is set and no switch is available", () => {
    const payload = makePayload({
      effective_chat_provider: "provider_a",
      effective_chat_provider_label: undefined
    })
    renderDialog(payload)
    expect(screen.getByText("provider_a")).toBeInTheDocument()
    expect(screen.queryByLabelText("Chat provider")).not.toBeInTheDocument()
  })

  it("shows the effective provider label when one is set and no switch is available", () => {
    const payload = makePayload({
      effective_chat_provider_label: "Provider A"
    })
    renderDialog(payload)
    expect(screen.getByText("Provider A")).toBeInTheDocument()
    expect(screen.queryByLabelText("Chat provider")).not.toBeInTheDocument()
  })

  it("does not render workflow failover copy in chat provider settings", () => {
    renderDialog(
      makePayload({
        effective_chat_provider: "claude",
        effective_chat_provider_label: "Claude",
        provider_availability: {
          provider: "claude",
          label: "Claude Code",
          model: null,
          state: "open",
          open: true,
          usage_exhausted: false,
          retry_after: "2026-08-01T12:10:00Z",
          reason: "Provider appears temporarily unavailable.",
          message: "Claude Code appears temporarily unavailable."
        }
      })
    )

    expect(screen.getByText("Claude")).toBeInTheDocument()
    expect(screen.queryByText(/running this workflow with/)).not.toBeInTheDocument()
    expect(screen.queryByText(/automatic failover/i)).not.toBeInTheDocument()
  })

  it("shows the current provider without a settings dropdown when multiple providers are configured", () => {
    const payload = makePayload({
      chat_provider: "claude",
      effective_chat_provider: "claude",
      effective_chat_provider_label: "Claude",
      chat_provider_options: [
        { value: "claude", label: "Claude", configured: true, effective_provider: "claude", effective_label: "Claude" },
        { value: "codex", label: "Codex", configured: true, effective_provider: "codex", effective_label: "Codex" }
      ]
    })

    renderDialog(payload)

    expect(screen.getByText("Claude")).toBeInTheDocument()
    expect(screen.queryByLabelText("Chat provider")).not.toBeInTheDocument()
  })

  it("renders the selected provider's icon at the expected size", () => {
    const payload = makePayload({
      chat_provider: "claude",
      effective_chat_provider: "claude",
      effective_chat_provider_label: "Claude",
      chat_provider_options: [
        { value: "claude", label: "Claude", configured: true, effective_provider: "claude", effective_label: "Claude" },
        { value: "codex", label: "Codex", configured: true, effective_provider: "codex", effective_label: "Codex" }
      ]
    })

    renderDialog(payload)

    const icon = screen.getByText("Claude").parentElement?.querySelector('img[src="/plugin-icons/claude_agent.svg"]')
    expect(icon).toBeInTheDocument()
    expect(icon).toHaveClass("h-4", "w-4")
  })
})

describe("ChatWorkspacePanel coding files", () => {
  beforeEach(() => {
    vi.clearAllMocks()
    vi.stubGlobal("innerWidth", 1024)
    window.localStorage.removeItem(CHAT_FILES_TREE_COLLAPSED_KEY)
    window.localStorage.removeItem(CHAT_FILES_TREE_WIDTH_KEY)
    window.localStorage.removeItem(CHAT_DIFF_FILES_COLLAPSED_KEY)
    window.localStorage.removeItem(CHAT_DIFF_FILES_WIDTH_KEY)
    vi.mocked(fetchChatMessagePins).mockResolvedValue({ pins: [] })
    vi.mocked(fetchCodingCommits).mockResolvedValue({ commits: [] })
  })

  it("pauses busy polling after the coding relay reports unavailable", async () => {
    const retryAfter = 30
    vi.mocked(fetchCodingFileTree).mockRejectedValue(
      new ApiError("Coding checkout relay is unavailable; refresh is queued.", {
        status: 503,
        code: "relay_unavailable",
        retryAfter
      })
    )

    vi.useFakeTimers()
    try {
      renderWorkspacePanel(makeCodingPayload({}, true))
      await act(async () => vi.advanceTimersToNextTimerAsync())
      expect(screen.getByText("Checkout isn't ready yet — fetching…")).toBeInTheDocument()
      vi.mocked(fetchCodingFileTree).mockClear()

      await act(async () => vi.advanceTimersByTimeAsync(retryAfter * 1000 - 1))
      expect(fetchCodingFileTree).not.toHaveBeenCalled()
    } finally {
      vi.useRealTimers()
    }
  })

  it("shows a not-ready message instead of a hard error when the checkout isn't cloned yet", async () => {
    vi.mocked(fetchCodingFileTree).mockRejectedValue(
      new ApiError("Coding checkout relay is unavailable; refresh is queued.", {
        status: 503,
        code: "relay_unavailable",
        retryAfter: 30
      })
    )

    renderWorkspacePanel(makeCodingPayload())

    expect(await screen.findByText("Checkout isn't ready yet — fetching…")).toBeInTheDocument()
    expect(screen.queryByText("Could not load file tree.")).not.toBeInTheDocument()
  })

  it("shows the hard error for a real file tree failure", async () => {
    vi.mocked(fetchCodingFileTree).mockRejectedValue(new ApiError("boom", { status: 500 }))

    renderWorkspacePanel(makeCodingPayload())

    expect(await screen.findByText("Could not load file tree.")).toBeInTheDocument()
    expect(vi.mocked(fetchCodingFileTree).mock.calls.length).toBeGreaterThan(1)
    expect(screen.queryByText("Checkout isn't ready yet — fetching…")).not.toBeInTheDocument()
  })

  it("shows an actionable retry after bounded relay recovery fails", async () => {
    vi.mocked(fetchCodingFileTree).mockRejectedValue(
      new ApiError("Coding checkout is reconnecting.", {
        status: 503,
        code: "relay_unavailable",
        payload: { error: { recovery: { status: "failed", attempt: 1, failed: true } } }
      })
    )
    vi.mocked(refreshCodingRelay).mockResolvedValue({ status: "queued", attempt: 2 })

    renderWorkspacePanel(makeCodingPayload())
    fireEvent.click(await screen.findByRole("button", { name: "Retry connection" }))

    await waitFor(() => expect(refreshCodingRelay).toHaveBeenCalledWith("/api/v1/app/chats/1/coding_relay_refresh"))
    expect(screen.getByText("The checkout could not reconnect. Your chat and checkout are unchanged.")).toBeInTheDocument()
  })

  it("renders file content with highlighted spans and line numbers", async () => {
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: ["app/example.ts"] })
    vi.mocked(fetchCodingFileContent).mockResolvedValue({
      binary: false,
      content: "const answer = 42\n",
      path: "app/example.ts",
      too_large: false
    })

    const { container } = renderWorkspacePanel(makeCodingPayload())
    fireEvent.click(await screen.findByRole("button", { name: /app/ }))
    fireEvent.click(await screen.findByRole("button", { name: "example.ts" }))

    expect(await screen.findByTestId("coding-source-viewer")).toBeInTheDocument()
    expect(screen.getByText("1")).toBeInTheDocument()
    const keyword = await screen.findByText("const")
    expect(keyword.tagName).toBe("SPAN")
    expect(keyword.style.color).toBe("var(--shiki-token-keyword)")
    expect(container.querySelector("pre code")).not.toBeInTheDocument()
  })

  it("defaults Markdown to Raw, renders it safely, and switches back", async () => {
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: ["README.md"] })
    vi.mocked(fetchCodingFileContent).mockResolvedValue({
      binary: false,
      content: "# Widgets\n<script>window.pwned = true</script>\n",
      path: "README.md",
      preview_kind: "markdown",
      too_large: false
    })

    const contextFindOpenerRef = { current: null as (() => boolean) | null }
    renderWorkspacePanel(makeCodingPayload(), { contextFindOpenerRef })
    fireEvent.click(await screen.findByRole("button", { name: "README.md" }))

    expect(await screen.findByTestId("coding-source-viewer")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Raw" })).toHaveAttribute("aria-pressed", "true")
    expect(contextFindOpenerRef.current?.()).toBe(true)
    fireEvent.click(screen.getByRole("button", { name: "Rendered" }))

    expect(await screen.findByRole("heading", { name: "Widgets" })).toBeInTheDocument()
    expect(document.querySelector("script")).not.toBeInTheDocument()
    expect(screen.getByText("<script>window.pwned = true</script>")).toBeInTheDocument()
    expect(contextFindOpenerRef.current?.()).toBe(false)
    fireEvent.click(screen.getByRole("button", { name: "Raw" }))
    expect(await screen.findByTestId("coding-source-viewer")).toBeInTheDocument()
  })

  it("resets Markdown to Raw when the selected file changes", async () => {
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: ["first.md", "second.md"] })
    vi.mocked(fetchCodingFileContent).mockImplementation(async (_path, filePath) => ({
      binary: false,
      content: `# ${filePath}`,
      path: filePath,
      preview_kind: "markdown",
      too_large: false
    }))

    renderWorkspacePanel(makeCodingPayload())
    fireEvent.click(await screen.findByRole("button", { name: "first.md" }))
    fireEvent.click(await screen.findByRole("button", { name: "Rendered" }))
    expect(await screen.findByRole("heading", { name: "first.md" })).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "second.md" }))
    expect(await screen.findByTestId("coding-source-viewer")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Raw" })).toHaveAttribute("aria-pressed", "true")
  })

  it("keeps the mode control and rendered Markdown contained at mobile width", async () => {
    vi.stubGlobal("innerWidth", 402)
    window.dispatchEvent(new Event("resize"))
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: ["README.md"] })
    vi.mocked(fetchCodingFileContent).mockResolvedValue({
      binary: false,
      content: "| A | B |\n|---|---|\n| one | two |",
      path: "README.md",
      preview_kind: "markdown",
      too_large: false
    })

    renderWorkspacePanel(makeCodingPayload())
    fireEvent.click(await screen.findByRole("button", { name: "README.md" }))
    const group = await screen.findByRole("group", { name: "File view mode" })
    expect(group).toHaveClass("max-w-full")
    fireEvent.click(screen.getByRole("button", { name: "Rendered" }))
    expect(document.querySelector(".chat-prose")).toHaveClass("min-w-0", "overflow-x-auto")
  })

  it("keeps plain source Raw-only (no preview kind) and opens binary renderables directly", async () => {
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: ["index.html", "logo.svg", "manual.pdf"] })
    vi.mocked(fetchCodingFileContent).mockImplementation(async (_path, filePath) => ({
      binary: filePath !== "index.html",
      content: filePath === "index.html" ? "<script>alert(1)</script>" : null,
      path: filePath,
      preview_kind: filePath === "logo.svg" ? ("image" as const) : filePath === "manual.pdf" ? ("pdf" as const) : undefined,
      too_large: false
    }))

    renderWorkspacePanel(makeCodingPayload())
    fireEvent.click(await screen.findByRole("button", { name: "index.html" }))
    expect(await screen.findByTestId("coding-source-viewer")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Rendered" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "logo.svg" }))
    const image = await screen.findByRole("img", { name: "logo.svg" })
    expect(image).toHaveAttribute("src", "/api/v1/app/chats/1/coding_file_preview?path=logo.svg")
    expect(screen.queryByRole("button", { name: "Raw" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "manual.pdf" }))
    const frame = await screen.findByTitle("manual.pdf")
    expect(frame).not.toHaveAttribute("sandbox")
  })

  describe("repository HTML preview", () => {
    const sha = "abc1234abc1234abc1234abc1234abc1234abc12"
    const otherSha = "def5678def5678def5678def5678def5678def56"

    function snapshot(mode: "static" | "interactive", overrides: Record<string, unknown> = {}) {
      return {
        panel: {
          id: 31,
          title: "index.html",
          file_count: 2,
          url: "http://preview-panel-31.lvh.me",
          visibility: "private",
          app_visibility_path: "/api/v1/app/preview_panels/31",
          app_export_path: "/api/v1/app/preview_panels/31/export",
          app_file_base_path: "/api/v1/app/preview_panels/31/files",
          app_token_path: "/api/v1/app/preview_panels/31/token",
          current_version_id: 90,
          entry_path: "index.html",
          entry_content_type: "text/html",
          entry_viewer_kind: "html",
          execution_modes: { static: "", interactive: "allow-scripts" },
          versions: []
        },
        execution_mode: mode,
        mode_source: "default" as const,
        revision: "feedface00112233",
        version_id: 90,
        root: "site",
        entry: "index.html",
        skipped: [],
        truncated: false,
        ...overrides
      } as unknown as Awaited<ReturnType<typeof openCodingHtmlPreview>>
    }

    function withHtmlPath(payload: ChatPayload): ChatPayload {
      return { ...payload, paths: { ...payload.paths, app_coding_html_preview_path: "/api/v1/app/chats/1/coding_html_preview" } }
    }

    beforeEach(() => {
      vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: ["index.html", "notes.txt"] })
      vi.mocked(fetchCodingFileContent).mockImplementation(async (_path, filePath) => ({
        binary: false,
        content: filePath === "index.html" ? "<script>alert(1)</script>" : "plain",
        path: filePath,
        preview_kind: filePath === "index.html" ? ("html" as const) : undefined,
        too_large: false
      }))
      vi.mocked(fetchChatPreviewPanelAccessToken).mockImplementation(async (_path, _version, mode) => ({
        token: `tok-${mode}`,
        url: "http://preview-panel-31-0123456789abcdef.lvh.me",
        expires_in: 3600,
        allow: ""
      }))
    })

    async function openHtmlFile() {
      fireEvent.click(await screen.findByRole("button", { name: "index.html" }))
      expect(await screen.findByTestId("coding-source-viewer")).toBeInTheDocument()
    }

    it("shows raw source first and never renders or fetches a preview until Preview is chosen", async () => {
      renderWorkspacePanel(withHtmlPath(makeCodingPayload()))
      await openHtmlFile()

      expect(screen.getByRole("button", { name: "Raw" })).toHaveAttribute("aria-pressed", "true")
      expect(screen.getByRole("button", { name: "Preview" })).toHaveAttribute("aria-pressed", "false")
      expect(document.querySelector("iframe")).toBeNull()
      expect(openCodingHtmlPreview).not.toHaveBeenCalled()
      expect(fetchChatPreviewPanelAccessToken).not.toHaveBeenCalled()
    })

    it("offers no Preview toggle when the chat has no preview endpoint", async () => {
      renderWorkspacePanel(makeCodingPayload())
      await openHtmlFile()

      expect(screen.queryByRole("button", { name: "Preview" })).not.toBeInTheDocument()
    })

    it("prompts in trusted chrome for ask mode and only previews after a choice, then locks that mode in as an override", async () => {
      vi.mocked(openCodingHtmlPreview).mockImplementation(async (_path, _file, _ref, mode) => {
        if (!mode) throw new ApiError("Choose", { status: 409, code: "preview_mode_required" })
        return snapshot(mode, { mode_source: "override" })
      })
      renderWorkspacePanel(withHtmlPath(makeCodingPayload()))
      await openHtmlFile()
      fireEvent.click(screen.getByRole("button", { name: "Preview" }))

      expect(await screen.findByTestId("repository-html-preview-ask")).toBeInTheDocument()
      expect(document.querySelector("iframe")).toBeNull()
      expect(fetchChatPreviewPanelAccessToken).not.toHaveBeenCalled()

      fireEvent.click(screen.getByRole("button", { name: "Static preview" }))

      const badge = await screen.findByTestId("repository-html-preview-mode-badge")
      expect(badge).toHaveTextContent("Static preview")
      expect(badge).toHaveTextContent("this preview only")
      expect(openCodingHtmlPreview).toHaveBeenCalledWith("/api/v1/app/chats/1/coding_html_preview", "index.html", null, "static")
      await waitFor(() => expect(document.querySelector("iframe")).not.toBeNull())
      const iframe = document.querySelector("iframe")!
      expect(iframe.getAttribute("sandbox")).toBe("")
      expect(iframe.getAttribute("src")).toContain("preview-panel-31-0123456789abcdef.lvh.me")
      expect(iframe.getAttribute("src")).toContain("mode=static")
      expect(fetchChatPreviewPanelAccessToken).toHaveBeenCalledWith(
        "/api/v1/app/preview_panels/31/token",
        90,
        "static",
        expect.stringMatching(/^[0-9a-f]{16}$/)
      )
    })

    it("uses the stored static default, never prompts, and never emits capability prompts", async () => {
      vi.mocked(openCodingHtmlPreview).mockResolvedValue(snapshot("static"))
      renderWorkspacePanel(withHtmlPath(makePlanningFilesPayload()))
      await openHtmlFile()
      fireEvent.click(screen.getByRole("button", { name: "Preview" }))

      const badge = await screen.findByTestId("repository-html-preview-mode-badge")
      expect(badge).toHaveTextContent("Static preview")
      expect(badge).toHaveTextContent("repository default")
      expect(screen.queryByTestId("repository-html-preview-ask")).not.toBeInTheDocument()
      await waitFor(() => expect(document.querySelector("iframe")).not.toBeNull())
      expect(document.querySelector("iframe")?.getAttribute("sandbox")).toBe("")
      expect(screen.queryByTestId("preview-capability-prompt")).not.toBeInTheDocument()
      expect(previewCapabilityApi.checkPreviewCapability).not.toHaveBeenCalled()
    })

    it("inherits an interactive default with a script-only sandbox that never allows same-origin", async () => {
      vi.mocked(openCodingHtmlPreview).mockResolvedValue(snapshot("interactive"))
      renderWorkspacePanel(withHtmlPath(makeCodingPayload()))
      await openHtmlFile()
      fireEvent.click(screen.getByRole("button", { name: "Preview" }))

      expect(await screen.findByTestId("repository-html-preview-mode-badge")).toHaveTextContent("Interactive preview")
      await waitFor(() => expect(document.querySelector("iframe")).not.toBeNull())
      const sandbox = document.querySelector("iframe")?.getAttribute("sandbox")
      expect(sandbox).toBe("allow-scripts")
      expect(sandbox).not.toContain("allow-same-origin")
      expect(fetchChatPreviewPanelAccessToken).toHaveBeenCalledWith("/api/v1/app/preview_panels/31/token", 90, "interactive", expect.any(String))
      // The mode badge is trusted chrome outside the frame.
      expect(document.querySelector("iframe")?.contains(screen.getByTestId("repository-html-preview-mode-badge"))).toBe(false)
    })

    it("applies a temporary override from trusted chrome without touching the default", async () => {
      vi.mocked(openCodingHtmlPreview).mockResolvedValue(snapshot("interactive"))
      renderWorkspacePanel(withHtmlPath(makeCodingPayload()))
      await openHtmlFile()
      fireEvent.click(screen.getByRole("button", { name: "Preview" }))
      await waitFor(() => expect(document.querySelector("iframe")?.getAttribute("sandbox")).toBe("allow-scripts"))

      vi.mocked(openCodingHtmlPreview).mockClear()
      fireEvent.click(screen.getByRole("button", { name: "Switch to static" }))

      await waitFor(() => expect(document.querySelector("iframe")?.getAttribute("sandbox")).toBe(""))
      const badge = screen.getByTestId("repository-html-preview-mode-badge")
      expect(badge).toHaveTextContent("Static preview")
      expect(badge).toHaveTextContent("this preview only")
      expect(fetchChatPreviewPanelAccessToken).toHaveBeenCalledWith("/api/v1/app/preview_panels/31/token", 90, "static", expect.any(String))
      expect(openCodingHtmlPreview).not.toHaveBeenCalled()
    })

    it("fails closed to static when the browser cannot broker navigation", async () => {
      const original = (window as unknown as { navigation?: unknown }).navigation
      delete (window as unknown as { navigation?: unknown }).navigation
      try {
        vi.mocked(openCodingHtmlPreview).mockResolvedValue(snapshot("interactive"))
        renderWorkspacePanel(withHtmlPath(makeCodingPayload()))
        await openHtmlFile()
        fireEvent.click(screen.getByRole("button", { name: "Preview" }))

        expect(await screen.findByTestId("repository-html-preview-mode-badge")).toHaveTextContent("Static preview")
        expect(fetchChatPreviewPanelAccessToken).toHaveBeenCalledWith("/api/v1/app/preview_panels/31/token", 90, "static", expect.any(String))
        expect(screen.getByRole("button", { name: "Switch to interactive" })).toBeDisabled()
      } finally {
        Object.defineProperty(window, "navigation", { value: original, configurable: true })
      }
    })

    it("binds the preview to the selected commit and resets to Raw when the ref moves", async () => {
      vi.mocked(fetchCodingCommits).mockResolvedValue({
        commits: [
          { sha, date: "2026-07-30 12:00:00 +0000", message: "First" },
          { sha: otherSha, date: "2026-07-31 12:00:00 +0000", message: "Second" }
        ]
      })
      vi.mocked(openCodingHtmlPreview).mockImplementation(async (_path, _file, ref) => snapshot("static", { revision: ref ?? "live-1" }))
      renderWorkspacePanel(withHtmlPath(makeCodingPayload()))
      await screen.findByRole("option", { name: /First/ })
      fireEvent.change(screen.getByLabelText("Commit"), { target: { value: sha } })
      await waitFor(() => expect(fetchCodingFileTree).toHaveBeenCalledWith("/api/v1/app/chats/1/coding_files", sha))
      await openHtmlFile()
      fireEvent.click(screen.getByRole("button", { name: "Preview" }))

      await waitFor(() => expect(openCodingHtmlPreview).toHaveBeenCalledWith("/api/v1/app/chats/1/coding_html_preview", "index.html", sha, null))
      expect(await screen.findByText(sha.slice(0, 12))).toBeInTheDocument()

      fireEvent.change(screen.getByLabelText("Commit"), { target: { value: otherSha } })

      // A moved ref never keeps the old session or its Preview selection.
      await waitFor(() => expect(document.querySelector("iframe")).toBeNull())
      fireEvent.click(await screen.findByRole("button", { name: "index.html" }))
      expect(await screen.findByTestId("coding-source-viewer")).toBeInTheDocument()
      expect(screen.getByRole("button", { name: "Raw" })).toHaveAttribute("aria-pressed", "true")
      fireEvent.click(screen.getByRole("button", { name: "Preview" }))
      await waitFor(() => expect(openCodingHtmlPreview).toHaveBeenCalledWith("/api/v1/app/chats/1/coding_html_preview", "index.html", otherSha, null))
      expect(await screen.findByText(otherSha.slice(0, 12))).toBeInTheDocument()
    })

    it("re-snapshots from the Reload control and requests a fresh session when the revision changed", async () => {
      vi.mocked(openCodingHtmlPreview)
        .mockResolvedValueOnce(snapshot("static", { revision: "live-aaaa", version_id: 90 }))
        .mockResolvedValue(snapshot("static", { revision: "live-bbbb", version_id: 91 }))
      renderWorkspacePanel(withHtmlPath(makeCodingPayload()))
      await openHtmlFile()
      fireEvent.click(screen.getByRole("button", { name: "Preview" }))
      await screen.findByText("live-aaaa")

      fireEvent.click(screen.getByRole("button", { name: "Reload" }))

      await screen.findByText("live-bbbb")
      await waitFor(() =>
        expect(fetchChatPreviewPanelAccessToken).toHaveBeenCalledWith("/api/v1/app/preview_panels/31/token", 91, "static", expect.any(String))
      )
    })

    it("tells the user when the checkout relay is unavailable, and about oversized or forbidden files", async () => {
      vi.mocked(openCodingHtmlPreview).mockRejectedValue(new ApiError("down", { status: 503, code: "relay_unavailable" }))
      renderWorkspacePanel(withHtmlPath(makeCodingPayload()))
      await openHtmlFile()
      fireEvent.click(screen.getByRole("button", { name: "Preview" }))

      expect(await screen.findByText(/repository checkout is reconnecting/i)).toBeInTheDocument()
      expect(document.querySelector("iframe")).toBeNull()
    })

    it.each([
      [413, "too large to preview"],
      [403, "not available for preview"],
      [500, "could not be previewed"]
    ])("maps a %i snapshot failure to a specific message", async (status, text) => {
      vi.mocked(openCodingHtmlPreview).mockRejectedValue(new ApiError("nope", { status, code: "failed" }))
      renderWorkspacePanel(withHtmlPath(makeCodingPayload()))
      await openHtmlFile()
      fireEvent.click(screen.getByRole("button", { name: "Preview" }))

      expect(await screen.findByText(new RegExp(text, "i"))).toBeInTheDocument()
    })

    it("reports assets that were left out of the bundle", async () => {
      vi.mocked(openCodingHtmlPreview).mockResolvedValue(snapshot("static", { skipped: [{ path: "big.js", reason: "too_large" }], truncated: false }))
      renderWorkspacePanel(withHtmlPath(makeCodingPayload()))
      await openHtmlFile()
      fireEvent.click(screen.getByRole("button", { name: "Preview" }))

      expect(await screen.findByTestId("repository-html-preview-skipped")).toHaveTextContent("1 file was left out")
    })

    it("returns to Raw from Preview and for other files", async () => {
      vi.mocked(openCodingHtmlPreview).mockResolvedValue(snapshot("static"))
      renderWorkspacePanel(withHtmlPath(makeCodingPayload()))
      await openHtmlFile()
      fireEvent.click(screen.getByRole("button", { name: "Preview" }))
      await screen.findByTestId("repository-html-preview")

      fireEvent.click(screen.getByRole("button", { name: "Raw" }))
      expect(await screen.findByTestId("coding-source-viewer")).toBeInTheDocument()
      expect(document.querySelector("iframe")).toBeNull()

      fireEvent.click(screen.getByRole("button", { name: "Preview" }))
      await screen.findByTestId("repository-html-preview")
      fireEvent.click(screen.getByRole("button", { name: "notes.txt" }))
      expect(await screen.findByTestId("coding-source-viewer")).toBeInTheDocument()
      expect(screen.queryByRole("button", { name: "Preview" })).not.toBeInTheDocument()
    })

    it("keeps the file tree beside the preview on desktop", async () => {
      const restoreViewport = mockViewportMatches(true)
      try {
        vi.mocked(openCodingHtmlPreview).mockResolvedValue(snapshot("static"))
        renderWorkspacePanel(withHtmlPath(makeCodingPayload()))
        await openHtmlFile()
        fireEvent.click(screen.getByRole("button", { name: "Preview" }))
        await screen.findByTestId("repository-html-preview")

        expect(screen.getByRole("button", { name: "notes.txt" })).toBeInTheDocument()
        expect(screen.getByRole("separator", { name: "Resize file tree" })).toBeInTheDocument()
      } finally {
        restoreViewport()
      }
    })

    it("gives the whole width to the preview below the lg breakpoint and brings the tree back on Raw", async () => {
      const restoreViewport = mockViewportMatches(false)
      try {
        vi.mocked(openCodingHtmlPreview).mockResolvedValue(snapshot("static"))
        renderWorkspacePanel(withHtmlPath(makeCodingPayload()))
        await openHtmlFile()
        fireEvent.click(screen.getByRole("button", { name: "Preview" }))
        await screen.findByTestId("repository-html-preview")

        expect(screen.queryByRole("button", { name: "notes.txt" })).not.toBeInTheDocument()
        expect(screen.queryByRole("separator", { name: "Resize file tree" })).not.toBeInTheDocument()
        expect(screen.getByTestId("repository-html-preview").className).toContain("flex-col")

        fireEvent.click(screen.getByRole("button", { name: "Raw" }))
        expect(await screen.findByRole("button", { name: "notes.txt" })).toBeInTheDocument()
      } finally {
        restoreViewport()
      }
    })
  })

  it("does not infer Markdown rendering from an untrusted extension", async () => {
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: ["hostile.md"] })
    vi.mocked(fetchCodingFileContent).mockResolvedValue({ binary: true, content: null, path: "hostile.md", too_large: false })

    renderWorkspacePanel(makeCodingPayload())
    fireEvent.click(await screen.findByRole("button", { name: "hostile.md" }))

    expect(await screen.findByText("Binary file — cannot display.")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Rendered" })).not.toBeInTheDocument()
  })

  it("opens file-scoped find from Cmd-F and navigates highlighted matches", async () => {
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: ["app/example.ts"] })
    vi.mocked(fetchCodingFileContent).mockResolvedValue({
      binary: false,
      content: "needle first\nconst answer = 42\nneedle second\n",
      path: "app/example.ts",
      too_large: false
    })

    const contextFindOpenerRef = { current: null as (() => boolean) | null }
    const { container } = renderWorkspacePanel(makeCodingPayload(), { contextFindOpenerRef })
    fireEvent.click(await screen.findByRole("button", { name: /app/ }))
    fireEvent.click(await screen.findByRole("button", { name: "example.ts" }))
    expect(await screen.findByTestId("coding-source-viewer")).toBeInTheDocument()

    act(() => {
      expect(contextFindOpenerRef.current?.()).toBe(true)
    })
    const findInput = screen.getByRole("searchbox", { name: "Find" })
    fireEvent.change(findInput, { target: { value: "needle" } })

    expect(screen.getByText("1/2")).toBeInTheDocument()
    expect(container.querySelectorAll("[data-source-search-match='true'], [data-source-search-match='active']")).toHaveLength(2)
    expect(container.querySelector("[data-source-line='1'] [data-source-search-match='active']")).toHaveTextContent("needle")

    fireEvent.click(screen.getByRole("button", { name: "Next match" }))

    expect(screen.getByText("2/2")).toBeInTheDocument()
    expect(container.querySelector("[data-source-line='3'] [data-source-search-match='active']")).toHaveTextContent("needle")

    fireEvent.change(findInput, { target: { value: "const" } })
    expect(screen.getByText("1/1")).toBeInTheDocument()
    await waitFor(() => {
      const keywordMatch = container.querySelector("[data-source-line='2'] [data-source-search-match='active']")
      expect(keywordMatch?.closest("span")?.style.color).toBe("var(--shiki-token-keyword)")
    })
  })

  it("renders the file tree divider with an accessible label in coding and planning Files panels", async () => {
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: ["README.md"] })

    const { unmount } = renderWorkspacePanel(makeCodingPayload())

    expect(await screen.findByRole("separator", { name: "Resize file tree" })).toBeInTheDocument()

    unmount()
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: null, files: ["README.md"] })
    renderWorkspacePanel(makePlanningFilesPayload())

    expect(await screen.findByRole("separator", { name: "Resize file tree" })).toBeInTheDocument()
  })

  it("resizes the file tree when dragging the divider", async () => {
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: ["README.md"] })

    renderWorkspacePanel(makeCodingPayload())

    const fileButton = await screen.findByRole("button", { name: "README.md" })
    const treePane = fileButton.parentElement as HTMLElement
    const divider = screen.getByRole("separator", { name: "Resize file tree" })

    expect(treePane).toHaveStyle({ width: "192px" })

    fireEvent.mouseDown(divider, { clientX: 192 })
    fireEvent.mouseMove(window, { clientX: 252 })
    fireEvent.mouseUp(window)

    expect(treePane).toHaveStyle({ width: "252px" })
    expect(divider).toHaveAttribute("aria-valuenow", "252")
  })

  it("allows a later click after a drag ends away from the divider", async () => {
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: ["README.md"] })

    renderWorkspacePanel(makeCodingPayload())

    expect(await screen.findByRole("button", { name: "README.md" })).toBeInTheDocument()
    const divider = screen.getByRole("separator", { name: "Resize file tree" })

    vi.useFakeTimers()
    try {
      fireEvent.mouseDown(divider, { clientX: 192 })
      fireEvent.mouseMove(window, { clientX: 252 })
      fireEvent.mouseUp(window)
      act(() => vi.advanceTimersByTime(0))
    } finally {
      vi.useRealTimers()
    }

    fireEvent.click(divider)

    expect(screen.queryByRole("button", { name: "README.md" })).not.toBeInTheDocument()
  })

  it("snaps the file tree closed when dragged below the close threshold", async () => {
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: ["README.md"] })

    renderWorkspacePanel(makeCodingPayload())

    const divider = await screen.findByRole("separator", { name: "Resize file tree" })

    fireEvent.mouseDown(divider, { clientX: 192 })
    fireEvent.mouseMove(window, { clientX: 80 })
    fireEvent.mouseUp(window)

    expect(screen.queryByRole("button", { name: "README.md" })).not.toBeInTheDocument()
    expect(divider).toHaveAttribute("aria-valuenow", "0")
  })

  it("keeps a snapped tree closed until the same drag crosses the reopen threshold", async () => {
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: ["README.md"] })

    renderWorkspacePanel(makeCodingPayload())

    const divider = await screen.findByRole("separator", { name: "Resize file tree" })

    fireEvent.mouseDown(divider, { clientX: 192 })
    fireEvent.mouseMove(window, { clientX: 80 })
    expect(screen.queryByRole("button", { name: "README.md" })).not.toBeInTheDocument()

    fireEvent.mouseMove(window, { clientX: 110 })
    expect(screen.queryByRole("button", { name: "README.md" })).not.toBeInTheDocument()

    fireEvent.mouseMove(window, { clientX: 140 })
    fireEvent.mouseUp(window)

    expect(await screen.findByRole("button", { name: "README.md" })).toBeInTheDocument()
    expect(divider).toHaveAttribute("aria-valuenow", "144")
  })

  it("reopens the file tree to a useful width when clicking the closed divider", async () => {
    window.localStorage.setItem(CHAT_FILES_TREE_COLLAPSED_KEY, "true")
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: ["README.md"] })

    renderWorkspacePanel(makeCodingPayload())

    const divider = await screen.findByRole("separator", { name: "Resize file tree" })
    expect(screen.queryByRole("button", { name: "README.md" })).not.toBeInTheDocument()

    fireEvent.click(divider)

    expect(await screen.findByRole("button", { name: "README.md" })).toBeInTheDocument()
    expect(divider).toHaveAttribute("aria-valuenow", "192")
  })

  it("closes the file tree when clicking the open divider", async () => {
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: ["README.md"] })

    renderWorkspacePanel(makeCodingPayload())

    expect(await screen.findByRole("button", { name: "README.md" })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("separator", { name: "Resize file tree" }))

    expect(screen.queryByRole("button", { name: "README.md" })).not.toBeInTheDocument()
  })

  it("renders a read-only Files panel for planning-mode chats with an attached repository, without a Diff tab or commit selector", async () => {
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: null, files: ["README.md"] })
    vi.mocked(fetchCodingFileContent).mockResolvedValue({
      binary: false,
      content: "# Widgets\n",
      path: "README.md",
      too_large: false
    })

    renderWorkspacePanel(makePlanningFilesPayload())
    fireEvent.click(await screen.findByRole("button", { name: "README.md" }))

    await waitFor(() => expect(fetchCodingFileContent).toHaveBeenCalledWith("/api/v1/app/chats/1/coding_file", "README.md", null))
    expect(screen.queryByRole("button", { name: "Diff" })).not.toBeInTheDocument()
    expect(screen.queryByLabelText("Commit")).not.toBeInTheDocument()
    expect(fetchCodingCommits).not.toHaveBeenCalled()
    expect(fetchCodingDiff).not.toHaveBeenCalled()
  })

  it("still renders the Diff tab and commit selector for coding-mode chats", async () => {
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: [] })

    renderWorkspacePanel(makeCodingPayload())

    expect(await screen.findByRole("button", { name: "Diff" })).toBeInTheDocument()
    expect(screen.getByLabelText("Commit")).toBeInTheDocument()
  })

  it("shows a file list and renders only the selected file diff", async () => {
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: [] })
    vi.mocked(fetchCodingDiff).mockResolvedValue({
      checkout_branch: "syrus/chat-1",
      mode: "cumulative",
      diff: [
        "diff --git a/app/a.ts b/app/a.ts",
        "index 1111111..2222222 100644",
        "--- a/app/a.ts",
        "+++ b/app/a.ts",
        "@@ -1 +1 @@",
        "-export const a = 1",
        "+export const a = 2",
        "diff --git a/app/b.ts b/app/b.ts",
        "new file mode 100644",
        "index 0000000..3333333",
        "--- /dev/null",
        "+++ b/app/b.ts",
        "@@ -0,0 +1 @@",
        "+export const b = 2"
      ].join("\n")
    })

    renderWorkspacePanel(makeCodingPayload())
    fireEvent.click(screen.getByRole("button", { name: "Diff" }))

    expect(await screen.findByRole("button", { name: /app\/a\.ts/ })).toBeInTheDocument()
    const secondFile = screen.getByRole("button", { name: /app\/b\.ts/ })
    expect(secondFile).toHaveTextContent("A")

    fireEvent.click(secondFile)

    expect(await screen.findByTestId("coding-diff-viewer")).toBeInTheDocument()
    // Word highlighting wraps each token in its own <span>, so a multi-token
    // line's text is spread across siblings; match on the code cell's full
    // textContent instead of getByText's direct-text-node-only default.
    const codeCellText = (text: string) => screen.queryByText((_, element) => Boolean(element && element.tagName === "TD" && element.textContent === text))
    expect(codeCellText("export const b = 2")).toBeInTheDocument()
    expect(codeCellText("export const a = 2")).not.toBeInTheDocument()
  })

  function mockTwoFileDiff() {
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: [] })
    vi.mocked(fetchCodingDiff).mockResolvedValue({
      checkout_branch: "syrus/chat-1",
      mode: "cumulative",
      diff: [
        "diff --git a/app/a.ts b/app/a.ts",
        "index 1111111..2222222 100644",
        "--- a/app/a.ts",
        "+++ b/app/a.ts",
        "@@ -1 +1 @@",
        "-export const a = 1",
        "+export const a = 2",
        "diff --git a/app/b.ts b/app/b.ts",
        "new file mode 100644",
        "index 0000000..3333333",
        "--- /dev/null",
        "+++ b/app/b.ts",
        "@@ -0,0 +1 @@",
        "+export const b = 2"
      ].join("\n")
    })
  }

  it("renders the Diff file list divider with an accessible label", async () => {
    mockTwoFileDiff()

    renderWorkspacePanel(makeCodingPayload())
    fireEvent.click(screen.getByRole("button", { name: "Diff" }))

    expect(await screen.findByRole("separator", { name: "Resize diff file list" })).toBeInTheDocument()
  })

  it("keeps the selected-file diff header above clipped line-number gutters", async () => {
    mockTwoFileDiff()

    renderWorkspacePanel(makeCodingPayload())
    fireEvent.click(screen.getByRole("button", { name: "Diff" }))
    fireEvent.click(await screen.findByRole("button", { name: /app\/a\.ts/ }))

    expect(await screen.findByTestId("coding-diff-viewer")).toBeInTheDocument()

    expect(screen.getByTestId("coding-diff-content")).toHaveClass("relative", "isolate", "overflow-x-hidden", "overflow-y-auto")
    expect(screen.getByTestId("coding-diff-selected-file-header")).toHaveClass("sticky", "top-0", "z-20", "bg-gray-50", "dark:bg-gray-950")
    expect(screen.getByTestId("coding-diff-table-body")).toHaveClass("relative", "z-0", "overflow-hidden")
    expect(screen.getByTestId("coding-diff-viewer-scroll")).toHaveClass("overflow-x-scroll")
  })

  it("resizes the Diff file list when dragging the divider", async () => {
    mockTwoFileDiff()

    renderWorkspacePanel(makeCodingPayload())
    fireEvent.click(screen.getByRole("button", { name: "Diff" }))

    const fileButton = await screen.findByRole("button", { name: /app\/a\.ts/ })
    const filesPane = fileButton.parentElement as HTMLElement
    const divider = screen.getByRole("separator", { name: "Resize diff file list" })

    expect(filesPane).toHaveStyle({ width: "192px" })

    fireEvent.mouseDown(divider, { clientX: 192 })
    fireEvent.mouseMove(window, { clientX: 252 })
    fireEvent.mouseUp(window)

    expect(filesPane).toHaveStyle({ width: "252px" })
    expect(divider).toHaveAttribute("aria-valuenow", "252")
  })

  it("allows a later click after a drag ends away from the Diff divider", async () => {
    mockTwoFileDiff()

    renderWorkspacePanel(makeCodingPayload())
    fireEvent.click(screen.getByRole("button", { name: "Diff" }))

    expect(await screen.findByRole("button", { name: /app\/a\.ts/ })).toBeInTheDocument()
    const divider = screen.getByRole("separator", { name: "Resize diff file list" })

    vi.useFakeTimers()
    try {
      fireEvent.mouseDown(divider, { clientX: 192 })
      fireEvent.mouseMove(window, { clientX: 252 })
      fireEvent.mouseUp(window)
      act(() => vi.advanceTimersByTime(0))
    } finally {
      vi.useRealTimers()
    }

    fireEvent.click(divider)

    expect(screen.queryByRole("button", { name: /app\/a\.ts/ })).not.toBeInTheDocument()
  })

  it("snaps the Diff file list closed when dragged below the close threshold", async () => {
    mockTwoFileDiff()

    renderWorkspacePanel(makeCodingPayload())
    fireEvent.click(screen.getByRole("button", { name: "Diff" }))

    const divider = await screen.findByRole("separator", { name: "Resize diff file list" })

    fireEvent.mouseDown(divider, { clientX: 192 })
    fireEvent.mouseMove(window, { clientX: 80 })
    fireEvent.mouseUp(window)

    expect(screen.queryByRole("button", { name: /app\/a\.ts/ })).not.toBeInTheDocument()
    expect(divider).toHaveAttribute("aria-valuenow", "0")
  })

  it("keeps a snapped Diff file list closed until the same drag crosses the reopen threshold", async () => {
    mockTwoFileDiff()

    renderWorkspacePanel(makeCodingPayload())
    fireEvent.click(screen.getByRole("button", { name: "Diff" }))

    const divider = await screen.findByRole("separator", { name: "Resize diff file list" })

    fireEvent.mouseDown(divider, { clientX: 192 })
    fireEvent.mouseMove(window, { clientX: 80 })
    expect(screen.queryByRole("button", { name: /app\/a\.ts/ })).not.toBeInTheDocument()

    fireEvent.mouseMove(window, { clientX: 110 })
    expect(screen.queryByRole("button", { name: /app\/a\.ts/ })).not.toBeInTheDocument()

    fireEvent.mouseMove(window, { clientX: 140 })
    fireEvent.mouseUp(window)

    expect(await screen.findByRole("button", { name: /app\/a\.ts/ })).toBeInTheDocument()
    expect(divider).toHaveAttribute("aria-valuenow", "144")
  })

  it("reopens the Diff file list to a useful width when clicking the closed divider", async () => {
    window.localStorage.setItem(CHAT_DIFF_FILES_COLLAPSED_KEY, "true")
    mockTwoFileDiff()

    renderWorkspacePanel(makeCodingPayload())
    fireEvent.click(screen.getByRole("button", { name: "Diff" }))

    const divider = await screen.findByRole("separator", { name: "Resize diff file list" })
    expect(screen.queryByRole("button", { name: /app\/a\.ts/ })).not.toBeInTheDocument()

    fireEvent.click(divider)

    expect(await screen.findByRole("button", { name: /app\/a\.ts/ })).toBeInTheDocument()
    expect(divider).toHaveAttribute("aria-valuenow", "192")
  })

  it("closes the Diff file list when clicking the open divider", async () => {
    mockTwoFileDiff()

    renderWorkspacePanel(makeCodingPayload())
    fireEvent.click(screen.getByRole("button", { name: "Diff" }))

    expect(await screen.findByRole("button", { name: /app\/a\.ts/ })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("separator", { name: "Resize diff file list" }))

    expect(screen.queryByRole("button", { name: /app\/a\.ts/ })).not.toBeInTheDocument()
  })

  it("resizes the Diff file list with the keyboard and can collapse it at the lower bound", async () => {
    mockTwoFileDiff()

    renderWorkspacePanel(makeCodingPayload())
    fireEvent.click(screen.getByRole("button", { name: "Diff" }))

    const fileButton = await screen.findByRole("button", { name: /app\/a\.ts/ })
    const filesPane = fileButton.parentElement as HTMLElement
    const divider = screen.getByRole("separator", { name: "Resize diff file list" })
    divider.focus()

    fireEvent.keyDown(divider, { key: "ArrowRight" })
    expect(filesPane).toHaveStyle({ width: "208px" })

    for (let i = 0; i < 5; i += 1) fireEvent.keyDown(divider, { key: "ArrowLeft" })
    expect(screen.queryByRole("button", { name: /app\/a\.ts/ })).not.toBeInTheDocument()
    expect(divider).toHaveAttribute("aria-valuenow", "0")

    fireEvent.keyDown(divider, { key: "Enter" })
    expect(await screen.findByRole("button", { name: /app\/a\.ts/ })).toBeInTheDocument()
  })

  it("keeps the Files tree and Diff file list widths independently persisted", async () => {
    window.localStorage.setItem(CHAT_FILES_TREE_WIDTH_KEY, "300")
    window.localStorage.setItem(CHAT_DIFF_FILES_WIDTH_KEY, "220")
    mockTwoFileDiff()

    renderWorkspacePanel(makeCodingPayload())

    const filesTreeDivider = await screen.findByRole("separator", { name: "Resize file tree" })
    expect(filesTreeDivider).toHaveAttribute("aria-valuenow", "300")

    fireEvent.click(screen.getByRole("button", { name: "Diff" }))

    const diffDivider = await screen.findByRole("separator", { name: "Resize diff file list" })
    expect(diffDivider).toHaveAttribute("aria-valuenow", "220")
  })

  function mockViewportMatches(matches: boolean) {
    const original = window.matchMedia
    Object.defineProperty(window, "matchMedia", {
      configurable: true,
      writable: true,
      value: vi.fn((query: string) => ({
        matches,
        media: query,
        onchange: null,
        addEventListener: vi.fn(),
        removeEventListener: vi.fn(),
        addListener: vi.fn(),
        removeListener: vi.fn(),
        dispatchEvent: vi.fn()
      }))
    })
    return () => {
      Object.defineProperty(window, "matchMedia", { configurable: true, writable: true, value: original })
    }
  }

  it("stacks the Diff file list above the diff content below the lg breakpoint, without the drag splitter", async () => {
    mockTwoFileDiff()
    const restoreViewport = mockViewportMatches(false)

    try {
      renderWorkspacePanel(makeCodingPayload())
      fireEvent.click(screen.getByRole("button", { name: "Diff" }))

      expect(await screen.findByRole("button", { name: /app\/a\.ts/ })).toBeInTheDocument()
      expect(screen.queryByRole("separator", { name: "Resize diff file list" })).not.toBeInTheDocument()
    } finally {
      restoreViewport()
    }
  })

  it("renders a commit selector and passes ref to file and diff fetches", async () => {
    const sha = "abc1234abc1234abc1234abc1234abc1234abc12"
    vi.mocked(fetchCodingCommits).mockResolvedValue({
      commits: [{ sha, date: "2026-07-30 12:00:00 +0000", message: "Add commit browser" }]
    })
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: ["README.md"] })
    vi.mocked(fetchCodingFileContent).mockResolvedValue({
      binary: false,
      content: "# Old\n",
      path: "README.md",
      too_large: false
    })
    vi.mocked(fetchCodingDiff).mockResolvedValue({
      checkout_branch: "syrus/chat-1",
      mode: "cumulative",
      diff: "diff --git a/README.md b/README.md\n@@ -1 +1 @@\n-# Old\n+# New\n"
    })

    renderWorkspacePanel(makeCodingPayload())

    await screen.findByRole("option", { name: /Add commit browser/ })
    fireEvent.change(screen.getByLabelText("Commit"), { target: { value: sha } })

    await waitFor(() => {
      expect(fetchCodingFileTree).toHaveBeenCalledWith("/api/v1/app/chats/1/coding_files", sha)
    })

    fireEvent.click(await screen.findByRole("button", { name: "README.md" }))

    await waitFor(() => {
      expect(fetchCodingFileContent).toHaveBeenCalledWith("/api/v1/app/chats/1/coding_file", "README.md", sha)
    })

    fireEvent.click(screen.getByRole("button", { name: "Diff" }))

    await waitFor(() => {
      expect(fetchCodingDiff).toHaveBeenCalledWith("/api/v1/app/chats/1/coding_diff", "cumulative", sha)
    })
  })

  it("deselects the files panel when the coding checkout disappears and no repository remains attached", async () => {
    vi.mocked(fetchCodingFileTree).mockResolvedValue({ checkout_branch: "syrus/chat-1", files: [] })
    const onSelectTab = vi.fn()
    const { rerender } = renderWorkspacePanel(makeCodingPayload(), { onSelectTab })

    // Losing the coding checkout no longer hides the tab on its own -- a
    // planning-mode chat with a repository still attached keeps a read-only
    // Files tab (see readOnlyFilesTabVisible). Only losing the repository
    // attachment too removes the tab.
    const withoutCheckout = makePayload({ mode: "planning", coding_checkout_branch: null, repository: null })
    rerender(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter>
          <ChatWorkspacePanel
            activeTab="files"
            onSelectTab={onSelectTab}
            payload={withoutCheckout}
            queryKey={["chats", "1", ""] as const}
            onBookmarkSelect={() => {}}
            onNotice={() => {}}
          />
        </MemoryRouter>
      </QueryClientProvider>
    )

    // No other tab is available for this bare payload (no media/pins/jobs and
    // no plugin-registered tabs), so there's nothing left to fall back to.
    await waitFor(() => expect(onSelectTab).toHaveBeenCalledWith(null))
  })
})

describe("MediaGallery busy states", () => {
  beforeEach(() => {
    vi.mocked(fetchWhiteboardSnapshots).mockResolvedValue({ whiteboard_snapshots: [] })
    vi.mocked(fetchChatMedia).mockResolvedValue({ snapshots: [], chat_images: [], typed_artifacts: [], whiteboard_has_unsaved_content: false })
  })

  it("does not show the canvas/drawing warning when agent_busy is true", () => {
    const payload = { ...makePayload(), agent_busy: true }
    renderWorkspacePanel(payload, { activeTab: "media" })

    expect(screen.queryByText(/canvas is busy/i)).not.toBeInTheDocument()
    expect(screen.queryByText(/wait for drawing to finish/i)).not.toBeInTheDocument()
  })

  it("shows a neutral chat-busy warning (not a canvas warning) when agent_busy is true", () => {
    const payload = { ...makePayload(), agent_busy: true }
    renderWorkspacePanel(payload, { activeTab: "media" })

    expect(screen.getByText(/chat is busy/i)).toBeInTheDocument()
    expect(screen.queryByText(/canvas is busy/i)).not.toBeInTheDocument()
  })

  it("shows no busy warning when agent_busy is false", () => {
    const payload = { ...makePayload(), agent_busy: false }
    renderWorkspacePanel(payload, { activeTab: "media" })

    expect(screen.queryByText(/chat is busy/i)).not.toBeInTheDocument()
    expect(screen.queryByText(/canvas is busy/i)).not.toBeInTheDocument()
  })

  it("shows the empty state when nothing has been shared", async () => {
    renderWorkspacePanel(makePayload(), { activeTab: "media" })

    expect(await screen.findByText("No media shared yet.")).toBeInTheDocument()
  })
})

describe("MediaGallery artifacts", () => {
  beforeEach(() => {
    vi.mocked(fetchWhiteboardSnapshots).mockResolvedValue({ whiteboard_snapshots: [] })
  })

  it("lists a submitted rails_schema_erd artifact and renders it via TypedArtifactPanel when viewed", async () => {
    vi.mocked(fetchChatMediaArtifact).mockResolvedValue({
      typed_artifact: {
        type: "rails_schema_erd",
        title: "Schema ERD",
        created_at: "2026-08-06T10:00:00Z",
        renderer_type: "erd_diagram",
        payload: {
          tables: [
            {
              name: "users",
              columns: [
                { name: "id", type: "bigint" },
                { name: "email", type: "string" }
              ]
            }
          ]
        }
      }
    })
    vi.mocked(fetchChatMedia).mockResolvedValue({
      snapshots: [],
      chat_images: [],
      typed_artifacts: [
        {
          type: "rails_schema_erd",
          title: "Schema ERD",
          created_at: "2026-08-06T10:00:00Z",
          renderer_type: "erd_diagram"
        }
      ],
      whiteboard_has_unsaved_content: false
    })

    renderWorkspacePanel(makePayload(), { activeTab: "media" })

    expect(await screen.findByText("Schema ERD")).toBeInTheDocument()
    expect(screen.getByText("rails_schema_erd")).toBeInTheDocument()
    expect(screen.queryByText("users")).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "View" }))

    expect(await screen.findByText("users")).toBeInTheDocument()
    expect(screen.getByText("email")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Hide" }))

    expect(screen.queryByText("users")).not.toBeInTheDocument()
  })

  it("renders a submitted visual_review_screenshot artifact as an image via TypedArtifactPanel", async () => {
    vi.mocked(fetchChatMediaArtifact).mockResolvedValue({
      typed_artifact: {
        type: "visual_review_screenshot",
        title: "Homepage after fix",
        created_at: "2026-08-06T10:00:00Z",
        renderer_type: "image_diff",
        payload: {
          image_url: "/api/v1/app/workflows/1/visual_artifact?type=visual_review_screenshot",
          content_type: "image/png",
          byte_size: 48213
        }
      }
    })
    vi.mocked(fetchChatMedia).mockResolvedValue({
      snapshots: [],
      chat_images: [],
      typed_artifacts: [
        {
          type: "visual_review_screenshot",
          title: "Homepage after fix",
          created_at: "2026-08-06T10:00:00Z",
          renderer_type: "image_diff"
        }
      ],
      whiteboard_has_unsaved_content: false
    })

    renderWorkspacePanel(makePayload(), { activeTab: "media" })

    expect(await screen.findByText("Homepage after fix")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "View" }))

    const image = await screen.findByRole("img", { name: "Homepage after fix" })
    expect(image).toHaveAttribute("src", "/api/v1/app/workflows/1/visual_artifact?type=visual_review_screenshot")
  })

  it("does not show the media-empty placeholder when only artifacts are present", async () => {
    vi.mocked(fetchChatMedia).mockResolvedValue({
      snapshots: [],
      chat_images: [],
      typed_artifacts: [
        { type: "rails_schema_erd", title: "Schema ERD", created_at: "2026-08-06T10:00:00Z", renderer_type: "erd_diagram", payload: { tables: [] } }
      ],
      whiteboard_has_unsaved_content: false
    })

    renderWorkspacePanel(makePayload(), { activeTab: "media" })

    expect(await screen.findByText("Schema ERD")).toBeInTheDocument()
    expect(screen.queryByText(/no media shared yet/i)).not.toBeInTheDocument()
  })
})

describe("MediaGallery images", () => {
  function serveImage(url: string) {
    vi.spyOn(window, "fetch").mockImplementation(async (input) =>
      String(input) === url ? new Response(new Uint8Array([1, 2, 3])) : new Response(null, { status: 404 })
    )
    vi.mocked(uploadChatAttachment).mockImplementation(async (_chatId, file) => ({
      id: 91,
      name: file.name,
      mime_type: file.type,
      size: file.size,
      url: "/uploads/91"
    }))
  }

  function expectAttached(name: string) {
    expect(getDraftAttachments("1")).toMatchObject([{ id: 91, name, mimeType: "image/png", url: "/uploads/91" }])
  }

  beforeEach(() => {
    clearDraftAttachments("1")
    vi.mocked(fetchWhiteboardSnapshots).mockResolvedValue({ whiteboard_snapshots: [] })
  })

  it("renders images from the full chat_images history instead of the currently loaded message window, with download and lightbox preview", async () => {
    // The payload's own `messages` array is the paginated window shown in
    // the transcript; chat_images comes from GET /media, which is scoped to
    // the chat's full history. An old image outside the loaded window (no
    // corresponding entry in `messages` here) must still render.
    vi.mocked(fetchChatMedia).mockResolvedValue({
      snapshots: [],
      chat_images: [
        {
          id: 1,
          title: "old.png",
          filename: "old.png",
          content_type: "image/png",
          file_path: "/api/v1/app/chats/1/media/chat_images/1/file",
          image_url: "/api/v1/app/repository_documents/1/file"
        }
      ],
      typed_artifacts: [],
      whiteboard_has_unsaved_content: false
    })

    renderWorkspacePanel(makePayload(), { activeTab: "media" })

    const thumbnail = await screen.findByRole("button", { name: "Open old.png" })
    expect(within(thumbnail).getByAltText("old.png")).toHaveAttribute("src", "/api/v1/app/repository_documents/1/file")

    const download = screen.getByRole("link", { name: "Download old.png" })
    expect(download).toHaveAttribute("href", "/api/v1/app/repository_documents/1/file")
    expect(download).toHaveAttribute("download", "old.png")

    fireEvent.click(thumbnail)

    expect(screen.getByRole("dialog", { name: "old.png" })).toBeInTheDocument()
  })

  it("attaches the media-library image to the target chat's draft and shows a notice when the gallery's attach action is clicked", async () => {
    vi.mocked(fetchChatMedia).mockResolvedValue({
      snapshots: [],
      chat_images: [
        {
          id: 1,
          title: "old.png",
          filename: "old.png",
          content_type: "image/png",
          file_path: "/api/v1/app/chats/1/media/chat_images/1/file",
          image_url: "/api/v1/app/repository_documents/1/file"
        }
      ],
      typed_artifacts: [],
      whiteboard_has_unsaved_content: false
    })
    serveImage("/api/v1/app/repository_documents/1/file")
    const onNotice = vi.fn()

    renderWorkspacePanel(makePayload(), { activeTab: "media", onNotice })

    fireEvent.click(await screen.findByRole("button", { name: "Attach old.png to message" }))

    await waitFor(() => expect(onNotice).toHaveBeenCalledWith("Added to message composer"))
    expectAttached("old.png")
  })

  it("navigates media-library lightbox images and attaches the currently displayed image", async () => {
    vi.mocked(fetchChatMedia).mockResolvedValue({
      snapshots: [],
      chat_images: [
        {
          id: 1,
          title: "old.png",
          filename: "old.png",
          content_type: "image/png",
          file_path: "/api/v1/app/chats/1/media/chat_images/1/file",
          image_url: "/api/v1/app/repository_documents/1/file"
        },
        {
          id: 2,
          title: "new.png",
          filename: "new.png",
          content_type: "image/png",
          file_path: "/api/v1/app/chats/1/media/chat_images/2/file",
          image_url: "/api/v1/app/repository_documents/2/file"
        }
      ],
      typed_artifacts: [],
      whiteboard_has_unsaved_content: false
    })
    serveImage("/api/v1/app/repository_documents/2/file")
    const onNotice = vi.fn()

    renderWorkspacePanel(makePayload(), { activeTab: "media", onNotice })

    fireEvent.click(await screen.findByRole("button", { name: "Open old.png" }))

    expect(screen.getByRole("dialog", { name: "old.png" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Previous image" })).toBeDisabled()

    fireEvent.keyDown(window, { key: "ArrowRight" })

    const dialog = screen.getByRole("dialog", { name: "new.png" })
    expect(dialog).toBeInTheDocument()
    expect(within(dialog).getAllByRole("img", { name: "new.png" })[0]).toHaveAttribute("src", "/api/v1/app/repository_documents/2/file")
    expect(screen.getByRole("button", { name: "Next image" })).toBeDisabled()

    fireEvent.click(screen.getByRole("button", { name: "Attach to message" }))

    await waitFor(() => expect(onNotice).toHaveBeenCalledWith("Added to message composer"))
    expectAttached("new.png")
  })

  it("fades desktop lightbox controls after the opening grace period and restores them on hover", async () => {
    vi.mocked(fetchChatMedia).mockResolvedValue({
      snapshots: [],
      chat_images: [
        {
          id: 1,
          title: "old.png",
          filename: "old.png",
          content_type: "image/png",
          file_path: "/api/v1/app/chats/1/media/chat_images/1/file",
          image_url: "/api/v1/app/repository_documents/1/file"
        },
        {
          id: 2,
          title: "new.png",
          filename: "new.png",
          content_type: "image/png",
          file_path: "/api/v1/app/chats/1/media/chat_images/2/file",
          image_url: "/api/v1/app/repository_documents/2/file"
        }
      ],
      typed_artifacts: [],
      whiteboard_has_unsaved_content: false
    })

    renderWorkspacePanel(makePayload(), { activeTab: "media" })
    const thumbnail = await screen.findByRole("button", { name: "Open old.png" })

    vi.useFakeTimers()
    try {
      fireEvent.click(thumbnail)
      const dialog = screen.getByRole("dialog", { name: "old.png" })
      const controls = within(dialog).getByLabelText("Image preview controls")
      expect(controls).toHaveClass("md:opacity-100")

      fireEvent.mouseLeave(dialog)
      expect(controls).toHaveClass("md:opacity-100")

      const openingGraceMs = 2_000
      act(() => vi.advanceTimersByTime(openingGraceMs - 1))
      expect(controls).toHaveClass("md:opacity-100")
      act(() => vi.advanceTimersByTime(1))
      expect(controls).toHaveClass("md:opacity-0")

      fireEvent.mouseEnter(dialog)
      expect(controls).toHaveClass("md:opacity-100")
    } finally {
      vi.useRealTimers()
    }
  })

  it("supports swipe navigation with mobile carousel hints", async () => {
    vi.mocked(fetchChatMedia).mockResolvedValue({
      snapshots: [],
      chat_images: [
        {
          id: 1,
          title: "old.png",
          filename: "old.png",
          content_type: "image/png",
          file_path: "/api/v1/app/chats/1/media/chat_images/1/file",
          image_url: "/api/v1/app/repository_documents/1/file"
        },
        {
          id: 2,
          title: "new.png",
          filename: "new.png",
          content_type: "image/png",
          file_path: "/api/v1/app/chats/1/media/chat_images/2/file",
          image_url: "/api/v1/app/repository_documents/2/file"
        }
      ],
      typed_artifacts: [],
      whiteboard_has_unsaved_content: false
    })

    renderWorkspacePanel(makePayload(), { activeTab: "media" })

    fireEvent.click(await screen.findByRole("button", { name: "Open old.png" }))
    const dialog = screen.getByRole("dialog", { name: "old.png" })
    const carouselPosition = within(dialog).getByLabelText("Image carousel position")
    expect(carouselPosition.children).toHaveLength(2)
    expect(carouselPosition).toHaveClass("fixed", "bottom-4")
    expect(screen.getByRole("button", { name: "Next image" })).toHaveClass("hidden")

    const swipeArea = dialog.querySelector("[data-image-lightbox-swipe-area]")
    expect(swipeArea).not.toBeNull()
    if (!swipeArea) return
    expect(swipeArea.contains(carouselPosition)).toBe(false)

    fireEvent.touchStart(swipeArea, { changedTouches: [{ clientX: 220 }] })
    fireEvent.touchEnd(swipeArea, { changedTouches: [{ clientX: 80 }] })

    const nextDialog = screen.getByRole("dialog", { name: "new.png" })
    expect(within(nextDialog).getAllByRole("img", { name: "new.png" })[0]).toHaveAttribute("src", "/api/v1/app/repository_documents/2/file")
  })

  it("shows an error notice when the media-library attach fails", async () => {
    vi.mocked(fetchChatMedia).mockResolvedValue({
      snapshots: [],
      chat_images: [
        {
          id: 1,
          title: "old.png",
          filename: "old.png",
          content_type: "image/png",
          file_path: "/api/v1/app/chats/1/media/chat_images/1/file",
          image_url: "/api/v1/app/repository_documents/1/file"
        }
      ],
      typed_artifacts: [],
      whiteboard_has_unsaved_content: false
    })
    vi.spyOn(window, "fetch").mockResolvedValue(new Response(null, { status: 404 }))
    const onNotice = vi.fn()

    renderWorkspacePanel(makePayload(), { activeTab: "media", onNotice })

    fireEvent.click(await screen.findByRole("button", { name: "Attach old.png to message" }))

    await waitFor(() => expect(onNotice).toHaveBeenCalledWith("Could not attach that image to the message."))
  })

  it("also offers the attach action from the lightbox preview", async () => {
    vi.mocked(fetchChatMedia).mockResolvedValue({
      snapshots: [],
      chat_images: [
        {
          id: 1,
          title: "old.png",
          filename: "old.png",
          content_type: "image/png",
          file_path: "/api/v1/app/chats/1/media/chat_images/1/file",
          image_url: "/api/v1/app/repository_documents/1/file"
        }
      ],
      typed_artifacts: [],
      whiteboard_has_unsaved_content: false
    })
    serveImage("/api/v1/app/repository_documents/1/file")

    renderWorkspacePanel(makePayload(), { activeTab: "media" })

    fireEvent.click(await screen.findByRole("button", { name: "Open old.png" }))
    const dialog = screen.getByRole("dialog", { name: "old.png" })

    fireEvent.click(within(dialog).getByRole("button", { name: "Attach to message" }))

    await waitFor(() => expectAttached("old.png"))
  })
})

describe("ChatWorkspacePanel pinned tab", () => {
  beforeEach(() => {
    vi.clearAllMocks()
    vi.mocked(fetchChatPreviewPanelFile).mockResolvedValue({ content: "", binary: false, too_large: false, content_type: "text/plain" })
  })

  it("lists every pinned message newest first with sender and relative timestamp", async () => {
    vi.mocked(fetchChatMessagePins).mockResolvedValue({
      pins: [
        { id: 1, chat_message_id: 21, text: "First pinned note.", role: "user", created_at: "2026-08-10T10:00:00Z" },
        { id: 2, chat_message_id: 22, text: "Second pinned note.", role: "assistant", created_at: "2026-08-12T10:00:00Z" }
      ]
    })

    renderWorkspacePanel(makePayload(), { activeTab: "pinned" })

    const rows = await screen.findAllByRole("listitem")
    expect(rows.map((row) => row.textContent)).toEqual([expect.stringContaining("Second pinned note."), expect.stringContaining("First pinned note.")])
    expect(screen.getByText("Assistant")).toBeInTheDocument()
    expect(screen.getByText("You")).toBeInTheDocument()
  })

  it("shows an empty state when there are no pinned messages", async () => {
    vi.mocked(fetchChatMessagePins).mockResolvedValue({ pins: [] })

    renderWorkspacePanel(makePayload(), { activeTab: "pinned" })

    expect(await screen.findByText("No pinned messages yet.")).toBeInTheDocument()
  })

  it("navigates to the message when a pinned row is clicked", async () => {
    vi.mocked(fetchChatMessagePins).mockResolvedValue({
      pins: [{ id: 1, chat_message_id: 21, text: "Discuss aqueducts.", role: "assistant", created_at: "2026-08-10T10:00:00Z" }]
    })
    const onBookmarkSelect = vi.fn()

    renderWorkspacePanel(makePayload(), { activeTab: "pinned", onBookmarkSelect })

    fireEvent.click(await screen.findByRole("button", { name: /Discuss aqueducts\./ }))

    expect(onBookmarkSelect).toHaveBeenCalledWith(21)
  })
})

describe("ChatWorkspacePanel local diff tab", () => {
  beforeEach(() => {
    actionCable.createConsumer.mockClear()
    actionCable.createSubscription.mockClear()
  })

  function makeLocalDiffPayload(): ChatPayload {
    return {
      ...makePayload({ mode: "local" }),
      local_mode_enabled: true,
      local_tunnel_connected: true
    }
  }

  it("subscribes through the shared ActionCable consumer, unsubscribes on unmount, and never opens a second WebSocket when the tab is remounted", async () => {
    const firstUnsubscribe = vi.fn()
    actionCable.createSubscription.mockReturnValueOnce({ perform: vi.fn(), unsubscribe: firstUnsubscribe })

    const { unmount } = renderWorkspacePanel(makeLocalDiffPayload(), { activeTab: "diff" })

    await waitFor(() =>
      expect(actionCable.createSubscription).toHaveBeenCalledWith(expect.objectContaining({ channel: "LocalDiffChannel" }), expect.anything())
    )
    // Only one underlying WebSocket (the shared consumer) backs the panel.
    expect(actionCable.createConsumer).toHaveBeenCalledTimes(1)

    unmount()

    expect(firstUnsubscribe).toHaveBeenCalledTimes(1)
    // Unmounting the panel must not disconnect (or recreate) the shared
    // app-wide consumer that other components rely on.
    expect(actionCable.createConsumer).toHaveBeenCalledTimes(1)

    // Simulates switching out of and back into the "diff" tab, which
    // previously called createConsumer() fresh every time and leaked a
    // WebSocket connection that was never closed.
    actionCable.createSubscription.mockClear()
    renderWorkspacePanel(makeLocalDiffPayload(), { activeTab: "diff" })
    await waitFor(() =>
      expect(actionCable.createSubscription).toHaveBeenCalledWith(expect.objectContaining({ channel: "LocalDiffChannel" }), expect.anything())
    )
    expect(actionCable.createConsumer).toHaveBeenCalledTimes(1)
  })
})

describe("ChatWorkspacePanel preview panels", () => {
  beforeEach(() => {
    vi.clearAllMocks()
    // Earlier tests leave a resolved history behind; start from none.
    vi.mocked(fetchPreviewPanelHistory).mockReset()
    // Every HTML panel, public or private, loads from a disposable session
    // origin minted by the token endpoint.
    vi.mocked(fetchChatPreviewPanelAccessToken).mockResolvedValue({ token: "tok", url: "http://preview-panel-7-0123456789abcdef.lvh.me", expires_in: 86400 })
  })

  // The tab and its frame share a title. Only the frame can receive broker messages.
  function previewFrame() {
    return screen.getByTitle<HTMLIFrameElement>((title, element) => title === "Layout mockup" && element instanceof HTMLIFrameElement)
  }

  function payloadWithPanel(): ChatPayload {
    return {
      ...makePayload(),
      preview_panels: [
        {
          id: 7,
          title: "Layout mockup",
          file_count: 2,
          url: "http://preview-panel-7.lvh.me/",
          app_close_path: "/api/v1/app/chats/1/preview_panels/7",
          app_visibility_path: "/api/v1/app/chats/1/preview_panels/7",
          app_export_path: "/api/v1/app/chats/1/preview_panels/7/export",
          app_file_base_path: "/api/v1/app/chats/1/preview_panels/7/files",
          app_token_path: "/api/v1/app/chats/1/preview_panels/7/token",
          visibility: "public",
          current_version_id: null,
          entry_path: "index.html",
          entry_content_type: "text/html",
          entry_viewer_kind: "html",
          versions: []
        }
      ]
    }
  }

  it("renders a tab for each open panel and a sandboxed iframe pointed at it once selected", async () => {
    renderWorkspacePanel(payloadWithPanel(), { activeTab: "preview:7" as WorkspaceTab })

    expect(screen.getByRole("button", { name: "Layout mockup" })).toBeInTheDocument()

    const iframe = await waitFor(previewFrame)
    expect(iframe?.getAttribute("src")).toBe("http://preview-panel-7-0123456789abcdef.lvh.me/?token=tok")
    expect(iframe?.getAttribute("sandbox")).toBe("allow-scripts")
  })

  it("switches to a static, script-less frame from a trusted control outside the iframe", async () => {
    renderWorkspacePanel(payloadWithPanel(), { activeTab: "preview:7" as WorkspaceTab })

    await waitFor(previewFrame)
    const toggle = screen.getByRole("button", { name: "Preview mode" })
    expect(toggle).toHaveTextContent("Interactive")
    expect(previewFrame().contains(toggle)).toBe(false)

    fireEvent.click(toggle)

    await waitFor(() => expect(previewFrame().getAttribute("sandbox")).toBe(""))
    const iframe = previewFrame()
    expect(fetchChatPreviewPanelAccessToken).toHaveBeenCalledWith(
      "/api/v1/app/chats/1/preview_panels/7/token",
      null,
      "static",
      expect.stringMatching(/^[0-9a-f]{16}$/)
    )
    expect(iframe?.getAttribute("src")).toBe("http://preview-panel-7-0123456789abcdef.lvh.me/?mode=static&token=tok")
    expect(iframe?.getAttribute("sandbox")).not.toContain("allow-same-origin")
  })

  describe("capability broker chrome", () => {
    function frameMessage(iframe: HTMLIFrameElement, data: unknown, origin = "null") {
      act(() => {
        window.dispatchEvent(new MessageEvent("message", { data, origin, source: iframe.contentWindow }))
      })
    }
    const networkRequest = (id: string) => ({
      source: "syrus-preview",
      v: 1,
      type: "request",
      id,
      capability: "network",
      params: { url: "https://api.example.com/items", method: "GET" }
    })

    beforeEach(() => {
      previewCapabilityApi.checkPreviewCapability.mockResolvedValue({ allowed: false })
    })

    it("shows the permission prompt in Syrus chrome, outside the iframe, and never inside it", async () => {
      renderWorkspacePanel(payloadWithPanel(), { activeTab: "preview:7" as WorkspaceTab })
      const iframe = await waitFor(previewFrame)

      frameMessage(iframe, networkRequest("r1"))

      const prompt = await screen.findByTestId("preview-capability-prompt")
      expect(prompt).toHaveTextContent("https://api.example.com")
      expect(iframe.contains(prompt)).toBe(false)
      expect(within(prompt).getByRole("button", { name: "Allow once" })).toBeInTheDocument()
      expect(within(prompt).getByRole("button", { name: "Allow for this preview session" })).toBeInTheDocument()
      expect(within(prompt).getByRole("button", { name: "Always allow for this repository" })).toBeInTheDocument()
      expect(within(prompt).getByRole("button", { name: "Deny" })).toBeInTheDocument()
      expect(iframe.getAttribute("sandbox")).not.toContain("allow-same-origin")
    })

    it("ignores forged requests: wrong source window, or a claimed real origin", async () => {
      renderWorkspacePanel(payloadWithPanel(), { activeTab: "preview:7" as WorkspaceTab })
      const iframe = await waitFor(previewFrame)

      act(() => {
        window.dispatchEvent(new MessageEvent("message", { data: networkRequest("r1"), origin: "null", source: window }))
      })
      frameMessage(iframe, networkRequest("r2"), "http://preview-panel-7-0123456789abcdef.lvh.me")

      expect(screen.queryByTestId("preview-capability-prompt")).toBeNull()
      expect(previewCapabilityApi.checkPreviewCapability).not.toHaveBeenCalled()
    })

    it("is silent in static mode: nothing listens, nothing is checked, nothing is shown", async () => {
      renderWorkspacePanel(payloadWithPanel(), { activeTab: "preview:7" as WorkspaceTab })
      await waitFor(previewFrame)
      fireEvent.click(screen.getByRole("button", { name: "Preview mode" }))
      await waitFor(() => expect(previewFrame().getAttribute("sandbox")).toBe(""))
      const iframe = previewFrame()

      frameMessage(iframe, networkRequest("r1"))

      expect(previewCapabilityApi.checkPreviewCapability).not.toHaveBeenCalled()
      expect(screen.queryByTestId("preview-capability-prompt")).toBeNull()
    })

    it("dismisses a pending prompt when the frame is torn down", async () => {
      renderWorkspacePanel(payloadWithPanel(), { activeTab: "preview:7" as WorkspaceTab })
      const iframe = await waitFor(previewFrame)
      frameMessage(iframe, networkRequest("r1"))
      await screen.findByTestId("preview-capability-prompt")

      fireEvent.click(screen.getByRole("button", { name: "Preview mode" }))

      await waitFor(() => expect(screen.queryByTestId("preview-capability-prompt")).toBeNull())
    })

    it("applies a granted device feature to the recreated iframe's allow attribute", async () => {
      vi.mocked(fetchChatPreviewPanelAccessToken).mockResolvedValue({
        token: "tok",
        url: "http://preview-panel-7-0123456789abcdef.lvh.me",
        expires_in: 86400,
        allow: "camera *"
      })
      renderWorkspacePanel(payloadWithPanel(), { activeTab: "preview:7" as WorkspaceTab })

      const frame = await waitFor(previewFrame)
      expect(frame).toHaveAttribute("allow", "camera *")
      expect(frame).toHaveAttribute("sandbox", "allow-scripts")
    })

    it("shows a trusted notice for a blocked external asset and offers a scoped grant", async () => {
      renderWorkspacePanel(payloadWithPanel(), { activeTab: "preview:7" as WorkspaceTab })
      const iframe = await waitFor(previewFrame)

      frameMessage(iframe, { source: "syrus-preview", v: 1, type: "blocked_resource", params: { origin: "https://cdn.example.com", directive: "img-src" } })

      const notice = await screen.findByTestId("preview-blocked-resource")
      expect(notice).toHaveTextContent("https://cdn.example.com")
      expect(within(notice).getByRole("button", { name: "Allow for this session and reload" })).toBeInTheDocument()
    })
  })

  it("loads version history only when the panel is opened", async () => {
    vi.mocked(fetchPreviewPanelHistory).mockResolvedValue(payloadWithPanel().preview_panels[0])

    renderWorkspacePanel(payloadWithPanel(), { activeTab: "preview:7" as WorkspaceTab })

    await waitFor(() => expect(fetchPreviewPanelHistory).toHaveBeenCalledWith(7))
  })

  it("reloads version history when polling reports a new current version", async () => {
    const initial = { ...payloadWithPanel().preview_panels[0], current_version_id: 9 }
    const updated = { ...initial, current_version_id: 10 }
    vi.mocked(fetchPreviewPanelHistory).mockResolvedValue({ ...updated, versions: [] })
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const view = (panel: typeof initial) => (
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <PreviewPanelFrame onNotice={() => {}} panel={panel} queryKey={["chats", "1", ""]} />
        </MemoryRouter>
      </QueryClientProvider>
    )

    const rendered = render(view(initial))
    await waitFor(() => expect(fetchPreviewPanelHistory).toHaveBeenCalledWith(initial.id))
    vi.mocked(fetchPreviewPanelHistory).mockClear()

    rendered.rerender(view(updated))
    await waitFor(() => expect(fetchPreviewPanelHistory).toHaveBeenCalledWith(updated.id))
  })

  it("renders an https panel URL verbatim in the iframe src", async () => {
    vi.mocked(fetchChatPreviewPanelAccessToken).mockResolvedValue({ token: "tok", url: "https://preview-panel-7-0123456789abcdef.lvh.me", expires_in: 86400 })
    const payload: ChatPayload = {
      ...makePayload(),
      preview_panels: [
        {
          id: 7,
          title: "Layout mockup",
          file_count: 2,
          url: "https://preview-panel-7.lvh.me/",
          app_close_path: "/api/v1/app/chats/1/preview_panels/7",
          app_visibility_path: "/api/v1/app/chats/1/preview_panels/7",
          app_export_path: "/api/v1/app/chats/1/preview_panels/7/export",
          app_file_base_path: "/api/v1/app/chats/1/preview_panels/7/files",
          app_token_path: "/api/v1/app/chats/1/preview_panels/7/token",
          visibility: "public",
          current_version_id: null,
          entry_path: "index.html",
          entry_content_type: "text/html",
          entry_viewer_kind: "html",
          versions: []
        }
      ]
    }

    renderWorkspacePanel(payload, { activeTab: "preview:7" as WorkspaceTab })

    await waitFor(() => expect(document.querySelector("iframe")).not.toBeNull())
    const iframe = document.querySelector("iframe")
    expect(iframe?.getAttribute("src")).toBe("https://preview-panel-7-0123456789abcdef.lvh.me/?token=tok")
  })

  it("renders an open-in-new-tab link pointed at the panel URL", async () => {
    renderWorkspacePanel(payloadWithPanel(), { activeTab: "preview:7" as WorkspaceTab })
    await waitFor(() => expect(document.querySelector("iframe")).not.toBeNull())

    const link = screen.getByRole("link", { name: "Open Layout mockup in new tab" })
    expect(link).toHaveAttribute("href", "http://preview-panel-7-0123456789abcdef.lvh.me/?token=tok")
    expect(link).toHaveAttribute("target", "_blank")
  })

  it("renders an export link pointed at the panel's export path", () => {
    renderWorkspacePanel(payloadWithPanel(), { activeTab: "preview:7" as WorkspaceTab })

    const link = screen.getByRole("link", { name: "Export Layout mockup as zip" })
    expect(link).toHaveAttribute("href", "/api/v1/app/chats/1/preview_panels/7/export")
  })

  it("does not render a version selector when the panel has a single version", () => {
    const payload: ChatPayload = {
      ...makePayload(),
      preview_panels: [
        {
          id: 7,
          title: "Layout mockup",
          file_count: 2,
          url: "http://preview-panel-7.lvh.me/",
          app_close_path: "/api/v1/app/chats/1/preview_panels/7",
          app_visibility_path: "/api/v1/app/chats/1/preview_panels/7",
          app_export_path: "/api/v1/app/chats/1/preview_panels/7/export",
          app_file_base_path: "/api/v1/app/chats/1/preview_panels/7/files",
          app_token_path: "/api/v1/app/chats/1/preview_panels/7/token",
          visibility: "public",
          current_version_id: 100,
          entry_path: "index.html",
          entry_content_type: "text/html",
          entry_viewer_kind: "html",
          versions: [{ id: 100, created_at: "2026-08-20T10:00:00Z", entry_path: "index.html", entry_content_type: "text/html", entry_viewer_kind: "html" }]
        }
      ]
    }

    renderWorkspacePanel(payload, { activeTab: "preview:7" as WorkspaceTab })

    expect(screen.queryByLabelText("Preview version")).not.toBeInTheDocument()
  })

  it("lists versions newest-first and switches the iframe src and open-in-new-tab link on selection", async () => {
    const payload: ChatPayload = {
      ...makePayload(),
      preview_panels: [
        {
          id: 7,
          title: "Layout mockup",
          file_count: 2,
          url: "http://preview-panel-7.lvh.me",
          app_close_path: "/api/v1/app/chats/1/preview_panels/7",
          app_visibility_path: "/api/v1/app/chats/1/preview_panels/7",
          app_export_path: "/api/v1/app/chats/1/preview_panels/7/export",
          app_file_base_path: "/api/v1/app/chats/1/preview_panels/7/files",
          app_token_path: "/api/v1/app/chats/1/preview_panels/7/token",
          visibility: "public",
          current_version_id: 102,
          entry_path: "index.html",
          entry_content_type: "text/html",
          entry_viewer_kind: "html",
          versions: [
            { id: 102, created_at: "2026-08-22T10:00:00Z", entry_path: "index.html", entry_content_type: "text/html", entry_viewer_kind: "html" },
            { id: 101, created_at: "2026-08-21T10:00:00Z", entry_path: "index.html", entry_content_type: "text/html", entry_viewer_kind: "html" },
            { id: 100, created_at: "2026-08-20T10:00:00Z", entry_path: "index.html", entry_content_type: "text/html", entry_viewer_kind: "html" }
          ]
        }
      ]
    }

    renderWorkspacePanel(payload, { activeTab: "preview:7" as WorkspaceTab })

    await waitFor(() => expect(document.querySelector("iframe")).not.toBeNull())
    const iframe = document.querySelector("iframe")
    expect(iframe?.getAttribute("src")).toBe("http://preview-panel-7-0123456789abcdef.lvh.me/?v=102&token=tok")

    fireEvent.click(await screen.findByLabelText("Preview version"))
    const versions = within(screen.getByRole("listbox"))
    const options = versions.getAllByRole("option")
    expect(options).toHaveLength(payload.preview_panels[0].versions.length)
    expect(options[0]).toHaveTextContent("Latest")
    expect(options[1]).toHaveTextContent("Version 2")
    expect(options[2]).toHaveTextContent("Version 3")

    fireEvent.click(versions.getByRole("option", { name: /Version 2/ }))

    await waitFor(() => expect(document.querySelector("iframe")?.getAttribute("src")).toBe("http://preview-panel-7-0123456789abcdef.lvh.me/?v=101&token=tok"))
    expect(screen.getByRole("link", { name: "Open Layout mockup in new tab" })).toHaveAttribute(
      "href",
      "http://preview-panel-7-0123456789abcdef.lvh.me/?v=101&token=tok"
    )
    expect(screen.getByRole("link", { name: "Export Layout mockup as zip" })).toHaveAttribute("href", "/api/v1/app/chats/1/preview_panels/7/export?v=101")
  })

  it("renders Markdown entries with a preview/source toggle", async () => {
    vi.mocked(fetchChatPreviewPanelFile).mockResolvedValue({
      content: "# Notes\n\nDiscuss **roads**.",
      binary: false,
      too_large: false,
      content_type: "text/markdown"
    })
    const payload = {
      ...payloadWithPanel(),
      preview_panels: [
        {
          ...payloadWithPanel().preview_panels[0],
          current_version_id: 100,
          entry_path: "notes.md",
          entry_content_type: "text/markdown",
          entry_viewer_kind: "markdown" as const,
          versions: [
            { id: 100, created_at: "2026-08-20T10:00:00Z", entry_path: "notes.md", entry_content_type: "text/markdown", entry_viewer_kind: "markdown" as const }
          ]
        }
      ]
    }

    renderWorkspacePanel(payload, { activeTab: "preview:7" as WorkspaceTab })

    expect(await screen.findByRole("heading", { name: "Notes" })).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Source" }))
    expect(screen.getByTestId("coding-source-viewer")).toHaveTextContent("# Notes")
  })

  it("renders PDF entries through the app-origin raw file URL", () => {
    const payload = {
      ...payloadWithPanel(),
      preview_panels: [
        {
          ...payloadWithPanel().preview_panels[0],
          current_version_id: 100,
          entry_path: "report.pdf",
          entry_content_type: "application/pdf",
          entry_viewer_kind: "pdf" as const,
          versions: [
            { id: 100, created_at: "2026-08-20T10:00:00Z", entry_path: "report.pdf", entry_content_type: "application/pdf", entry_viewer_kind: "pdf" as const }
          ]
        }
      ]
    }

    renderWorkspacePanel(payload, { activeTab: "preview:7" as WorkspaceTab })

    expect(document.querySelector("iframe")?.getAttribute("src")).toBe("/api/v1/app/chats/1/preview_panels/7/files/report.pdf?v=100&raw=1")
  })

  it("renders image entries with zoom and background controls", () => {
    const payload = {
      ...payloadWithPanel(),
      preview_panels: [
        {
          ...payloadWithPanel().preview_panels[0],
          current_version_id: 100,
          entry_path: "diagram.svg",
          entry_content_type: "image/svg+xml",
          entry_viewer_kind: "image" as const,
          versions: [
            { id: 100, created_at: "2026-08-20T10:00:00Z", entry_path: "diagram.svg", entry_content_type: "image/svg+xml", entry_viewer_kind: "image" as const }
          ]
        }
      ]
    }

    renderWorkspacePanel(payload, { activeTab: "preview:7" as WorkspaceTab })

    expect(screen.getByRole("img", { name: "diagram.svg" })).toHaveAttribute("src", "/api/v1/app/chats/1/preview_panels/7/files/diagram.svg?v=100&raw=1")
    expect(screen.getByRole("button", { name: "Fit" })).toBeInTheDocument()
    expect(screen.getByLabelText("Zoom in")).toBeInTheDocument()
    expect(screen.getByLabelText("Image background")).toBeInTheDocument()
  })

  it("renders unsupported entries as source with a raw link", async () => {
    vi.mocked(fetchChatPreviewPanelFile).mockResolvedValue({ content: "plain text", binary: false, too_large: false, content_type: "text/plain" })
    const payload = {
      ...payloadWithPanel(),
      preview_panels: [
        {
          ...payloadWithPanel().preview_panels[0],
          current_version_id: 100,
          entry_path: "notes.txt",
          entry_content_type: "text/plain",
          entry_viewer_kind: "unsupported" as const,
          versions: [
            {
              id: 100,
              created_at: "2026-08-20T10:00:00Z",
              entry_path: "notes.txt",
              entry_content_type: "text/plain",
              entry_viewer_kind: "unsupported" as const
            }
          ]
        }
      ]
    }

    renderWorkspacePanel(payload, { activeTab: "preview:7" as WorkspaceTab })

    expect(await screen.findByTestId("coding-source-viewer")).toHaveTextContent("plain text")
    expect(screen.getByRole("link", { name: "Open raw" })).toHaveAttribute("href", "/api/v1/app/chats/1/preview_panels/7/files/notes.txt?v=100&raw=1")
  })

  it("does not render a preview tab or iframe once the panel list is empty", () => {
    renderWorkspacePanel(makePayload(), { activeTab: "files" })

    expect(screen.queryByRole("button", { name: "Layout mockup" })).not.toBeInTheDocument()
    expect(document.querySelector("iframe")).toBeNull()
  })

  it("closes the panel through the API when the close affordance is clicked", async () => {
    vi.mocked(closeChatPreviewPanel).mockResolvedValue({ ...makePayload(), preview_panels: [] })

    renderWorkspacePanel(payloadWithPanel(), { activeTab: "preview:7" as WorkspaceTab })

    fireEvent.click(screen.getByRole("button", { name: "Close preview panel: Layout mockup" }))

    await waitFor(() => {
      expect(closeChatPreviewPanel).toHaveBeenCalledWith("/api/v1/app/chats/1/preview_panels/7")
    })
  })
})

describe("ChatWorkspacePanel preview panel sharing", () => {
  beforeEach(() => {
    vi.clearAllMocks()
    vi.mocked(fetchChatPreviewPanelAccessToken).mockResolvedValue({ token: "tok", url: "http://preview-panel-7-0123456789abcdef.lvh.me", expires_in: 86400 })
  })

  function payloadWithPrivatePanel(): ChatPayload {
    return {
      ...makePayload(),
      preview_panels: [
        {
          id: 7,
          title: "Layout mockup",
          file_count: 2,
          url: "http://preview-panel-7.lvh.me/",
          visibility: "private",
          app_close_path: "/api/v1/app/chats/1/preview_panels/7",
          app_visibility_path: "/api/v1/app/chats/1/preview_panels/7",
          app_export_path: "/api/v1/app/chats/1/preview_panels/7/export",
          app_file_base_path: "/api/v1/app/chats/1/preview_panels/7/files",
          app_token_path: "/api/v1/app/chats/1/preview_panels/7/token",
          current_version_id: null,
          entry_path: "index.html",
          entry_content_type: "text/html",
          entry_viewer_kind: "html",
          versions: []
        }
      ]
    }
  }

  it("requests an access token and waits before rendering a private panel's iframe", async () => {
    let resolveToken: (value: { token: string; url: string; expires_in: number }) => void = () => {}
    vi.mocked(fetchChatPreviewPanelAccessToken).mockReturnValue(
      new Promise((resolve) => {
        resolveToken = resolve
      })
    )

    renderWorkspacePanel(payloadWithPrivatePanel(), { activeTab: "preview:7" as WorkspaceTab })

    expect(fetchChatPreviewPanelAccessToken).toHaveBeenCalledWith(
      "/api/v1/app/chats/1/preview_panels/7/token",
      null,
      "interactive",
      expect.stringMatching(/^[0-9a-f]{16}$/)
    )
    expect(document.querySelector("iframe")).toBeNull()
    expect(screen.getByText("Requesting access…")).toBeInTheDocument()

    resolveToken({ token: "signed-token", url: "http://preview-panel-7-0123456789abcdef.lvh.me", expires_in: 86400 })

    await waitFor(() => {
      expect(document.querySelector("iframe")?.getAttribute("src")).toBe("http://preview-panel-7-0123456789abcdef.lvh.me/?token=signed-token")
    })
  })

  it("disables opening a private panel in a new tab until the access token resolves", async () => {
    vi.mocked(fetchChatPreviewPanelAccessToken).mockReturnValue(new Promise(() => {}))

    renderWorkspacePanel(payloadWithPrivatePanel(), { activeTab: "preview:7" as WorkspaceTab })

    expect(screen.queryByRole("link", { name: "Open Layout mockup in new tab" })).not.toBeInTheDocument()
    expect(screen.getByLabelText("Open Layout mockup in new tab")).toHaveAttribute("aria-disabled", "true")
  })

  it("shows an error when the access token request fails", async () => {
    vi.mocked(fetchChatPreviewPanelAccessToken).mockRejectedValue(new Error("nope"))

    renderWorkspacePanel(payloadWithPrivatePanel(), { activeTab: "preview:7" as WorkspaceTab })

    await waitFor(() => {
      expect(screen.getByText("This preview could not be loaded. Reload the chat to try again.")).toBeInTheDocument()
    })
    expect(document.querySelector("iframe")).toBeNull()
  })

  it("loads a public panel from a disposable session origin too", async () => {
    renderWorkspacePanel(payloadWithPanelVisibility("public"), { activeTab: "preview:7" as WorkspaceTab })

    await waitFor(() => expect(document.querySelector("iframe")).not.toBeNull())
    expect(fetchChatPreviewPanelAccessToken).toHaveBeenCalled()
    expect(document.querySelector("iframe")?.getAttribute("src")).toBe("http://preview-panel-7-0123456789abcdef.lvh.me/?token=tok")
  })

  function payloadWithPanelVisibility(visibility: "private" | "public"): ChatPayload {
    const payload = payloadWithPrivatePanel()
    return { ...payload, preview_panels: [{ ...payload.preview_panels[0], visibility }] }
  }

  it("shows the current visibility and switches to public through the API", async () => {
    vi.mocked(fetchChatPreviewPanelAccessToken).mockResolvedValue({
      token: "signed-token",
      url: "http://preview-panel-7-0123456789abcdef.lvh.me",
      expires_in: 86400
    })
    vi.mocked(updateChatPreviewPanelVisibility).mockResolvedValue({
      ...payloadWithPanelVisibility("public"),
      preview_panels: [{ ...payloadWithPrivatePanel().preview_panels[0], visibility: "public" }]
    })

    renderWorkspacePanel(payloadWithPrivatePanel(), { activeTab: "preview:7" as WorkspaceTab })

    expect(screen.getByRole("button", { name: "Change sharing for Layout mockup" })).toHaveTextContent("Private")

    fireEvent.click(screen.getByRole("button", { name: "Change sharing for Layout mockup" }))
    fireEvent.click(screen.getByRole("option", { name: /Public/ }))

    await waitFor(() => {
      expect(updateChatPreviewPanelVisibility).toHaveBeenCalledWith("/api/v1/app/chats/1/preview_panels/7", "public")
    })
  })

  it("surfaces a copyable link only once the panel is public", async () => {
    Object.assign(navigator, { clipboard: { writeText: vi.fn().mockResolvedValue(undefined) } })
    const onNotice = vi.fn()

    renderWorkspacePanel(payloadWithPanelVisibility("public"), { activeTab: "preview:7" as WorkspaceTab, onNotice })

    fireEvent.click(screen.getByRole("button", { name: "Change sharing for Layout mockup" }))
    expect(screen.getByRole("button", { name: "Copy link" })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Copy link" }))

    await waitFor(() => {
      expect(navigator.clipboard.writeText).toHaveBeenCalledWith("http://preview-panel-7.lvh.me/")
    })
    expect(onNotice).toHaveBeenCalledWith("Link copied to clipboard")
  })

  it("does not offer a copy-link option while the panel is private", () => {
    vi.mocked(fetchChatPreviewPanelAccessToken).mockReturnValue(new Promise(() => {}))

    renderWorkspacePanel(payloadWithPrivatePanel(), { activeTab: "preview:7" as WorkspaceTab })

    fireEvent.click(screen.getByRole("button", { name: "Change sharing for Layout mockup" }))

    expect(screen.queryByRole("button", { name: "Copy link" })).not.toBeInTheDocument()
  })
})

describe("ChatWorkspacePanel plugin tabs", () => {
  function payloadWithPluginTab(): ChatPayload {
    return {
      ...makePayload(),
      workspace_tabs: [{ id: "test_plugin.demo_tab", label: "Demo Tab", label_key: null, component: "test_plugin/DemoTab", order: 100 }]
    }
  }

  it("renders a tab button for each plugin-declared tab", () => {
    renderWorkspacePanel(payloadWithPluginTab(), { activeTab: "files" })

    expect(screen.getByRole("button", { name: "Demo Tab" })).toBeInTheDocument()
  })

  it("lazily mounts the declared plugin component when its tab is active", async () => {
    renderWorkspacePanel(payloadWithPluginTab(), { activeTab: "plugin:test_plugin.demo_tab" as WorkspaceTab })

    expect(await screen.findByText("Demo tab content")).toBeInTheDocument()
  })

  it("shows an unavailable message for a tab whose component cannot be resolved", async () => {
    const payload: ChatPayload = {
      ...makePayload(),
      workspace_tabs: [{ id: "missing.tab", label: "Missing", label_key: null, component: "missing/Nope", order: 0 }]
    }

    renderWorkspacePanel(payload, { activeTab: "plugin:missing.tab" as WorkspaceTab })

    expect(await screen.findByText("This tab is not available.")).toBeInTheDocument()
  })

  it("does not render a plugin tab button once the workspace_tabs list is empty", () => {
    renderWorkspacePanel(makePayload(), { activeTab: "files" })

    expect(screen.queryByRole("button", { name: "Demo Tab" })).not.toBeInTheDocument()
  })

  it("keeps the workspace tab row horizontally scrollable without scrolling the close control", () => {
    const payload: ChatPayload = {
      ...makePayload({
        confirmed_proposal_count: 1
      }),
      preview_panels: [
        {
          id: 7,
          title: "DOC-20",
          file_count: 1,
          url: "https://example.test/7",
          app_close_path: "/panels/7",
          app_visibility_path: "/panels/7/visibility",
          app_export_path: "/panels/7/export",
          app_file_base_path: "/panels/7/files",
          app_token_path: "/panels/7/token",
          visibility: "public",
          current_version_id: null,
          entry_path: "index.html",
          entry_content_type: "text/html",
          entry_viewer_kind: "html",
          versions: []
        },
        {
          id: 8,
          title: "DOC-17",
          file_count: 1,
          url: "https://example.test/8",
          app_close_path: "/panels/8",
          app_visibility_path: "/panels/8/visibility",
          app_export_path: "/panels/8/export",
          app_file_base_path: "/panels/8/files",
          app_token_path: "/panels/8/token",
          visibility: "public",
          current_version_id: null,
          entry_path: "index.html",
          entry_content_type: "text/html",
          entry_viewer_kind: "html",
          versions: []
        }
      ],
      workspace_tabs: [
        { id: "design_docs.inline", label: "Design Doc Inline Comments", label_key: null, component: "test_plugin/DemoTab", order: 20 },
        { id: "whiteboard.canvas", label: "Whiteboard", label_key: null, component: "test_plugin/DemoTab", order: 30 }
      ]
    }

    renderWorkspacePanel(payload, { activeTab: "plugin:whiteboard.canvas" as WorkspaceTab, onToggleCollapse: () => {} })

    const tabNav = screen.getByRole("navigation", { name: "Chat workspace tabs" })
    const scrollRow = tabNav.firstElementChild
    const closeButton = screen.getByRole("button", { name: "Close workspace panel" })

    expect(tabNav).toHaveClass("min-w-0")
    expect(scrollRow).toHaveClass("overflow-x-auto", "min-w-0", "flex-1")
    expect(scrollRow).toContainElement(screen.getByRole("button", { name: "Design Doc Inline Comments" }))
    expect(scrollRow).toContainElement(screen.getByRole("button", { name: "DOC-17" }))
    expect(scrollRow).not.toContainElement(closeButton)
    expect(closeButton).toHaveClass("shrink-0")
  })

  it("lets closeable plugin workspace tabs be dismissed without removing other tabs", () => {
    const payload: ChatPayload = {
      ...makePayload(),
      workspace_tabs: [
        { id: "design_docs.chat", label: "Design Docs", label_key: null, component: "design_docs/WorkspaceDesignDocs", order: 20, closable: true },
        { id: "test_plugin.demo_tab", label: "Demo Tab", label_key: null, component: "test_plugin/DemoTab", order: 100 }
      ]
    }
    renderWorkspacePanel(payload, { activeTab: "files" })

    fireEvent.click(screen.getByRole("button", { name: "Close workspace tab: Design Docs" }))

    expect(screen.queryByRole("button", { name: "Design Docs" })).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Demo Tab" })).toBeInTheDocument()
  })
})
