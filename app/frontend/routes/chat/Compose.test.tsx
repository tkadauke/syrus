import { actionHarness } from "../../actions/testing"
import * as actionScope from "../../actions/ActionScope"
import * as api from "../../api/client"
import { act, within, fireEvent, render, screen, waitFor } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { MemoryRouter } from "react-router-dom"
import { useState } from "react"
import { onTestFinished, beforeEach, describe, expect, it, vi } from "vitest"
import { updateChatRepository, uploadChatAttachment, type ChatPayload, type ChatPendingAction, type ChatPendingActionGroup } from "../../api/chats"
import * as video from "../../api/videoWalkthroughs"
import * as walkthroughRecorder from "../../components/WalkthroughRecorder"
import { reportHandledError } from "../../lib/handledErrorReporting"
import { SAVE_DRAFTS_EVENT } from "../../lib/appUpdate"
import { Compose, PendingActionCarousel } from "./Compose"
import { getDraftAttachments, setDraftAttachments } from "./attachmentDraftStore"

vi.mock("../../components/ImageAnnotationModal", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../../components/ImageAnnotationModal")>()),
  ImageAnnotationModal: ({
    onDone,
    onExportError,
    onClose
  }: {
    onDone: (blob: Blob, shapes: []) => void
    onExportError: (error: Error, retry: () => void) => void
    onClose: () => void
  }) => {
    const [failed, setFailed] = useState(false)
    const retry = () => onDone(new Blob(["retry"], { type: "image/png" }), [])
    return (
      <div role="dialog">
        {failed ? (
          <div role="alert">
            The annotated image could not be exported.
            <button onClick={retry} type="button">
              Retry
            </button>
            <button onClick={() => setFailed(false)} type="button">
              Dismiss
            </button>
            <button onClick={onClose} type="button">
              Cancel
            </button>
          </div>
        ) : null}
        <button onClick={() => onDone(new Blob(["annotated"], { type: "image/png" }), [])} type="button">
          Finish annotation
        </button>
        <button onClick={() => onDone(new Blob([new Uint8Array(5 * 1024 * 1024 + 1)], { type: "image/png" }), [])} type="button">
          Finish oversized annotation
        </button>
        <button
          onClick={() => {
            setFailed(true)
            onExportError(new Error("export failed"), retry)
          }}
          type="button"
        >
          Fail export
        </button>
      </div>
    )
  }
}))

vi.mock("../../lib/handledErrorReporting", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../../lib/handledErrorReporting")>()),
  reportHandledError: vi.fn(() => true)
}))

vi.mock("../../api/chats", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../../api/chats")>()
  return {
    ...actual,
    updateChatRepository: vi.fn(),
    uploadChatAttachment: vi.fn(async (_chatId: string | number, file: File) => ({
      id: 991,
      name: file.name,
      mime_type: file.type || "application/octet-stream",
      size: file.size,
      url: `/api/v1/app/chats/1/attachments/991/file`
    }))
  }
})

beforeEach(() => {
  window.localStorage.removeItem("syrus.chat.draft.1")
  setDraftAttachments("1", [])
  vi.mocked(reportHandledError).mockClear()
  vi.mocked(uploadChatAttachment)
    .mockReset()
    .mockImplementation(async (_chatId, file) => ({
      id: 991,
      name: file.name,
      mime_type: file.type || "application/octet-stream",
      size: file.size,
      url: "/api/v1/app/chats/1/attachments/991/file"
    }))
})

function makePayload(): ChatPayload {
  return {
    chat: {
      id: 1,
      title: "Test chat",
      title_pending: false,
      pinned: false,
      pinned_context: null,
      chat_path: "/chats/1",
      repository: null,
      mode: "planning",
      stop_requested_at: null,
      cumulative_input_tokens: 0,
      cumulative_output_tokens: 0,
      cumulative_cost_usd: 0,
      chat_provider_options: []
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
    documents_in_scope: [],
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
      app_video_walkthroughs_path: "/api/v1/app/chats/1/video_walkthroughs",
      app_whiteboard_path: "/api/v1/app/chats/1/whiteboard",
      app_scratchpad_reorder_path: "/api/v1/app/chats/1/scratchpad_items/reorder"
    },
    gemini_configured: true,
    coding_mode_enabled: false,
    local_mode_enabled: false,
    local_tunnel_connected: false
  }
}

function renderCompose(payload = makePayload()) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  client.setQueryData(["chats", "1", ""], payload)
  return {
    client,
    ...render(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <Compose
            chatId="1"
            commandHandlers={{ openBookmarks: vi.fn(), openSettings: vi.fn() }}
            floating={false}
            onNotice={() => {}}
            payload={payload}
            prefix=""
            queryKey={["chats", "1", ""]}
          />
        </MemoryRouter>
      </QueryClientProvider>
    )
  }
}

describe("Compose draft persistence", () => {
  it("saves the current text when an app update requests draft persistence", () => {
    renderCompose()
    const composer = screen.getByRole("textbox")
    fireEvent.change(composer, { target: { value: "Keep this unsent draft" } })
    window.localStorage.removeItem("syrus.chat.draft.1")

    window.dispatchEvent(new Event(SAVE_DRAFTS_EVENT))

    expect(window.localStorage.getItem("syrus.chat.draft.1")).toBe("Keep this unsent draft")
  })
})

function pendingAction(id: number, label: string, overrides: Partial<ChatPendingAction> = {}): ChatPendingAction {
  return {
    id,
    label,
    detail: null,
    state: "pending",
    action: "test_action",
    action_type: null,
    app_confirm_path: `/pending_actions/${id}/confirm`,
    app_reject_path: `/pending_actions/${id}/reject`,
    app_cancel_path: `/pending_actions/${id}`,
    ...overrides
  }
}

function pendingActionGroup(id: number, label: string): ChatPendingActionGroup {
  return {
    id,
    label,
    state: "pending",
    members: [{ id: id * 10, label: `${label} member`, state: "pending" }],
    app_confirm_path: `/pending_action_groups/${id}/confirm`,
    app_reject_path: `/pending_action_groups/${id}/reject`,
    app_dismiss_path: `/pending_action_groups/${id}`
  }
}

function renderPendingActionCarousel(items: React.ComponentProps<typeof PendingActionCarousel>["items"]) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  const view = render(
    <QueryClientProvider client={client}>
      <MemoryRouter>
        <PendingActionCarousel items={items} queryKey={["chats", "1", ""]} onNotice={() => {}} />
      </MemoryRouter>
    </QueryClientProvider>
  )
  return {
    ...view,
    rerenderItems(nextItems: typeof items) {
      view.rerender(
        <QueryClientProvider client={client}>
          <MemoryRouter>
            <PendingActionCarousel items={nextItems} queryKey={["chats", "1", ""]} onNotice={() => {}} />
          </MemoryRouter>
        </QueryClientProvider>
      )
    }
  }
}

describe("pending action carousel", () => {
  it("shows one standalone or permission action at a time and navigates with labelled arrows", () => {
    renderPendingActionCarousel([
      { key: "action:1", type: "action", action: pendingAction(1, "Deploy service") },
      {
        key: "action:2",
        type: "action",
        action: pendingAction(2, "Authorize production access", { request_kind: "authorization_request", authorization_items: [] })
      }
    ])

    expect(screen.getByText("Deploy service")).toBeInTheDocument()
    expect(screen.queryByText("Authorize production access")).not.toBeInTheDocument()
    expect(screen.getByText("Pending actions · 1 of 2")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Next pending action" }))

    expect(screen.getByText("Authorize production access")).toBeInTheDocument()
    expect(screen.queryByText("Deploy service")).not.toBeInTheDocument()
    expect(screen.getByText("Pending actions · 2 of 2")).toBeInTheDocument()

    fireEvent.keyDown(screen.getByRole("region", { name: "Pending actions" }), { key: "ArrowLeft" })
    expect(screen.getByText("Deploy service")).toBeInTheDocument()
  })

  it("renders groups as one item and supports intentional horizontal swipes", () => {
    renderPendingActionCarousel([
      { key: "group:3", type: "group", group: pendingActionGroup(3, "Land grouped changes") },
      { key: "action:4", type: "action", action: pendingAction(4, "Restart worker") }
    ])
    const carousel = screen.getByRole("region", { name: "Pending actions" })

    fireEvent.touchStart(carousel, { touches: [{ clientX: 180, clientY: 100 }] })
    fireEvent.touchEnd(carousel, { changedTouches: [{ clientX: 110, clientY: 108 }] })
    expect(screen.getByText("Restart worker")).toBeInTheDocument()

    fireEvent.touchStart(carousel, { touches: [{ clientX: 110, clientY: 100 }] })
    fireEvent.touchEnd(carousel, { changedTouches: [{ clientX: 180, clientY: 170 }] })
    expect(screen.getByText("Restart worker")).toBeInTheDocument()
  })

  it("keeps identity across updates and selects the next remaining item when the current one disappears", () => {
    const first = { key: "action:1", type: "action" as const, action: pendingAction(1, "First action") }
    const second = { key: "action:2", type: "action" as const, action: pendingAction(2, "Second action") }
    const third = { key: "action:3", type: "action" as const, action: pendingAction(3, "Third action") }
    const view = renderPendingActionCarousel([first, second, third])
    fireEvent.click(screen.getByRole("button", { name: "Next pending action" }))

    view.rerenderItems([first, { ...second, action: pendingAction(2, "Updated second action") }, third])
    expect(screen.getByText("Updated second action")).toBeInTheDocument()

    view.rerenderItems([first, third])
    expect(screen.getByText("Third action")).toBeInTheDocument()
  })

  it("uses a count instead of carousel navigation for a single item", () => {
    renderPendingActionCarousel([{ key: "action:1", type: "action", action: pendingAction(1, "Only action") }])

    expect(screen.getByText("Only action")).toBeInTheDocument()
    expect(screen.getByText("1 pending action")).toBeInTheDocument()
    expect(screen.queryByText("1 of 1")).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Previous pending action" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Next pending action" })).not.toBeInTheDocument()
  })

  it("keeps an expanded action within the mobile viewport while its carousel controls remain outside the scroll region", () => {
    renderPendingActionCarousel([
      {
        key: "action:1",
        type: "action",
        action: pendingAction(1, "Authorize access", { detail: "Long permission detail. ".repeat(200) })
      }
    ])

    const body = screen.getByTestId("pending-action-carousel-body")
    expect(body).toHaveClass(
      "max-md:max-h-[min(50dvh,calc(var(--chat-visual-viewport-height,100dvh)-12rem))]",
      "max-md:overflow-y-auto",
      "max-md:overscroll-contain"
    )
    expect(screen.getByRole("button", { name: "Collapse pending actions" })).not.toBe(body)
    expect(body).toContainElement(screen.getByText("Long permission detail.", { exact: false }))
  })

  it("collapses the selected card into a one-line summary and restores carousel navigation when expanded", () => {
    renderPendingActionCarousel([
      { key: "action:1", type: "action", action: pendingAction(1, "Deploy service") },
      { key: "action:2", type: "action", action: pendingAction(2, "Restart worker") }
    ])

    const collapse = screen.getByRole("button", { name: "Collapse pending actions" })
    expect(collapse).toHaveAttribute("aria-expanded", "true")
    fireEvent.click(collapse)

    expect(screen.queryByText("Deploy service")).not.toBeInTheDocument()
    expect(screen.getByText("Pending actions · 1 of 2")).toHaveClass("truncate", "whitespace-nowrap")
    expect(screen.queryByRole("button", { name: "Next pending action" })).not.toBeInTheDocument()
    fireEvent.keyDown(screen.getByRole("region", { name: "Pending actions" }), { key: "ArrowRight" })

    const expand = screen.getByRole("button", { name: "Expand pending actions" })
    expect(expand).toHaveAttribute("aria-expanded", "false")
    fireEvent.click(expand)

    expect(screen.getByText("Deploy service")).toBeInTheDocument()
    expect(screen.queryByText("Restart worker")).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Next pending action" })).toBeInTheDocument()
  })
})

describe("Compose repository selection", () => {
  it("invalidates the full chat payload after applying the compact repository patch", async () => {
    vi.stubGlobal(
      "fetch",
      vi.fn(async (input: RequestInfo | URL) => {
        if (String(input) === "/api/v1/app/chats/new") {
          return new Response(JSON.stringify({ repositories: [{ id: 7, slug: "acme/canals" }] }), {
            status: 200,
            headers: { "Content-Type": "application/json" }
          })
        }
        return Response.json({})
      })
    )
    vi.mocked(updateChatRepository).mockResolvedValue({
      message: "Chat repository updated.",
      chat: { id: 1, repository: { id: 7, slug: "acme/canals" } }
    })

    const { client } = renderCompose()
    const repositoryButton = await screen.findByRole("button", { name: "Repository for new chat" })
    await waitFor(() => expect(repositoryButton).toBeEnabled())
    fireEvent.click(repositoryButton)
    fireEvent.click(await screen.findByRole("option", { name: "acme/canals" }))

    await waitFor(() => expect(client.getQueryState(["chats", "1", ""])?.isInvalidated).toBe(true))
    expect(client.getQueryData(["chats", "1", ""])).toMatchObject({ chat: { repository: { id: 7, slug: "acme/canals" } } })
  })
})

describe("Compose coworker mode", () => {
  it("does not render the Coding/Planning selector for a coworker chat", () => {
    const payload = makePayload()
    payload.coding_mode_enabled = true
    payload.chat_capabilities = { mode_selection: false }
    renderCompose(payload)

    expect(screen.queryByRole("button", { name: "Change mode" })).not.toBeInTheDocument()
  })
})

describe("Compose walkthrough recorder errors", () => {
  it("renders the recorder error in the composer attachment error slot", async () => {
    vi.spyOn(walkthroughRecorder, "useWalkthroughRecorder").mockReturnValue({
      state: {
        phase: "error",
        message: "This browser cannot record the screen. Drag a video file in instead."
      },
      elapsed: 0,
      start: vi.fn(),
      stop: vi.fn(),
      annotationAvailable: false,
      annotationHold: false,
      annotationReason: null,
      displaySurface: null,
      drawing: false
    })

    renderCompose()

    expect(await screen.findByText("This browser cannot record the screen. Drag a video file in instead.")).toBeInTheDocument()
  })
})

describe("Compose attachments", () => {
  it("leaves the native picker unfiltered so recognized extensionless files can be selected", async () => {
    renderCompose()

    const input = screen.getByLabelText("Chat attachments")
    expect(input).not.toHaveAttribute("accept")

    fireEvent.change(input, { target: { files: [new File(["FROM ruby"], "Dockerfile", { type: "text/plain" })] } })

    expect(await screen.findByTitle("Dockerfile")).toBeInTheDocument()
    expect(screen.queryByText("Dockerfile is not a supported attachment type.")).not.toBeInTheDocument()
  })

  it("accepts ZIP archives and rejects unsupported archive formats", async () => {
    renderCompose()
    const input = screen.getByLabelText("Chat attachments")

    fireEvent.change(input, { target: { files: [new File(["PK"], "assets.zip", { type: "application/x-zip-compressed" })] } })
    expect(await screen.findByTitle("assets.zip")).toBeInTheDocument()
    expect(screen.queryByText("assets.zip is not a supported attachment type.")).not.toBeInTheDocument()

    fireEvent.change(input, { target: { files: [new File(["MZ"], "setup.exe", { type: "application/octet-stream" })] } })
    expect(await screen.findByText("setup.exe is not a supported attachment type.")).toBeInTheDocument()
  })

  it("replaces an annotated image with a Blob without fetching a data URL", async () => {
    const fetchMock = vi.fn()
    vi.stubGlobal("fetch", fetchMock)
    renderCompose()

    fireEvent.change(screen.getByLabelText("Chat attachments"), {
      target: { files: [new File(["original"], "screen.png", { type: "image/png" })] }
    })
    await screen.findByTitle("screen.png")
    fireEvent.click(screen.getByRole("button", { name: "Annotate screen.png" }))
    fireEvent.click(screen.getByRole("button", { name: "Finish annotation" }))

    await waitFor(() => expect(getDraftAttachments("1")).toMatchObject([{ name: "screen.png", mimeType: "image/png", size: "annotated".length }]))
    const uploaded = vi.mocked(uploadChatAttachment).mock.calls.map(([, file]) => file)
    expect(uploaded).toContainEqual(expect.objectContaining({ name: "screen.png", type: "image/png", size: "annotated".length }))
    for (const file of uploaded) expect(file).toBeInstanceOf(File)
    expect(fetchMock.mock.calls.map(([url]) => String(url))).not.toContainEqual(expect.stringMatching(/^data:/))
  })

  it("keeps the original sendable after replacement failure and recovers on retry with one report", async () => {
    vi.stubGlobal("innerWidth", 390)
    vi.mocked(uploadChatAttachment)
      .mockResolvedValueOnce({ id: 10, name: "screen.png", mime_type: "image/png", size: 8, url: "/original" })
      .mockRejectedValueOnce(new Error("upload failed"))
      .mockResolvedValueOnce({ id: 11, name: "screen.png", mime_type: "image/png", size: 9, url: "/replacement" })
    renderCompose()

    fireEvent.change(screen.getByLabelText("Chat attachments"), {
      target: { files: [new File(["original"], "screen.png", { type: "image/png" })] }
    })
    await screen.findByTitle("screen.png")
    fireEvent.click(screen.getByRole("button", { name: "Annotate screen.png" }))
    fireEvent.click(screen.getByRole("button", { name: "Finish annotation" }))

    expect(await screen.findByRole("alert")).toHaveTextContent("The annotated image could not replace the original attachment.")
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Retry" })).toBeVisible()
    expect(screen.getByRole("button", { name: "Dismiss" })).toBeVisible()
    expect(screen.getByRole("button", { name: "Cancel" })).toBeVisible()
    expect(screen.getByRole("button", { name: "Send message" })).not.toBeDisabled()
    expect(screen.getByTitle("screen.png")).toBeInTheDocument()
    expect(reportHandledError).toHaveBeenCalledTimes(1)
    expect(reportHandledError).toHaveBeenCalledWith(
      expect.any(Error),
      expect.objectContaining({
        surface: "chat_composer",
        operation: "replace_attachment",
        stage: "upload"
      })
    )

    fireEvent.click(screen.getByRole("button", { name: "Retry" }))
    await waitFor(() => expect(screen.queryByRole("alert")).not.toBeInTheDocument())
    await waitFor(() => expect(getDraftAttachments("1")).toMatchObject([{ id: 11, url: "/replacement" }]))
    expect(reportHandledError).toHaveBeenCalledTimes(1)
  })

  it("reports Blob export failure once and retries without invalidating the original", async () => {
    renderCompose()
    fireEvent.change(screen.getByLabelText("Chat attachments"), {
      target: { files: [new File(["original"], "screen.png", { type: "image/png" })] }
    })
    await screen.findByTitle("screen.png")
    fireEvent.click(screen.getByRole("button", { name: "Annotate screen.png" }))
    fireEvent.click(screen.getByRole("button", { name: "Fail export" }))

    expect(await screen.findByRole("alert")).toBeInTheDocument()
    expect(screen.getByRole("dialog")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Retry" })).toBeVisible()
    expect(screen.getByRole("button", { name: "Dismiss" })).toBeVisible()
    expect(screen.getByRole("button", { name: "Cancel" })).toBeVisible()
    expect(screen.getByRole("button", { name: "Send message" })).not.toBeDisabled()
    expect(reportHandledError).toHaveBeenCalledTimes(1)
    expect(reportHandledError).toHaveBeenCalledWith(
      expect.any(Error),
      expect.objectContaining({
        surface: "chat_composer",
        operation: "replace_attachment",
        stage: "blob_export"
      })
    )

    fireEvent.click(screen.getByRole("button", { name: "Retry" }))
    await waitFor(() => expect(screen.queryByRole("alert")).not.toBeInTheDocument())
    await waitFor(() => expect(getDraftAttachments("1")).toMatchObject([{ name: "screen.png", size: "retry".length }]))
    expect(reportHandledError).toHaveBeenCalledTimes(1)
  })

  it("keeps the original sendable when the annotated Blob is oversized", async () => {
    renderCompose()
    fireEvent.change(screen.getByLabelText("Chat attachments"), {
      target: { files: [new File(["original"], "screen.png", { type: "image/png" })] }
    })
    await screen.findByTitle("screen.png")
    fireEvent.click(screen.getByRole("button", { name: "Annotate screen.png" }))
    fireEvent.click(screen.getByRole("button", { name: "Finish oversized annotation" }))

    expect(await screen.findByRole("alert")).toHaveTextContent("Each attachment must be 5 MB or smaller.")
    expect(screen.getByRole("button", { name: "Send message" })).not.toBeDisabled()
    expect(getDraftAttachments("1")).toMatchObject([{ name: "screen.png", size: "original".length }])
    for (const [, file] of vi.mocked(uploadChatAttachment).mock.calls) expect(file.size).toBeLessThanOrEqual(5 * 1024 * 1024)
    expect(reportHandledError).not.toHaveBeenCalled()
  })
})

describe("Compose mention autocomplete", () => {
  it("supports keyboard selection and inserts the selected handle", async () => {
    const fetchMock = vi.fn().mockResolvedValue({
      ok: true,
      status: 200,
      headers: new Headers({ "content-type": "application/json" }),
      json: async () => ({
        mentionables: [
          {
            id: 1,
            handle: "maya",
            display_name: "Maya",
            subtitle: "Researcher",
            kind: "coworker",
            avatar_url: null,
            avatar_key: null,
            accent_hex: "#E5484D",
            add_to_chat: false
          },
          {
            id: "syrus",
            handle: "syrus",
            display_name: "Syrus",
            subtitle: "Engineer",
            kind: "syrus",
            avatar_url: null,
            avatar_key: null,
            accent_hex: "#FBCFD3",
            add_to_chat: false
          }
        ]
      })
    })
    vi.stubGlobal("fetch", fetchMock)

    renderCompose()
    const composer = screen.getByRole("textbox")
    fireEvent.change(composer, { target: { value: "Ask @" } })
    expect(await screen.findByRole("option", { name: /@maya/ })).toBeInTheDocument()
    expect(screen.getByRole("option", { name: /@syrus/ })).toBeInTheDocument()
    fireEvent.keyDown(composer, { key: "ArrowDown" })
    fireEvent.keyDown(composer, { key: "Enter" })

    expect(composer).toHaveValue("Ask @syrus ")
  })

  it("adds an own coworker to the roster before inserting it", async () => {
    const requests: Array<{ path: string; method?: string }> = []
    vi.stubGlobal(
      "fetch",
      vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
        const path = String(input)
        requests.push({ path, method: init?.method })
        return {
          ok: true,
          status: init?.method === "POST" ? 201 : 200,
          headers: new Headers({ "content-type": "application/json" }),
          json: async () =>
            init?.method === "POST"
              ? { agent: { id: 7 } }
              : {
                  mentionables: [
                    {
                      id: 7,
                      handle: "maya",
                      display_name: "Maya",
                      subtitle: "Researcher",
                      kind: "coworker",
                      avatar_url: null,
                      avatar_key: null,
                      accent_hex: "#FBCFD3",
                      add_to_chat: true
                    }
                  ]
                }
        } as Response
      })
    )

    renderCompose()
    const composer = screen.getByRole("textbox")
    fireEvent.change(composer, { target: { value: "Ask @" } })
    fireEvent.click(await screen.findByRole("option", { name: /@maya/ }))

    expect(await screen.findByRole("textbox")).toHaveValue("Ask @maya ")
    expect(requests).toContainEqual({ path: expect.stringContaining("/chats/1/agents/7"), method: "POST" })
  })
})

describe("Composer Actions", () => {
  function draftActions(text = "Keep together") {
    const harness = actionHarness({ source: "browser", commands: () => [] })
    onTestFinished(harness.dispose)
    const store = vi.spyOn(actionScope, "useActionContext").mockReturnValue(harness.context)
    onTestFinished(() => store.mockRestore())
    const requests = vi.spyOn(api, "postJson").mockResolvedValue({ rows: [{ key: "queue" }, { key: "schedule" }] })
    onTestFinished(() => requests.mockRestore())
    renderCompose()
    const field = screen.getByRole("textbox")
    fireEvent.change(field, { target: { value: text } })
    const picker = screen.getByLabelText("Chat attachments")
    function upload(name: string, id: number) {
      let finish!: () => void
      vi.mocked(uploadChatAttachment).mockImplementationOnce(
        () =>
          new Promise((resolve) => {
            finish = () => resolve({ id, name, mime_type: "text/plain", size: 1, url: "/file/" + id })
          })
      )
      fireEvent.change(picker, { target: { files: [new File(["a"], name, { type: "text/plain" })] } })
      return async () => {
        await act(async () => finish())
        await screen.findByTitle(name)
      }
    }
    const row = async (id: number) => (await harness.search()).find((item) => item.inventory.includes(id))!
    return { ...harness, row, upload, requests, field }
  }

  it("waits for every pending upload before queuing the complete draft", async () => {
    const { client, row, upload, requests } = draftActions()
    const stale = client.prepare(await row(75))!
    const first = upload("first.txt", 101)
    const second = upload("second.txt", 102)
    expect(await stale.execute()).toBeUndefined()
    for (const id of [75, 76]) {
      const blocked = await row(id)
      expect(blocked.disabled).toMatch(/upload/i)
      expect(client.prepare(blocked)).toBeUndefined()
    }
    await first()
    expect((await row(75)).disabled).toMatch(/upload/i)
    await second()
    await act(async () => {
      await client.prepare(await row(75))!.execute()
    })
    requests.mockResolvedValueOnce(makePayload())
    fireEvent.click(within(screen.getByRole("dialog")).getByRole("button", { name: "Queue message" }))
    await waitFor(() =>
      expect(requests).toHaveBeenCalledWith(
        "/api/v1/app/chats/1/queued_messages",
        expect.objectContaining({ chat_message: { text: "Keep together", attachments: [{ id: 101 }, { id: 102 }] } })
      )
    )
  })

  it("rechecks pending and completed media in an open schedule form", async () => {
    const { client, row, upload, requests, field } = draftActions()
    await act(async () => {
      await client.prepare(await row(76))!.execute()
    })
    const modal = within(screen.getByRole("dialog"))
    fireEvent.change(modal.getByLabelText("Time"), { target: { value: "in 1 hour" } })
    const submit = modal.getByRole("button", { name: "Schedule" })
    const finish = upload("late.txt", 42)
    expect(submit).toBeDisabled()
    expect(modal.getByRole("alert")).toHaveTextContent(/upload/i)
    await finish()
    expect(submit).toBeDisabled()
    expect(modal.getByRole("alert")).toHaveTextContent(/text only/i)
    fireEvent.submit(submit.closest("form")!)
    expect(requests).not.toHaveBeenCalledWith("/api/v1/app/chats/1/scheduled_messages", expect.anything())
    fireEvent.click(modal.getByText("Cancel"))
    expect(field).toHaveValue("Keep together")
    expect(screen.getByTitle("late.txt")).toBeInTheDocument()
  })

  it.each([
    ["note.txt", "text/plain"],
    ["demo.mp4", "video/mp4"]
  ])("blocks scheduling without splitting off %s", async (name, type) => {
    const { client, field, row } = draftActions()
    const schedule = () => row(76)
    const duration = vi.spyOn(video, "measureVideoDuration").mockResolvedValue(5)
    onTestFinished(() => duration.mockRestore())
    const prepared = client.prepare(await schedule())!
    fireEvent.change(screen.getByLabelText("Chat attachments"), { target: { files: [new File(["media"], name, { type })] } })
    if (type.startsWith("video")) await screen.findByText(name)
    else await screen.findByTitle(name)
    expect(await prepared.execute()).toBeUndefined()
    const blocked = await schedule()
    expect(blocked.disabled).toMatch(/text only/i)
    expect(client.prepare(blocked)).toBeUndefined()
    expect(screen.queryByRole("dialog")).toBeNull()
    expect(field).toHaveValue("Keep together")
  })

  it("keeps the draft on upload failure and allows queueing after a successful retry", async () => {
    const { row, upload, field } = draftActions()
    vi.mocked(uploadChatAttachment).mockRejectedValueOnce(new Error("Upload failed"))
    fireEvent.change(screen.getByLabelText("Chat attachments"), { target: { files: [new File(["a"], "retry.txt", { type: "text/plain" })] } })
    const error = await screen.findByText("Unable to read the selected attachment.")
    for (const id of [75, 76]) expect((await row(id)).disabled).toBe(error.textContent)
    expect(field).toHaveValue("Keep together")
    const retry = upload("retry.txt", 42)
    await retry()
    expect((await row(75)).disabled).toBeUndefined()
    expect((await row(76)).disabled).toMatch(/text only/i)
  })

  it("holds queue and schedule while a walkthrough is being measured", async () => {
    const { row } = draftActions()
    let measured!: (seconds: number) => void
    const duration = vi.spyOn(video, "measureVideoDuration").mockReturnValue(
      new Promise<number>((resolve) => {
        measured = resolve
      })
    )
    onTestFinished(() => duration.mockRestore())
    fireEvent.change(screen.getByLabelText("Chat attachments"), { target: { files: [new File(["video"], "demo.mp4", { type: "video/mp4" })] } })
    for (const id of [75, 76]) expect((await row(id)).disabled).toMatch(/video preparation/i)
    await act(async () => measured(5))
    expect((await row(76)).disabled).toMatch(/text only/i)
  })

  it("keeps a newer composer draft when the schedule form is stale", async () => {
    const { client, row, field } = draftActions()
    await act(async () => {
      await client.prepare(await row(76))!.execute()
    })
    fireEvent.change(field, { target: { value: "New draft" } })
    const modal = within(screen.getByRole("dialog"))
    expect(modal.getByRole("alert")).toHaveTextContent(/draft changed/i)
    expect(modal.getByRole("button", { name: "Schedule" })).toBeDisabled()
    fireEvent.click(modal.getByText("Cancel"))
    expect(field).toHaveValue("New draft")
  })

  async function pendingSchedule() {
    const { client, row, requests, field, upload } = draftActions("Original draft")
    await act(async () => {
      await client.prepare(await row(76))!.execute()
    })
    const dialog = screen.getByRole("dialog")
    const modal = within(dialog)
    fireEvent.change(modal.getByLabelText("Time"), { target: { value: "in 1 hour" } })
    let finish!: () => void
    let fail!: () => void
    requests.mockImplementationOnce(
      () =>
        new Promise((resolve, reject) => {
          fail = () => reject(new Error("Schedule unavailable"))
          finish = () => resolve({ fire_at: new Date(Date.now() + 3600000).toISOString() })
        })
    )
    fireEvent.click(modal.getByRole("button", { name: "Schedule" }))
    await waitFor(() => expect(modal.getByText("Cancel")).toBeDisabled())
    return {
      field,
      dialog,
      upload,
      fail,
      complete: async () => {
        await act(async () => finish())
        await waitFor(() => expect(dialog).not.toBeInTheDocument())
      }
    }
  }

  it("keeps the schedule dialog open through Escape and backdrop clicks while saving", async () => {
    const { dialog, field, complete } = await pendingSchedule()
    fireEvent.keyDown(document, { key: "Escape" })
    expect(dialog).toBeInTheDocument()
    fireEvent.click(screen.getByRole("presentation"))
    expect(dialog).toBeInTheDocument()
    await complete()
    expect(field).toHaveValue("")
    expect(localStorage.getItem("syrus.chat.draft.1")).toBeNull()
  })

  it("allows Escape again after scheduling fails and keeps the draft", async () => {
    const { dialog, field, fail } = await pendingSchedule()
    const modal = within(dialog)
    expect(modal.getByLabelText("Time")).toBeDisabled()
    expect(modal.getByDisplayValue("Original draft")).toBeDisabled()
    await act(async () => fail())
    await waitFor(() => expect(modal.getByText("Cancel")).toBeEnabled())
    expect(modal.getByDisplayValue("Original draft")).toBeEnabled()
    fireEvent.keyDown(document, { key: "Escape" })
    expect(dialog).not.toBeInTheDocument()
    expect(field).toHaveValue("Original draft")
  })

  it("keeps a replacement draft even when its text matches the submitted one", async () => {
    const { field, complete } = await pendingSchedule()
    fireEvent.change(field, { target: { value: "" } })
    fireEvent.change(field, { target: { value: "Original draft" } })
    await complete()
    expect(field).toHaveValue("Original draft")
    expect(localStorage.getItem("syrus.chat.draft.1")).toBe("Original draft")
  })

  it("preserves newer composer text and its saved copy when scheduling finishes", async () => {
    const { field, complete } = await pendingSchedule()
    fireEvent.change(field, { target: { value: "Next message" } })
    await complete()
    expect(field).toHaveValue("Next message")
    expect(localStorage.getItem("syrus.chat.draft.1")).toBe("Next message")
  })

  it("preserves the complete draft when a file arrives during schedule submission", async () => {
    const { field, upload, complete } = await pendingSchedule()
    await upload("later.txt", 88)()
    await complete()
    expect(field).toHaveValue("Original draft")
    expect(screen.getByTitle("later.txt")).toBeInTheDocument()
    expect(localStorage.getItem("syrus.chat.draft.1")).toBe("Original draft")
  })

  it("schedules a text draft after the user chooses a time", async () => {
    const { client, field, row, requests } = draftActions("Check progress")
    await act(async () => {
      await client.prepare(await row(76))!.execute()
    })
    const modal = within(screen.getByRole("dialog"))
    fireEvent.change(modal.getByLabelText("Time"), { target: { value: "in 1 hour" } })
    requests.mockResolvedValueOnce({ fire_at: new Date(Date.now() + 3600000).toISOString() })
    fireEvent.click(modal.getByRole("button", { name: "Schedule" }))
    await waitFor(() => expect(field).toHaveValue(""))
    expect(requests).toHaveBeenCalledWith("/api/v1/app/chats/1/scheduled_messages", {
      scheduled_message: { body: "Check progress", fire_at: expect.any(String) }
    })
  })

  it("focuses, opens the native picker and preserves a draft on schedule and queue cancellation", async () => {
    const harness = actionHarness({ source: "browser", commands: () => [] })
    onTestFinished(harness.dispose)
    const store = vi.spyOn(actionScope, "useActionContext").mockReturnValue(harness.context)
    onTestFinished(() => store.mockRestore())
    const requests = vi.spyOn(api, "postJson").mockResolvedValue({ rows: [{ key: "queue" }, { key: "schedule" }, { key: "addNote" }] })
    onTestFinished(() => requests.mockRestore())
    const pick = vi.spyOn(HTMLInputElement.prototype, "click").mockImplementation(() => {})
    onTestFinished(() => pick.mockRestore())
    renderCompose()
    async function prepare(id: number) {
      const row = (await harness.search()).find((r) => r.inventory.includes(id))
      if (!row) throw new Error("Missing composer action " + id)
      return harness.client.prepare(row)!
    }
    const field = screen.getByRole("textbox")
    await (await prepare(72)).execute()
    expect(document.activeElement).toBe(field)
    await (await prepare(73)).execute()
    expect(pick.mock.instances).toContain(screen.getByLabelText("Chat attachments"))
    expect((await harness.search()).flatMap((row) => row.inventory)).not.toContain(74)
    fireEvent.change(field, { target: { value: "First draft" } })
    const stale = await prepare(75)
    fireEvent.change(field, { target: { value: "Keep my draft" } })
    expect(await stale.execute()).toBeUndefined()
    for (const id of [75, 76, 79]) {
      const action = await prepare(id)
      await act(async () => {
        await action.execute()
      })
      const modal = screen.getByRole("dialog")
      if (id === 75) expect(modal).toHaveTextContent("Keep my draft")
      if (id === 76) expect(within(modal).getByDisplayValue("Keep my draft")).toBeInTheDocument()
      fireEvent.click(within(modal).getByText("Cancel"))
      expect(field).toHaveValue("Keep my draft")
    }
    const queue = await prepare(75)
    await act(async () => {
      await queue.execute()
    })
    requests.mockResolvedValueOnce(makePayload())
    fireEvent.click(within(screen.getByRole("dialog")).getByRole("button", { name: "Queue message" }))
    await waitFor(() =>
      expect(requests.mock.calls).toContainEqual([
        "/api/v1/app/chats/1/queued_messages",
        expect.objectContaining({ chat_message: expect.objectContaining({ text: "Keep my draft" }) })
      ])
    )
    expect(field).toHaveValue("")
  })
})
