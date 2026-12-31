import { jsonRequestBody } from "../../../spec/support/jsonRequestBody"
import { jsonResponse } from "../testSupport"
import tailwindConfigSource from "../../../config/tailwind.config.js?raw"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { Link, MemoryRouter, Route, Routes, useLocation } from "react-router-dom"
import { ChatRoute, chatQueryKey, contextFindSurface } from "./Chat"
import { Compose } from "./chat/Compose"
import { MobileChatHeaderContext, type MobileChatHeaderControls } from "./chat/MobileChatHeaderContext"
import {
  CHAT_WORKSPACE_DEFAULT_WIDTH,
  CHAT_WORKSPACE_MAX_WIDTH,
  CHAT_WORKSPACE_MIN_WIDTH,
  CHAT_WORKSPACE_SPLIT_MIN_WIDTH,
  CHAT_WORKSPACE_WIDTH_KEY
} from "./chat/constants"
import { ConnectionContext } from "../lib/connectionContext"
import { applyAppEvent } from "../lib/appEvents"
import { getStartingPhrase } from "./chat/streamChrome"
import { shouldAnimateMessageEntrance } from "./chat/MessageCards"
import { numericArg } from "./chat/utils"
import { storedWorkspaceCollapsed, storedWorkspaceTab, workspaceTabLabel, mobileChatTabLabel, type WorkspaceTab } from "./chat/workspaceTabs"
import { renderChatMessages } from "./chat/streamBuilders"
import { asExcalidrawElements, VALID_EXCALIDRAW_TYPES } from "./chat/whiteboardScene"
import { __resetDraftAttachmentsForTests, getDraftAttachments, setDraftAttachments } from "./chat/attachmentDraftStore"
import { __resetInFlightComposerDraftsForTests } from "./chat/inFlightComposerDraftStore"
import { setSlugReferenceRegistryForTests, type SlugReferenceRegistryEntry } from "../lib/slugReferenceRegistry"
import type { ChatPayload } from "../api/chats"

const actionCableSubscriptions: Array<{
  params: Record<string, string | number>
  mixin: { connected?: () => void; received: (data: unknown) => void }
  perform: ReturnType<typeof vi.fn>
  unsubscribe: ReturnType<typeof vi.fn>
}> = []
const dictationBatchRequests: FakeDictationXMLHttpRequest[] = []

vi.mock("@rails/actioncable", () => ({
  createConsumer: () => ({
    subscriptions: {
      create: (params: Record<string, string | number>, mixin: { connected?: () => void; received: (data: unknown) => void }) => {
        const perform = vi.fn()
        const unsubscribe = vi.fn()
        actionCableSubscriptions.push({ params, mixin, perform, unsubscribe })
        return { perform, unsubscribe }
      }
    }
  })
}))

function chatUpdates(calls: Parameters<typeof fetch>[], field: string) {
  return calls
    .filter(([path, init]) => String(path) === "/api/v1/app/chats/8" && init?.method === "PATCH")
    .map(([, init]) => JSON.parse(String(init?.body)).chat)
    .filter((chat) => chat && field in chat)
}

function mockFetchWithUploads(respond: typeof fetch) {
  return vi.spyOn(window, "fetch").mockImplementation((input, init) => {
    if (String(input) !== "/api/v1/app/chats/8/attachments" || init?.method !== "POST") return respond(input, init)
    const file = init.body instanceof FormData && init.body.get("file")
    if (!(file instanceof File)) return Promise.resolve(jsonResponse({}, 422))
    return Promise.resolve(
      jsonResponse({
        id: 991,
        name: file.name,
        mime_type: file.type || "application/octet-stream",
        size: file.size,
        url: "/api/v1/app/chats/8/attachments/991/file"
      })
    )
  })
}

function registryEntry(overrides: Partial<SlugReferenceRegistryEntry> & Pick<SlugReferenceRegistryEntry, "prefix" | "type">): SlugReferenceRegistryEntry {
  return {
    displayLabel: overrides.prefix,
    copyable: true,
    linkable: true,
    previewAvailable: true,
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
  setSlugReferenceRegistryForTests([
    registryEntry({ prefix: "JOB", type: "job", hrefTemplate: "/jobs/JOB-:id" }),
    registryEntry({ prefix: "EPIC", type: "epic", hrefTemplate: "/epics/EPIC-:id" }),
    registryEntry({ prefix: "CHAT", type: "chat", linkable: false, hrefTemplate: null }),
    registryEntry({ prefix: "DOC", type: "design_doc", hrefTemplate: "/design_docs/:id" })
  ])
})

afterEach(() => {
  actionCableSubscriptions.length = 0
  dictationBatchRequests.length = 0
  setSlugReferenceRegistryForTests(null)
  vi.unstubAllGlobals()
  __resetDraftAttachmentsForTests()
  __resetInFlightComposerDraftsForTests()
  window.history.replaceState({}, "", "/")
})

// ChatRoute always opens a resource-scoped ChatChannel subscription (see
// subscribeToChatResourceEvents) alongside whatever dictation streaming
// subscription a given test triggers, so tests that need the dictation
// subscription specifically must filter it out rather than assume it's the
// only (or first) entry in actionCableSubscriptions.
function dictationSubscription() {
  return actionCableSubscriptions.find((subscription) => subscription.params.channel !== "ChatChannel")
}

describe("storedWorkspaceCollapsed", () => {
  beforeEach(() => {
    window.localStorage.clear()
  })

  it("defaults to collapsed when the preference is absent", () => {
    expect(storedWorkspaceCollapsed()).toBe(true)
  })

  it("returns the stored boolean preference", () => {
    window.localStorage.setItem("syrus.chat.workspace.collapsed", "false")
    expect(storedWorkspaceCollapsed()).toBe(false)

    window.localStorage.setItem("syrus.chat.workspace.collapsed", "true")
    expect(storedWorkspaceCollapsed()).toBe(true)
  })
})

describe("chat payload recent chats compatibility", () => {
  it.each([
    ["absent", undefined],
    ["malformed", { id: 8 }]
  ])("renders a directly opened chat when recent_chats is %s", async (_label, recentChats) => {
    const browserError = vi.fn()
    window.addEventListener("error", browserError)
    mockChatRouteFetch(chatPayload({}, { recent_chats: recentChats }))

    renderRoute()

    expect(await screen.findByText("Discuss aqueducts.")).toBeInTheDocument()
    expect(browserError).not.toHaveBeenCalled()
    window.removeEventListener("error", browserError)
  })

  it.each([
    ["empty", []],
    ["populated", [{ id: 8, title: "Aqueduct planning", title_pending: false }]]
  ])("renders with a %s recent_chats collection", async (_label, recentChats) => {
    mockChatRouteFetch(chatPayload({}, { recent_chats: recentChats }))

    renderRoute()

    expect(await screen.findByText("Discuss aqueducts.")).toBeInTheDocument()
  })

  it("survives client-side navigation to a chat whose recent_chats field is absent", async () => {
    const firstChat = chatPayload()
    const secondChat = chatPayload({ chat: { id: 9, title: "Canal planning" }, messages: [] }, { recent_chats: undefined })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path.endsWith("/mark_read") && init?.method === "PATCH") return Promise.resolve(new Response(null, { status: 204 }))
      return Promise.resolve(jsonResponse(path === "/api/v1/app/chats/9" ? secondChat : firstChat))
    })

    renderRouteWithChatSwitch()
    await screen.findByText("Discuss aqueducts.")
    fireEvent.click(screen.getByRole("link", { name: "Open canal chat" }))

    expect(await screen.findByPlaceholderText("Ask about this repository...")).toBeInTheDocument()
  })

  it("never renders the previous chat's messages while another chat loads", async () => {
    const firstChat = chatPayload()
    const secondChat = chatPayload({ chat: { id: 9, title: "Canal planning" }, messages: [] }, { recent_chats: undefined })
    let releaseSecond: (() => void) | undefined
    const gate = new Promise<void>((resolve) => {
      releaseSecond = resolve
    })
    vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      const path = String(input)
      if (path.endsWith("/mark_read") && init?.method === "PATCH") return new Response(null, { status: 204 })
      if (path === "/api/v1/app/chats/9") {
        await gate
        return jsonResponse(secondChat)
      }
      return jsonResponse(firstChat)
    })

    renderRouteWithChatSwitch()
    await screen.findByText("Discuss aqueducts.")
    fireEvent.click(screen.getByRole("link", { name: "Open canal chat" }))

    expect(screen.queryByText("Discuss aqueducts.")).not.toBeInTheDocument()
    await act(async () => {
      releaseSecond?.()
    })
    expect(await screen.findByPlaceholderText("Ask about this repository...")).toBeInTheDocument()
    expect(screen.queryByText("Discuss aqueducts.")).not.toBeInTheDocument()
  })

  it("survives a skewed cached payload while refresh initializes", async () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(chatQueryKey("8", ""), chatPayload({}, { recent_chats: undefined }))
    mockChatRouteFetch(chatPayload())

    renderRoute("/app-shell/chats/8", queryClient)

    expect(await screen.findByText("Discuss aqueducts.")).toBeInTheDocument()
  })
})

describe("storedWorkspaceTab", () => {
  beforeEach(() => {
    window.localStorage.clear()
  })

  it("returns null when no preference is stored", () => {
    expect(storedWorkspaceTab()).toBeNull()
  })

  it("returns a stored fixed core tab", () => {
    window.localStorage.setItem("syrus.chat.workspace.tab", "media")
    expect(storedWorkspaceTab()).toBe("media")
  })

  it("returns a stored plugin tab, e.g. the whiteboard, so it survives a reload", () => {
    window.localStorage.setItem("syrus.chat.workspace.tab", "plugin:whiteboard.canvas")
    expect(storedWorkspaceTab()).toBe("plugin:whiteboard.canvas")
  })

  it("discards an unrecognized stored value", () => {
    window.localStorage.setItem("syrus.chat.workspace.tab", "not-a-real-tab")
    expect(storedWorkspaceTab()).toBeNull()
  })
})

describe("contextFindSurface", () => {
  it("keeps chat active in desktop split view after transcript interaction", () => {
    expect(
      contextFindSurface({
        activeSurface: "chat",
        isDesktop: true,
        panelCollapsed: false,
        showMobileChatColumn: true
      })
    ).toBe("chat")
  })

  it("uses workspace in desktop split view after workspace interaction", () => {
    expect(
      contextFindSurface({
        activeSurface: "workspace",
        isDesktop: true,
        panelCollapsed: false,
        showMobileChatColumn: true
      })
    ).toBe("workspace")
  })

  it("uses the visible mobile surface", () => {
    expect(
      contextFindSurface({
        activeSurface: "chat",
        isDesktop: false,
        panelCollapsed: false,
        showMobileChatColumn: false
      })
    ).toBe("workspace")
  })
})

describe("chat context find", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("finds visible transcript text even when scoped FTS returns no rows", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path.startsWith("/api/v1/app/chats/search/messages")) {
        return Promise.resolve(jsonResponse({ matches: [] }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [
              {
                type: "message",
                id: 9,
                role: "assistant",
                tool_name: null,
                content: { text: "The seeded preview transcript is visible." },
                text: "The seeded preview transcript is visible.",
                bookmarkable: true
              }
            ]
          })
        )
      )
    })

    renderRoute()

    expect(await screen.findByText("The seeded preview transcript is visible.")).toBeInTheDocument()
    fireEvent.keyDown(window, { key: "f", ctrlKey: true })
    fireEvent.change(screen.getByRole("searchbox", { name: "Find" }), { target: { value: "preview" } })

    expect(screen.getByText("1/1")).toBeInTheDocument()
    expect(screen.getByText("preview", { selector: "mark[data-search-highlight]" })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Close find" }))
    expect(screen.queryByText("preview", { selector: "mark[data-search-highlight]" })).not.toBeInTheDocument()
  })

  it("keeps the selected match when chat messages update without changing find match ids", async () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const payload = chatPayload({
      messages: [
        {
          type: "message",
          id: 9,
          role: "assistant",
          tool_name: null,
          content: { text: "Preview the initial route." },
          text: "Preview the initial route.",
          bookmarkable: true
        },
        {
          type: "message",
          id: 10,
          role: "assistant",
          tool_name: null,
          content: { text: "Preview the alternate route." },
          text: "Preview the alternate route.",
          bookmarkable: true
        }
      ]
    })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path.startsWith("/api/v1/app/chats/search/messages")) {
        return Promise.resolve(jsonResponse({ matches: [] }))
      }

      return Promise.resolve(jsonResponse(payload))
    })

    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={["/app-shell/chats/8"]}>
          <Routes>
            <Route element={<ChatRoute />} path="/app-shell/chats/:id" />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    )

    await screen.findByText("Preview the alternate route.")
    const firstScroll = vi.fn()
    const secondScroll = vi.fn()
    Object.defineProperty(document.getElementById("message-9"), "scrollIntoView", {
      configurable: true,
      value: firstScroll
    })
    Object.defineProperty(document.getElementById("message-10"), "scrollIntoView", {
      configurable: true,
      value: secondScroll
    })

    fireEvent.keyDown(window, { key: "f", ctrlKey: true })
    fireEvent.change(screen.getByRole("searchbox", { name: "Find" }), { target: { value: "preview" } })

    await waitFor(() => expect(firstScroll).toHaveBeenCalledTimes(1))
    fireEvent.click(screen.getByRole("button", { name: "Next match" }))

    await waitFor(() => expect(secondScroll).toHaveBeenCalledTimes(1))
    expect(screen.getByText("2/2")).toBeInTheDocument()

    act(() => {
      queryClient.setQueryData(chatQueryKey("8", ""), {
        ...payload,
        messages: [
          ...payload.messages,
          {
            type: "message",
            id: 11,
            role: "assistant",
            tool_name: null,
            content: { text: "A fresh stream update arrives." },
            text: "A fresh stream update arrives.",
            bookmarkable: true
          }
        ]
      })
    })

    expect(await screen.findByText("A fresh stream update arrives.")).toBeInTheDocument()
    expect(screen.getByText("2/2")).toBeInTheDocument()
    expect(firstScroll).toHaveBeenCalledTimes(1)
    expect(secondScroll).toHaveBeenCalledTimes(1)
  })

  it("clears the chat find query on close so later message updates do not jump to a hidden match", async () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const payload = chatPayload({
      messages: [
        {
          type: "message",
          id: 9,
          role: "assistant",
          tool_name: null,
          content: { text: "Preview the initial route." },
          text: "Preview the initial route.",
          bookmarkable: true
        }
      ]
    })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path.startsWith("/api/v1/app/chats/search/messages")) {
        return Promise.resolve(jsonResponse({ matches: [] }))
      }

      return Promise.resolve(jsonResponse(payload))
    })

    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={["/app-shell/chats/8"]}>
          <Routes>
            <Route element={<ChatRoute />} path="/app-shell/chats/:id" />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    )

    await screen.findByText("Preview the initial route.")
    const scrollIntoView = vi.fn()
    Object.defineProperty(document.getElementById("message-9"), "scrollIntoView", {
      configurable: true,
      value: scrollIntoView
    })

    fireEvent.keyDown(window, { key: "f", ctrlKey: true })
    fireEvent.change(screen.getByRole("searchbox", { name: "Find" }), { target: { value: "preview" } })
    await waitFor(() => expect(scrollIntoView).toHaveBeenCalledTimes(1))

    fireEvent.click(screen.getByRole("button", { name: "Close find" }))
    expect(screen.queryByRole("searchbox", { name: "Find" })).not.toBeInTheDocument()

    act(() => {
      queryClient.setQueryData(chatQueryKey("8", ""), {
        ...payload,
        messages: [
          ...payload.messages,
          {
            type: "message",
            id: 11,
            role: "assistant",
            tool_name: null,
            content: { text: "A fresh stream update arrives." },
            text: "A fresh stream update arrives.",
            bookmarkable: true
          }
        ]
      })
    })

    expect(await screen.findByText("A fresh stream update arrives.")).toBeInTheDocument()
    expect(scrollIntoView).toHaveBeenCalledTimes(1)

    fireEvent.keyDown(window, { key: "f", ctrlKey: true })
    expect(screen.getByRole("searchbox", { name: "Find" })).toHaveValue("")
  })

  it("hides the desktop token overlay while the transcript find bar is open", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path.startsWith("/api/v1/app/chats/search/messages")) {
        return Promise.resolve(jsonResponse({ matches: [] }))
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()

    expect(await screen.findByText("Discuss aqueducts.")).toBeInTheDocument()
    expect(screen.getByText(/Tokens:/)).toBeInTheDocument()

    fireEvent.keyDown(window, { key: "f", ctrlKey: true })

    expect(screen.getByRole("searchbox", { name: "Find" })).toBeInTheDocument()
    expect(screen.queryByText(/Tokens:/)).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Close find" }))

    expect(screen.getByText(/Tokens:/)).toBeInTheDocument()
  })

  it("hides the mobile token summary while the transcript find bar is open", async () => {
    mockMobileViewport()
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path.startsWith("/api/v1/app/chats/search/messages")) {
        return Promise.resolve(jsonResponse({ matches: [] }))
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRouteWithMobileChromeContext({ topInset: 44 })

    expect(await screen.findByText("Discuss aqueducts.")).toBeInTheDocument()
    expect(screen.getByRole("navigation", { name: "Chat mobile tabs" })).toBeInTheDocument()
    expect(screen.getByText(/Tokens:/)).toBeInTheDocument()
    expect(screen.getByTestId("chat-message-stream")).toHaveStyle({ paddingTop: "var(--mobile-chat-stream-top-breathing-room,1rem)" })

    fireEvent.keyDown(window, { key: "f", ctrlKey: true })

    expect(screen.getByRole("searchbox", { name: "Find" })).toBeInTheDocument()
    expect(screen.queryByText(/Tokens:/)).not.toBeInTheDocument()
    expect(screen.getByTestId("chat-context-find-bar")).toHaveStyle({ paddingTop: "var(--mobile-chat-stream-top-breathing-room,1rem)" })
    expect(screen.getByTestId("chat-message-stream")).not.toHaveStyle({ paddingTop: "var(--mobile-chat-stream-top-breathing-room,1rem)" })

    fireEvent.click(screen.getByRole("button", { name: "Close find" }))

    expect(screen.getByText(/Tokens:/)).toBeInTheDocument()
    expect(screen.queryByTestId("chat-context-find-bar")).not.toBeInTheDocument()
    expect(screen.getByTestId("chat-message-stream")).toHaveStyle({ paddingTop: "var(--mobile-chat-stream-top-breathing-room,1rem)" })
  })
})

describe("workspaceTabLabel", () => {
  const mockT = (key: string) => `T:${key}`

  it("maps each workspace tab to its translation key", () => {
    expect(workspaceTabLabel("media", mockT)).toBe("T:tab_media")
    expect(workspaceTabLabel("files", mockT)).toBe("T:tab_files")
    expect(workspaceTabLabel("diff", mockT)).toBe("T:tab_diff")
    expect(workspaceTabLabel("jobs", mockT)).toBe("T:tab_jobs")
  })

  it("resolves a plugin tab's label_key against the plugin's own namespace", () => {
    const pluginTabs = [{ id: "my_plugin.status", label: "Status", label_key: "my_plugin:tab_status", component: "my_plugin/Status", order: 0 }]

    expect(workspaceTabLabel("plugin:my_plugin.status" as WorkspaceTab, mockT, [], pluginTabs)).toBe("T:my_plugin:tab_status")
  })

  it("falls back to the tab's plain label when it has no label_key", () => {
    const pluginTabs = [{ id: "my_plugin.status", label: "Status", label_key: null, component: "my_plugin/Status", order: 0 }]

    expect(workspaceTabLabel("plugin:my_plugin.status" as WorkspaceTab, mockT, [], pluginTabs)).toBe("Status")
  })

  it("falls back to tab_plugin when the plugin tab is unknown", () => {
    expect(workspaceTabLabel("plugin:missing.tab" as WorkspaceTab, mockT)).toBe("T:tab_plugin")
  })
})

describe("mobileChatTabLabel", () => {
  const mockT = (key: string) => `T:${key}`

  it("uses tab_chat for the chat tab", () => {
    expect(mobileChatTabLabel("chat", mockT)).toBe("T:tab_chat")
  })

  it("delegates to workspaceTabLabel for workspace tabs", () => {
    expect(mobileChatTabLabel("jobs", mockT)).toBe("T:tab_jobs")
  })

  it("delegates to workspaceTabLabel for plugin tabs, passing pluginTabs through", () => {
    const pluginTabs = [{ id: "my_plugin.status", label: "Status", label_key: null, component: "my_plugin/Status", order: 0 }]

    expect(mobileChatTabLabel("plugin:my_plugin.status" as WorkspaceTab, mockT, [], pluginTabs)).toBe("Status")
  })
})

describe("numericArg", () => {
  it("accepts bare IDs and JOB-prefixed IDs", () => {
    expect(numericArg("123")).toBe("123")
    expect(numericArg("JOB-123")).toBe("123")
    expect(numericArg("job-123")).toBe("123")
    expect(numericArg("EPIC-123")).toBeNull()
  })
})

describe("asExcalidrawElements", () => {
  it("filters out elements with an unknown type", () => {
    const elements = [
      { id: "r1", type: "rectangle" },
      { id: "s1", type: "sticky" },
      { id: "t1", type: "text" },
      { id: "u1", type: "unknown-future-type" }
    ]

    const result = asExcalidrawElements(elements)
    const ids = (result as unknown as Array<{ id: string }>).map((el) => el.id)

    expect(ids).toContain("r1")
    expect(ids).toContain("t1")
    expect(ids).not.toContain("s1")
    expect(ids).not.toContain("u1")
  })

  it("passes through all valid Excalidraw types", () => {
    const validTypes = [...VALID_EXCALIDRAW_TYPES]
    const elements = validTypes.map((type, i) => ({ id: `el-${i}`, type }))

    const result = asExcalidrawElements(elements)

    expect(result).toMatchObject(elements)
  })

  it("returns an empty array for an empty input", () => {
    expect(asExcalidrawElements([])).toEqual([])
  })
})

describe("getStartingPhrase", () => {
  afterEach(() => {
    vi.useRealTimers()
  })

  it("returns the Ides of March phrase on March 15", () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date(2026, 2, 15))
    expect(getStartingPhrase()).toEqual({ latin: "Cave, Idus Martias.", english: "Beware the Ides of March." })
  })

  it("returns Accingitur on March 14", () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date(2026, 2, 14))
    expect(getStartingPhrase()).toEqual({ latin: "Accingitur", english: "girding itself" })
  })

  it("returns Accingitur on March 16", () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date(2026, 2, 16))
    expect(getStartingPhrase()).toEqual({ latin: "Accingitur", english: "girding itself" })
  })
})

describe("ChatWorkspace panel collapse", () => {
  beforeEach(() => {
    window.localStorage.clear()
    window.localStorage.setItem("syrus.chat.workspace.tab", "files")
    mockDesktopViewport()
  })

  it("renders a collapsed strip by default and toggles the workspace panel", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()

    expect(await screen.findByText("Discuss aqueducts.")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Open workspace panel" })).toBeInTheDocument()
    expect(screen.queryByRole("complementary", { name: "Chat workspace" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Open workspace panel" }))

    expect(await screen.findByRole("complementary", { name: "Chat workspace" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Close workspace panel" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Open workspace panel" })).not.toBeInTheDocument()
    expect(window.localStorage.getItem("syrus.chat.workspace.collapsed")).toBe("false")

    fireEvent.click(screen.getByRole("button", { name: "Close workspace panel" }))

    expect(screen.queryByRole("complementary", { name: "Chat workspace" })).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Open workspace panel" })).toBeInTheDocument()
    await waitFor(() => {
      expect(window.localStorage.getItem("syrus.chat.workspace.collapsed")).toBe("true")
    })
  }, 15000)

  it("keeps an unstarted desktop chat collapsed even when the saved preference is open", async () => {
    window.localStorage.setItem("syrus.chat.workspace.collapsed", "false")
    mockChatRouteFetch(chatPayload({ messages: [] }))

    renderRoute()

    expect(await screen.findByPlaceholderText("Ask about this repository...")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Open workspace panel" })).toBeInTheDocument()
    expect(screen.queryByRole("complementary", { name: "Chat workspace" })).not.toBeInTheDocument()
    expect(window.localStorage.getItem("syrus.chat.workspace.collapsed")).toBe("false")
  })

  it("respects a saved open preference for a started desktop chat", async () => {
    window.localStorage.setItem("syrus.chat.workspace.collapsed", "false")
    mockChatRouteFetch(chatPayload())

    renderRoute()

    expect(await screen.findByText("Discuss aqueducts.")).toBeInTheDocument()
    expect(screen.getByRole("complementary", { name: "Chat workspace" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Close workspace panel" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Open workspace panel" })).not.toBeInTheDocument()
  })

  it("opens the Media workspace for an anchored walkthrough despite a saved collapsed preference", async () => {
    window.localStorage.setItem("syrus.chat.workspace.collapsed", "true")
    window.history.replaceState({}, "", "/chats/8#walkthrough-42")
    mockChatRouteFetch(
      chatPayload(
        {},
        {
          video_walkthroughs: [
            {
              id: 42,
              title: "Checkout walkthrough",
              state: "analyzed",
              duration_seconds: 12,
              byte_size: 100,
              error_message: null,
              has_video: true,
              created_at: "2026-01-01T00:00:00Z"
            }
          ]
        }
      )
    )

    renderRoute()

    expect(await screen.findByRole("complementary", { name: "Chat workspace" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Media" })).toHaveClass("text-brand")
    expect(screen.getByText("Checkout walkthrough").closest("article")).toHaveAttribute("id", "walkthrough-42")
  })

  it("collapses the panel when in-app navigation opens an unstarted chat", async () => {
    window.localStorage.setItem("syrus.chat.workspace.collapsed", "false")
    const firstChat = chatPayload()
    const secondChat = chatPayload({ chat: { id: 9, title: "Canal planning" }, messages: [] })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path.endsWith("/mark_read") && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/9") return Promise.resolve(jsonResponse(secondChat))

      return Promise.resolve(jsonResponse(firstChat))
    })

    renderRouteWithChatSwitch()

    expect(await screen.findByText("Discuss aqueducts.")).toBeInTheDocument()
    expect(screen.getByRole("complementary", { name: "Chat workspace" })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("link", { name: "Open canal chat" }))

    expect(await screen.findByPlaceholderText("Ask about this repository...")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Open workspace panel" })).toBeInTheDocument()
    expect(screen.queryByRole("complementary", { name: "Chat workspace" })).not.toBeInTheDocument()
    expect(window.localStorage.getItem("syrus.chat.workspace.collapsed")).toBe("false")
  })
})

describe("ChatWorkspace split breakpoint", () => {
  beforeEach(() => {
    window.localStorage.clear()
  })

  it("hides the mobile tab strip before a chat has started", async () => {
    mockMobileViewport()
    mockChatRouteFetch(chatPayload({ messages: [] }))

    renderRoute()

    expect(await screen.findByPlaceholderText("Ask about this repository...")).toBeInTheDocument()
    expect(screen.queryByRole("navigation", { name: "Chat mobile tabs" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Whiteboard" })).not.toBeInTheDocument()
  })

  it("shows the mobile tab strip after the first message is sent", async () => {
    mockMobileViewport()
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/message" && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse(
            chatPayload({
              messages: [
                {
                  type: "message",
                  id: 10,
                  role: "user",
                  tool_name: null,
                  content: { text: "Start planning." },
                  text: "Start planning.",
                  bookmarkable: true
                }
              ]
            })
          )
        )
      }

      return Promise.resolve(jsonResponse(chatPayload({ messages: [] })))
    })

    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.queryByRole("navigation", { name: "Chat mobile tabs" })).not.toBeInTheDocument()

    fireEvent.change(textarea, { target: { value: "Start planning." } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))

    const tabs = await screen.findByRole("navigation", { name: "Chat mobile tabs" })
    expect(screen.getByTestId("mobile-chat-tabs-shell")).toHaveClass(
      "bg-white",
      "dark:bg-gray-950",
      "before:-top-[var(--mobile-chrome-top-overlap-height,0px)]",
      "before:h-[var(--mobile-chrome-top-overlap-height,0px)]",
      "before:bg-white",
      "dark:before:bg-gray-950"
    )
    const usageOverlay = screen.getByText(/Tokens:/)
    const composerShell = screen.getByPlaceholderText("Ask about this repository...").closest("form")
    expect(usageOverlay).toHaveClass("bg-white", "dark:bg-gray-950")
    expect(usageOverlay).not.toHaveClass("bg-white/95", "dark:bg-gray-950/95")
    expect(composerShell).toHaveClass("bg-white", "dark:bg-gray-950")
    expect(composerShell).not.toHaveClass("bg-white/95", "dark:bg-gray-950/95", "backdrop-blur")
    expect(within(tabs).getByRole("button", { name: "Chat" })).toHaveClass("text-brand")
    expect(within(tabs).getByRole("button", { name: "Whiteboard" })).toBeInTheDocument()
  })

  it("opens the mobile Media tab for an anchored walkthrough", async () => {
    mockMobileViewport()
    window.history.replaceState({}, "", "/chats/8#walkthrough-42")
    mockChatRouteFetch(
      chatPayload(
        {},
        {
          video_walkthroughs: [
            {
              id: 42,
              title: "Checkout walkthrough",
              state: "analyzed",
              duration_seconds: 12,
              byte_size: 100,
              error_message: null,
              has_video: true,
              created_at: "2026-01-01T00:00:00Z"
            }
          ]
        }
      )
    )

    renderRoute()

    const tabs = await screen.findByRole("navigation", { name: "Chat mobile tabs" })
    expect(within(tabs).getByRole("button", { name: "Media" })).toHaveClass("text-brand")
    expect(screen.getByTestId("mobile-workspace-panel-shell")).toBeInTheDocument()
    expect(screen.queryByTestId("chat-message-stream")).not.toBeInTheDocument()
    expect((await screen.findByText("Checkout walkthrough")).closest("article")).toHaveAttribute("id", "walkthrough-42")
  })

  it("shows the mobile tab strip for an established paginated chat whose loaded tail is empty", async () => {
    mockMobileViewport()
    mockChatRouteFetch(chatPayload({ messages: [] }, { has_more_older: true }))

    renderRoute()

    expect(await screen.findByRole("navigation", { name: "Chat mobile tabs" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Whiteboard" })).toBeInTheDocument()
  })

  it("keeps the message-list frame off mobile and adds only side borders on desktop", async () => {
    mockMobileViewport()
    mockChatRouteFetch()

    renderRoute()

    const stream = await screen.findByTestId("chat-message-stream")
    const frame = stream.parentElement?.parentElement
    expect(frame).not.toBeNull()
    expect(frame).toHaveClass("rounded-none", "border-0", "xl:border-x")
    for (const className of ["rounded-t", "border", "border-b-0", "sm:rounded-t", "sm:border", "xl:rounded-t", "xl:border", "xl:border-t", "xl:border-y"]) {
      expect(frame).not.toHaveClass(className)
    }
  })

  it("renders the mobile tab-strip layout between the 1024px app breakpoint and its own wider split breakpoint", async () => {
    mockViewportWidth(CHAT_WORKSPACE_SPLIT_MIN_WIDTH - 1)
    mockChatRouteFetch()

    renderRoute()

    expect(await screen.findByText("Discuss aqueducts.")).toBeInTheDocument()
    expect(screen.getByRole("navigation", { name: "Chat mobile tabs" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Open workspace panel" })).not.toBeInTheDocument()
  })

  it("renders the normal desktop split at and above its own wider split breakpoint", async () => {
    mockViewportWidth(CHAT_WORKSPACE_SPLIT_MIN_WIDTH)
    mockChatRouteFetch()

    renderRoute()

    expect(await screen.findByText("Discuss aqueducts.")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Open workspace panel" })).toBeInTheDocument()
    expect(screen.queryByRole("navigation", { name: "Chat mobile tabs" })).not.toBeInTheDocument()
  })

  it("returns to the Chat tab when mobile route navigation opens another chat that already has media", async () => {
    mockMobileViewport()
    const firstChat = chatPayload({ chat: { chat_image_count: 1 } })
    const secondChat = chatPayload({
      chat: { id: 9, title: "Canal planning", chat_image_count: 3 },
      messages: [
        {
          type: "message",
          id: 19,
          role: "assistant",
          tool_name: null,
          content: { text: "Discuss canals." },
          text: "Discuss canals.",
          bookmarkable: true
        }
      ]
    })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path.endsWith("/mark_read") && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/9") return Promise.resolve(jsonResponse(secondChat))

      return Promise.resolve(jsonResponse(firstChat))
    })

    renderRouteWithChatSwitch()

    const mobileTabs = await screen.findByRole("navigation", { name: "Chat mobile tabs" })
    fireEvent.click(within(mobileTabs).getByRole("button", { name: "Media" }))
    expect(within(mobileTabs).getByRole("button", { name: "Media" })).toHaveClass("text-brand")
    expect(screen.queryByTestId("chat-message-stream")).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("link", { name: "Open canal chat" }))

    expect(await screen.findByText("Discuss canals.")).toBeInTheDocument()
    const updatedTabs = screen.getByRole("navigation", { name: "Chat mobile tabs" })
    expect(within(updatedTabs).getByRole("button", { name: "Chat" })).toHaveClass("text-brand")
    expect(within(updatedTabs).getByRole("button", { name: "Media" })).not.toHaveClass("text-brand")
    expect(screen.getByTestId("chat-message-stream")).toBeInTheDocument()
    expect(screen.getByPlaceholderText("Ask about this repository...")).toBeInTheDocument()
  })

  it("opens the Media workspace from a chat deep link on mobile", async () => {
    mockMobileViewport()
    const payload = chatPayload({ chat: { typed_artifact_count: 1 } })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") return Promise.resolve(new Response(null, { status: 204 }))
      if (path === "/api/v1/app/chats/8/media") {
        return Promise.resolve(jsonResponse({ snapshots: [], chat_images: [], typed_artifacts: [], whiteboard_has_unsaved_content: false }))
      }
      return Promise.resolve(jsonResponse(payload))
    })

    renderRoute("/app-shell/chats/8?workspace=media")

    const mobileTabs = await screen.findByRole("navigation", { name: "Chat mobile tabs" })
    await waitFor(() => expect(within(mobileTabs).getByRole("button", { name: "Media" })).toHaveClass("text-brand"))
    expect(screen.getByTestId("mobile-workspace-panel-shell")).toBeInTheDocument()
    expect(screen.queryByTestId("chat-message-stream")).not.toBeInTheDocument()
  })

  it("keeps non-chat mobile workspace tabs below the app header and tab chrome", async () => {
    mockMobileViewport()
    mockChatRouteFetch()

    renderRouteWithMobileChromeContext({ topInset: 44 })

    expect(await screen.findByTestId("chat-message-stream")).toBeInTheDocument()
    expect(screen.getByTestId("mobile-chat-route-shell").style.getPropertyValue("--mobile-chat-stream-top-breathing-room")).toBe(
      "calc(var(--mobile-chat-app-header-height,0px) + 44px + 0.75rem)"
    )
    expect(screen.getByTestId("chat-message-stream")).toHaveStyle({ paddingTop: "var(--mobile-chat-stream-top-breathing-room,1rem)" })
    expect(screen.getByTestId("mobile-chat-surface")).not.toHaveStyle({ paddingTop: "calc(var(--mobile-chat-app-header-height,0px) + 44px)" })

    const mobileTabs = screen.getByRole("navigation", { name: "Chat mobile tabs" })
    fireEvent.click(within(mobileTabs).getByRole("button", { name: "Files" }))

    const workspaceShell = await screen.findByTestId("mobile-workspace-panel-shell")
    expect(workspaceShell).toHaveStyle({ paddingTop: "calc(var(--mobile-chat-app-header-height,0px) + 44px)" })
    expect(screen.queryByTestId("chat-message-stream")).not.toBeInTheDocument()

    fireEvent.click(within(mobileTabs).getByRole("button", { name: "Chat" }))

    expect(await screen.findByTestId("chat-message-stream")).toBeInTheDocument()
    expect(screen.queryByTestId("mobile-workspace-panel-shell")).not.toBeInTheDocument()
  })

  it("keeps unavailable-chat credentials notices below the mobile app header", async () => {
    mockMobileViewport()
    mockChatRouteFetch(chatPayload({}, { chat_available: false }))

    renderRouteWithMobileChromeContext({ topInset: 44 })

    expect(await screen.findByText("Claude credentials are required.")).toBeInTheDocument()
    const unavailableShell = screen.getByTestId("unavailable-chat-shell")
    expect(unavailableShell).toHaveStyle({ paddingTop: "calc(var(--mobile-chat-app-header-height,0px) + 44px + 0.75rem)" })
    expect(screen.queryByTestId("mobile-chat-route-shell")).not.toBeInTheDocument()
  })

  it("names the effective non-Claude provider in the unavailable-chat notice", async () => {
    mockChatRouteFetch(chatPayload({}, { chat_available: false, chat_provider_display_name: "Codex" }))

    renderRoute()

    expect(await screen.findByText("Codex credentials are required.")).toBeInTheDocument()
    expect(screen.getByText(/Chat uses Codex/)).toBeInTheDocument()
  })
})

describe("chat message tail refetch", () => {
  it("preserves older messages when a background refetch returns only the latest page", async () => {
    const olderMessage = {
      type: "message",
      id: 1,
      role: "user",
      tool_name: null,
      content: { text: "What did the aqueduct plan say?" },
      text: "What did the aqueduct plan say?",
      bookmarkable: true
    }
    const newerMessage = {
      type: "message",
      id: 9,
      role: "assistant",
      tool_name: null,
      content: { text: "Discuss aqueducts." },
      text: "Discuss aqueducts.",
      bookmarkable: true
    }

    let chatGetCount = 0
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8") {
        chatGetCount += 1
        // First load simulates a long chat whose history (like `olderMessage`) grew past a
        // single server page via live websocket tail updates. A later refetch (e.g. triggered
        // by an Action Cable reconnect) only ever returns the server's latest page, which must
        // not clobber the history already shown.
        const latest = { ...newerMessage, id: 10, text: "Updated plan.", content: { text: "Updated plan." } }
        const messages = chatGetCount === 1 ? [olderMessage, newerMessage] : [newerMessage, latest]
        return Promise.resolve(jsonResponse(chatPayload({ messages })))
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={["/app-shell/chats/8"]}>
          <Routes>
            <Route element={<ChatRoute />} path="/app-shell/chats/:id" />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByText("What did the aqueduct plan say?")).toBeInTheDocument()
    expect(screen.getByText("Discuss aqueducts.")).toBeInTheDocument()

    await act(async () => {
      await queryClient.refetchQueries({ queryKey: ["chats", "8", ""] })
    })

    expect(await screen.findByText("Updated plan.")).toBeInTheDocument()
    expect(screen.getByText("Discuss aqueducts.")).toBeInTheDocument()
    expect(screen.getByText("What did the aqueduct plan say?")).toBeInTheDocument()
  })

  it("preserves older messages across the real Action Cable stale-reconnect refetch mid-turn", async () => {
    const olderMessage = {
      type: "message",
      id: 1,
      role: "user",
      tool_name: null,
      content: { text: "What did the aqueduct plan say?" },
      text: "What did the aqueduct plan say?",
      bookmarkable: true
    }
    const newerMessage = {
      type: "message",
      id: 9,
      role: "assistant",
      tool_name: null,
      content: { text: "Discuss aqueducts." },
      text: "Discuss aqueducts.",
      bookmarkable: true
    }

    let chatGetCount = 0
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8") {
        chatGetCount += 1
        const messages = chatGetCount === 1 ? [olderMessage, newerMessage] : [newerMessage]
        return Promise.resolve(jsonResponse(chatPayload({ messages }, { turn_in_flight: true })))
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })

    function Harness({ reconnectAt }: { reconnectAt: number | null }) {
      return (
        <QueryClientProvider client={queryClient}>
          <ConnectionContext.Provider value={{ events: [], isDisconnected: false, reconnectAt, status: "connected" }}>
            <MemoryRouter initialEntries={["/app-shell/chats/8"]}>
              <Routes>
                <Route element={<ChatRoute />} path="/app-shell/chats/:id" />
              </Routes>
            </MemoryRouter>
          </ConnectionContext.Provider>
        </QueryClientProvider>
      )
    }

    const { rerender } = render(<Harness reconnectAt={null} />)

    expect(await screen.findByText("What did the aqueduct plan say?")).toBeInTheDocument()
    expect(screen.getByText("Discuss aqueducts.")).toBeInTheDocument()

    // Reconnect catch-up is owned by the shared Action Cable event layer now;
    // ChatRoute itself must not issue an overlapping detail refetch.
    await act(async () => {
      rerender(<Harness reconnectAt={1000} />)
    })

    expect(chatGetCount).toBe(1)
    expect(screen.getByText("Discuss aqueducts.")).toBeInTheDocument()
    expect(screen.getByText("What did the aqueduct plan say?")).toBeInTheDocument()
  })

  it("polls the chat query every 30 seconds as a fallback for a silently dead websocket", async () => {
    vi.useFakeTimers()

    try {
      let chatGetCount = 0
      vi.spyOn(window, "fetch").mockImplementation((input, init) => {
        const path = String(input)
        if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
          return Promise.resolve(new Response(null, { status: 204 }))
        }
        if (path === "/api/v1/app/chats/8") {
          chatGetCount += 1
        }

        return Promise.resolve(jsonResponse(chatPayload()))
      })

      render(
        <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
          <ConnectionContext.Provider value={{ events: [], isDisconnected: true, reconnectAt: null, status: "reconnecting" }}>
            <MemoryRouter initialEntries={["/app-shell/chats/8"]}>
              <Routes>
                <Route element={<ChatRoute />} path="/app-shell/chats/:id" />
              </Routes>
            </MemoryRouter>
          </ConnectionContext.Provider>
        </QueryClientProvider>
      )

      await act(async () => {
        await vi.advanceTimersByTimeAsync(0)
      })
      expect(chatGetCount).toBe(1)

      // No Action Cable reconnect event fires (the connection is a zombie, not properly
      // closed) — only the 30s refetchInterval backstop should recover the chat state.
      await act(async () => {
        await vi.advanceTimersByTimeAsync(29_999)
      })
      expect(chatGetCount).toBe(1)

      await act(async () => {
        await vi.advanceTimersByTimeAsync(1)
      })
      expect(chatGetCount).toBe(2)
    } finally {
      vi.useRealTimers()
    }
  })

  it("does not run the chat polling fallback while Action Cable is connected", async () => {
    vi.useFakeTimers()

    try {
      let chatGetCount = 0
      vi.spyOn(window, "fetch").mockImplementation((input, init) => {
        const path = String(input)
        if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
          return Promise.resolve(new Response(null, { status: 204 }))
        }
        if (path === "/api/v1/app/chats/8") {
          chatGetCount += 1
        }

        return Promise.resolve(jsonResponse(chatPayload()))
      })

      render(
        <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
          <ConnectionContext.Provider value={{ events: [], isDisconnected: false, reconnectAt: null, status: "connected" }}>
            <MemoryRouter initialEntries={["/app-shell/chats/8"]}>
              <Routes>
                <Route element={<ChatRoute />} path="/app-shell/chats/:id" />
              </Routes>
            </MemoryRouter>
          </ConnectionContext.Provider>
        </QueryClientProvider>
      )

      await act(async () => {
        await vi.advanceTimersByTimeAsync(0)
      })
      expect(chatGetCount).toBe(1)

      await act(async () => {
        await vi.advanceTimersByTimeAsync(30_000)
      })
      expect(chatGetCount).toBe(1)
    } finally {
      vi.useRealTimers()
    }
  })
})

describe("chat compose attachment menu", () => {
  it("renders the landing view without chat attachment context payloads", async () => {
    mockChatRouteFetch(chatPayload({ messages: [] }))

    renderRoute()

    expect(await screen.findByText("What would you like to build?")).toBeInTheDocument()
    const textarea = screen.getByPlaceholderText("Ask about this repository...")
    const form = textarea.closest("form") as HTMLFormElement
    expect(form.className).toContain("rounded-3xl")
    expect(form.className).toContain("border-gray-200")
    expect(form.className).toContain("shadow-lg")
  })
})

describe("error system message retry", () => {
  it("resends the user message that triggered a failed turn when Retry now is clicked", async () => {
    const failedTurnPayload = chatPayload({
      messages: [
        {
          type: "message",
          id: 20,
          role: "user",
          content: { text: "does syrus have that feature?" },
          text: "does syrus have that feature?",
          bookmarkable: true
        },
        {
          type: "message",
          id: 21,
          role: "system",
          content: { text: "Claude authentication failed. Refresh the Claude OAuth token in Credentials, then send the message again." },
          text: "Claude authentication failed. Refresh the Claude OAuth token in Credentials, then send the message again.",
          bookmarkable: false
        }
      ]
    })
    const retriedPayload = chatPayload({
      messages: [
        ...failedTurnPayload.messages,
        {
          type: "message",
          id: 22,
          role: "assistant",
          content: { text: "Yes, here's how." },
          text: "Yes, here's how.",
          bookmarkable: true
        }
      ]
    })

    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/message" && init?.method === "POST") {
        return Promise.resolve(jsonResponse(retriedPayload))
      }

      return Promise.resolve(jsonResponse(failedTurnPayload))
    })

    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Retry now" }))

    await screen.findByText("Yes, here's how.")

    const retryCall = fetchMock.mock.calls.find(
      ([reqInput, reqInit]) => String(reqInput) === "/api/v1/app/chats/8/message" && (reqInit as RequestInit | undefined)?.method === "POST"
    )
    expect(retryCall).toBeDefined()
    expect(JSON.parse(String((retryCall![1] as RequestInit).body))).toEqual({ chat_message: { text: "does syrus have that feature?" } })
  })

  it("does not show Retry now under a non-error system message", async () => {
    mockChatRouteFetch(
      chatPayload({
        messages: [
          {
            type: "message",
            id: 20,
            role: "user",
            content: { text: "hello" },
            text: "hello",
            bookmarkable: true
          },
          {
            type: "message",
            id: 21,
            role: "system",
            content: {
              text: "MCP unavailable",
              mcp_health: [{ name: "syrus-chat-sidecar", status: "unavailable", available_tools: [], pending_tools: [], unavailable_tools: ["submit_summary"] }]
            },
            text: "MCP unavailable",
            bookmarkable: false
          }
        ]
      })
    )

    renderRoute()

    expect(await screen.findByTestId("system-message-summary")).toHaveTextContent(/MCP unavailable/)
    expect(screen.queryByRole("button", { name: "Retry now" })).not.toBeInTheDocument()
  })
})

describe("chat compose drafts", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("restores and persists the saved draft for the current chat", async () => {
    window.localStorage.setItem("syrus.chat.draft.8", "Please inspect the channel routing.")
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()

    const textarea = (await screen.findByPlaceholderText("Ask about this repository...")) as HTMLTextAreaElement
    expect(textarea).toHaveValue("Please inspect the channel routing.")

    fireEvent.change(textarea, { target: { value: "Follow the operator chat draft." } })

    await waitFor(() => {
      expect(window.localStorage.getItem("syrus.chat.draft.8")).toBe("Follow the operator chat draft.")
    })
  }, 30000)

  it("clears the composer immediately when a message send starts", async () => {
    let resolveMessage: ((response: Response) => void) | null = null
    const messageRequest = new Promise<Response>((resolve) => {
      resolveMessage = resolve
    })
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/message" && init?.method === "POST") {
        return messageRequest
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()

    const textarea = (await screen.findByPlaceholderText("Ask about this repository...")) as HTMLTextAreaElement
    fireEvent.change(textarea, { target: { value: "Please investigate the slow turn start." } })
    expect(textarea).toHaveValue("Please investigate the slow turn start.")
    await waitFor(() => {
      expect(window.localStorage.getItem("syrus.chat.draft.8")).toBe("Please investigate the slow turn start.")
    })

    const sendButton = screen.getByRole("button", { name: "Send message" })
    await waitFor(() => expect(sendButton).not.toBeDisabled())
    fireEvent.click(sendButton)

    await waitFor(() => expect(screen.getByPlaceholderText("Ask about this repository...")).toHaveValue(""))
    expect(window.localStorage.getItem("syrus.chat.draft.8")).toBeNull()
    await waitFor(() => {
      expect(
        fetchMock.mock.calls.some(
          (call) =>
            String(call[0]) === "/api/v1/app/chats/8/message" &&
            (call[1] as RequestInit)?.method === "POST" &&
            (() => {
              const body = JSON.parse(String((call[1] as RequestInit)?.body))
              return body.chat_message?.text === "Please investigate the slow turn start." && typeof body.client_idempotency_key === "string"
            })()
        )
      ).toBe(true)
    })

    await act(async () => {
      resolveMessage?.(
        jsonResponse(
          chatPayload({
            messages: [
              {
                type: "message",
                id: 10,
                role: "user",
                tool_name: null,
                content: { text: "Please investigate the slow turn start." },
                text: "Please investigate the slow turn start.",
                bookmarkable: true
              }
            ]
          })
        )
      )
      await messageRequest
    })
    expect(window.localStorage.getItem("syrus.chat.draft.8")).toBeNull()
  }, 30000)

  it("treats a matching realtime message as delivery acknowledgment before a late HTTP error", async () => {
    let resolveMessage: ((response: Response) => void) | null = null
    let clientIdempotencyKey = ""
    const messageRequest = new Promise<Response>((resolve) => {
      resolveMessage = resolve
    })
    mockFetchWithUploads((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/message" && init?.method === "POST") {
        clientIdempotencyKey = JSON.parse(String(init.body)).client_idempotency_key
        return messageRequest
      }
      return Promise.resolve(jsonResponse(chatPayload({ messages: [] })))
    })

    renderRoute()
    const landingTextarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(landingTextarea, { target: { value: "This is the first message." } })
    fireEvent.change(screen.getByLabelText("Chat attachments"), {
      target: { files: [new File(["pixels"], "first.png", { type: "image/png" })] }
    })
    await screen.findByRole("button", { name: "Remove first.png" })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))
    await waitFor(() => expect(window.localStorage.getItem("syrus.chat.draft.8")).toBeNull())

    const firstMessage = {
      type: "message",
      id: 10,
      role: "user",
      tool_name: null,
      content: { text: "This is the first message." },
      text: "This is the first message.",
      bookmarkable: true,
      client_idempotency_key: clientIdempotencyKey
    }
    act(() => {
      actionCableSubscriptions
        .find((subscription) => subscription.params.channel === "ChatChannel")
        ?.mixin.received({
          type: "updated",
          resource: "chat",
          id: 8,
          payload: { action: "replace_tail", replace_from_id: 10, messages: [firstMessage] }
        })
    })

    await screen.findByText("This is the first message.")
    const replacementTextarea = await screen.findByPlaceholderText("Ask about this repository...")
    expect(replacementTextarea).not.toBe(landingTextarea)
    expect(replacementTextarea).toHaveValue("")
    expect(screen.queryByRole("button", { name: "Remove first.png" })).not.toBeInTheDocument()

    await act(async () => {
      resolveMessage?.(jsonResponse({ error: "response lost" }, 500))
      await messageRequest
    })

    expect(screen.getByPlaceholderText("Ask about this repository...")).toHaveValue("")
    expect(screen.queryByRole("button", { name: "Remove first.png" })).not.toBeInTheDocument()
    expect(screen.queryByText("Message failed.")).not.toBeInTheDocument()
  }, 30000)

  it("retains delivery acknowledgment when a completed proposal turn displaces the submitted message before a late HTTP error", async () => {
    let resolveMessage: ((response: Response) => void) | null = null
    let clientIdempotencyKey = ""
    const messageRequest = new Promise<Response>((resolve) => {
      resolveMessage = resolve
    })
    mockFetchWithUploads((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") return Promise.resolve(new Response(null, { status: 204 }))
      if (path === "/api/v1/app/chats/8/message" && init?.method === "POST") {
        clientIdempotencyKey = JSON.parse(String(init.body)).client_idempotency_key
        return messageRequest
      }
      return Promise.resolve(jsonResponse(chatPayload({ messages: [] })))
    })

    renderRoute()
    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "Propose the durable fix." } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))
    await waitFor(() => expect(textarea).toHaveValue(""))
    fireEvent.change(textarea, { target: { value: "Keep this newer follow-up." } })
    fireEvent.change(screen.getByLabelText("Chat attachments"), {
      target: { files: [new File(["new pixels"], "follow-up.png", { type: "image/png" })] }
    })
    await screen.findByRole("button", { name: "Remove follow-up.png" })

    const subscription = actionCableSubscriptions.find((candidate) => candidate.params.channel === "ChatChannel")
    act(() => {
      subscription?.mixin.received({
        type: "updated",
        resource: "chat",
        id: 8,
        payload: {
          action: "replace_tail",
          replace_from_id: 10,
          messages: [
            {
              type: "message",
              id: 10,
              role: "user",
              content: { text: "Propose the durable fix." },
              text: "Propose the durable fix.",
              bookmarkable: true,
              client_idempotency_key: clientIdempotencyKey
            }
          ]
        }
      })
      subscription?.mixin.received({
        type: "updated",
        resource: "chat",
        id: 8,
        payload: {
          action: "replace_tail",
          replace_from_id: 10,
          messages: [messageWithProposal(12, proposal({ title: "Durable delivery acknowledgment" }))]
        }
      })
    })

    await screen.findByText("Discuss proposal 12.")
    expect(screen.queryByText("Propose the durable fix.")).not.toBeInTheDocument()

    await act(async () => {
      resolveMessage?.(jsonResponse({ error: "gateway timeout" }, 504))
      await messageRequest
    })

    expect(screen.getByPlaceholderText("Ask about this repository...")).toHaveValue("Keep this newer follow-up.")
    expect(screen.getByRole("button", { name: "Remove follow-up.png" })).toBeInTheDocument()
    expect(screen.queryByText("Message failed.")).not.toBeInTheDocument()
    expect(window.localStorage.getItem("syrus.chat.draft.8")).toBe("Keep this newer follow-up.")
  }, 30000)

  it("keeps a failed send draft for its chat after the composer unmounts", async () => {
    const attachment = { id: 1, name: "failure.png", mimeType: "image/png", url: "/failure.png", size: 7 }
    setDraftAttachments("8", [attachment])
    let resolveMessage: ((response: Response) => void) | null = null
    const messageRequest = new Promise<Response>((resolve) => {
      resolveMessage = resolve
    })
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/message" && init?.method === "POST") return messageRequest
      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()
    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "Keep this failed message with chat eight." } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))

    await waitFor(() =>
      expect(fetchMock.mock.calls.some((call) => String(call[0]) === "/api/v1/app/chats/8/message" && (call[1] as RequestInit)?.method === "POST")).toBe(true)
    )
    expect(window.localStorage.getItem("syrus.chat.draft.8")).toBeNull()
    expect(getDraftAttachments("8")).toEqual([])

    cleanup()
    await act(async () => {
      resolveMessage?.(jsonResponse({ error: "send failed" }, 500))
      await messageRequest
    })

    expect(window.localStorage.getItem("syrus.chat.draft.8")).toBe("Keep this failed message with chat eight.")
    expect(getDraftAttachments("8")).toEqual([attachment])
  }, 30000)

  it("clears a restored draft and failure after a late realtime delivery acknowledgment", async () => {
    let rejectMessage: ((reason?: unknown) => void) | null = null
    let clientIdempotencyKey = ""
    const messageRequest = new Promise<Response>((_resolve, reject) => {
      rejectMessage = reject
    })
    mockFetchWithUploads((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") return Promise.resolve(new Response(null, { status: 204 }))
      if (path === "/api/v1/app/chats/8/message" && init?.method === "POST") {
        clientIdempotencyKey = JSON.parse(String(init.body)).client_idempotency_key
        return messageRequest
      }
      return Promise.resolve(jsonResponse(chatPayload({ messages: [] })))
    })

    renderRoute()
    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "Committed despite the network." } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))
    await act(async () => rejectMessage?.(new Error("connection lost")))

    await waitFor(() => expect(textarea).toHaveValue("Committed despite the network."))
    expect(screen.getByText("Message failed.")).toBeInTheDocument()
    fireEvent.change(textarea, { target: { value: "Keep this newer follow-up." } })
    fireEvent.change(screen.getByLabelText("Chat attachments"), {
      target: { files: [new File(["new pixels"], "after-error.png", { type: "image/png" })] }
    })
    await screen.findByRole("button", { name: "Remove after-error.png" })

    act(() => {
      const subscription = actionCableSubscriptions.find((candidate) => candidate.params.channel === "ChatChannel")
      subscription?.mixin.received({
        type: "updated",
        resource: "chat",
        id: 8,
        payload: {
          action: "replace_tail",
          replace_from_id: 10,
          messages: [
            {
              type: "message",
              id: 10,
              role: "user",
              content: { text: "Committed despite the network." },
              text: "Committed despite the network.",
              bookmarkable: true,
              client_idempotency_key: clientIdempotencyKey
            }
          ]
        }
      })
      subscription?.mixin.received({
        type: "updated",
        resource: "chat",
        id: 8,
        payload: {
          action: "replace_tail",
          replace_from_id: 10,
          messages: [messageWithProposal(12, proposal({ title: "Delivered after the request failed" }))]
        }
      })
    })

    await screen.findByText("Discuss proposal 12.")
    expect(screen.getByPlaceholderText("Ask about this repository...")).toHaveValue("Keep this newer follow-up.")
    expect(screen.getByRole("button", { name: "Remove after-error.png" })).toBeInTheDocument()
    expect(screen.queryByText("Message failed.")).not.toBeInTheDocument()
    expect(screen.queryByText("Message could not be sent.")).not.toBeInTheDocument()
    expect(window.localStorage.getItem("syrus.chat.draft.8")).toBe("Keep this newer follow-up.")
  }, 30000)

  it("confirms persisted delivery after an HTTP error when realtime acknowledgment was missed", async () => {
    let rejectMessage: ((reason?: unknown) => void) | null = null
    let clientIdempotencyKey = ""
    const messageRequest = new Promise<Response>((_resolve, reject) => {
      rejectMessage = reject
    })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") return Promise.resolve(new Response(null, { status: 204 }))
      if (path === "/api/v1/app/chats/8/message" && init?.method === "POST") {
        clientIdempotencyKey = JSON.parse(String(init.body)).client_idempotency_key
        return messageRequest
      }
      if (path === `/api/v1/app/chats/8/message_delivery?client_idempotency_key=${clientIdempotencyKey}`)
        return Promise.resolve(jsonResponse({ delivered: true }))
      return Promise.resolve(jsonResponse(chatPayload({ messages: [] })))
    })

    renderRoute()
    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "Persisted before the connection failed." } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))
    await waitFor(() => expect(textarea).toHaveValue(""))
    await act(async () => rejectMessage?.(new Error("connection lost")))

    await waitFor(() =>
      expect(vi.mocked(window.fetch).mock.calls.some(([input]) => String(input).includes("/message_delivery?client_idempotency_key="))).toBe(true)
    )
    expect(textarea).toHaveValue("")
    expect(screen.queryByText("Message failed.")).not.toBeInTheDocument()
    expect(window.localStorage.getItem("syrus.chat.draft.8")).toBeNull()
  }, 30000)

  it("clears a late failed send after an already displaced message becomes durable", async () => {
    let rejectMessage: ((reason?: unknown) => void) | null = null
    let clientIdempotencyKey = ""
    let deliveryChecks = 0
    let deliveryRecorded = false
    const messageRequest = new Promise<Response>((_resolve, reject) => {
      rejectMessage = reject
    })
    mockFetchWithUploads((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") return Promise.resolve(new Response(null, { status: 204 }))
      if (path === "/api/v1/app/chats/8/message" && init?.method === "POST") {
        clientIdempotencyKey = JSON.parse(String(init.body)).client_idempotency_key
        return messageRequest
      }
      if (path === `/api/v1/app/chats/8/message_delivery?client_idempotency_key=${clientIdempotencyKey}`) {
        deliveryChecks += 1
        return Promise.resolve(jsonResponse({ delivered: deliveryRecorded }))
      }
      return Promise.resolve(jsonResponse(chatPayload({ messages: [chatMessage(1, "assistant", "Earlier context", new Date())] })))
    })

    renderRoute()
    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "Create the long proposal." } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))
    await waitFor(() => expect(textarea).toHaveValue(""))
    act(() => {
      actionCableSubscriptions
        .find((candidate) => candidate.params.channel === "ChatChannel")
        ?.mixin.received({
          type: "updated",
          resource: "chat",
          id: 8,
          payload: {
            action: "replace_tail",
            replace_from_id: 10,
            messages: [messageWithProposal(12, proposal({ title: "Proposal after a long turn" }))]
          }
        })
    })

    await screen.findByText("Discuss proposal 12.")
    fireEvent.change(textarea, { target: { value: "Keep this newer follow-up." } })
    fireEvent.change(screen.getByLabelText("Chat attachments"), {
      target: { files: [new File(["new pixels"], "after-proposal.png", { type: "image/png" })] }
    })
    await screen.findByRole("button", { name: "Remove after-proposal.png" })
    await waitFor(() => expect(window.localStorage.getItem("syrus.chat.draft.8")).toBe("Keep this newer follow-up."))

    await act(async () => rejectMessage?.(new Error("stream closed late")))
    await screen.findByText("Message failed.")
    await waitFor(() => expect(deliveryChecks).toBeGreaterThan(0))

    const checksBeforeDeliveryWasRecorded = deliveryChecks
    deliveryRecorded = true
    await waitFor(() => {
      expect(deliveryChecks).toBeGreaterThan(checksBeforeDeliveryWasRecorded)
      expect(screen.queryByText("Message failed.")).not.toBeInTheDocument()
    })
    expect(textarea).toHaveValue("Keep this newer follow-up.")
    expect(screen.getByRole("button", { name: "Remove after-proposal.png" })).toBeInTheDocument()
    expect(window.localStorage.getItem("syrus.chat.draft.8")).toBe("Keep this newer follow-up.")
  }, 30000)

  it("does not discard newer typing when an earlier send succeeds", async () => {
    let resolveMessage: ((response: Response) => void) | null = null
    const messageRequest = new Promise<Response>((resolve) => {
      resolveMessage = resolve
    })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/message" && init?.method === "POST") return messageRequest
      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()
    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "Send this first." } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))
    await waitFor(() => expect(textarea).toHaveValue(""))

    fireEvent.change(textarea, { target: { value: "This is the next draft." } })
    await waitFor(() => expect(window.localStorage.getItem("syrus.chat.draft.8")).toBe("This is the next draft."))

    await act(async () => {
      resolveMessage?.(jsonResponse(chatPayload()))
      await messageRequest
    })

    expect(textarea).toHaveValue("This is the next draft.")
    expect(window.localStorage.getItem("syrus.chat.draft.8")).toBe("This is the next draft.")
  }, 30000)

  it("does not overwrite newer typing when an earlier send fails", async () => {
    let resolveMessage: ((response: Response) => void) | null = null
    const messageRequest = new Promise<Response>((resolve) => {
      resolveMessage = resolve
    })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/message" && init?.method === "POST") return messageRequest
      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()
    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "This request will fail." } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))
    await waitFor(() => expect(textarea).toHaveValue(""))
    fireEvent.change(textarea, { target: { value: "Keep this newer draft." } })

    await act(async () => {
      resolveMessage?.(jsonResponse({ error: "send failed" }, 500))
      await messageRequest
    })

    expect(textarea).toHaveValue("Keep this newer draft.")
    expect(window.localStorage.getItem("syrus.chat.draft.8")).toBe("Keep this newer draft.")
  }, 30000)

  it("keeps a failed goal command draft after the composer unmounts", async () => {
    const attachment = { id: 2, name: "goal.png", mimeType: "image/png", url: "/goal.png", size: 4 }
    setDraftAttachments("8", [attachment])
    let resolveGoal: ((response: Response) => void) | null = null
    const goalRequest = new Promise<Response>((resolve) => {
      resolveGoal = resolve
    })
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/goal" && init?.method === "PATCH") return goalRequest
      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()
    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "/goal preserve this objective" } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))

    await waitFor(() =>
      expect(fetchMock.mock.calls.some((call) => String(call[0]) === "/api/v1/app/chats/8/goal" && (call[1] as RequestInit)?.method === "PATCH")).toBe(true)
    )
    expect(window.localStorage.getItem("syrus.chat.draft.8")).toBeNull()
    expect(getDraftAttachments("8")).toEqual([])

    cleanup()
    await act(async () => {
      resolveGoal?.(jsonResponse({ error: "goal failed" }, 500))
      await goalRequest
    })

    expect(window.localStorage.getItem("syrus.chat.draft.8")).toBe("/goal preserve this objective")
    expect(getDraftAttachments("8")).toEqual([attachment])
  }, 30000)

  it("adds submitted messages to composer history and recalls the latest prompt with ArrowUp", async () => {
    const fetchMock = mockChatRouteFetch()
    renderRoute()

    const textarea = (await screen.findByPlaceholderText("Ask about this repository...")) as HTMLTextAreaElement
    fireEvent.change(textarea, { target: { value: "Please summarize the latest incident." } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))

    await waitFor(() => {
      expect(fetchMock.mock.calls.some((call) => String(call[0]) === "/api/v1/app/chats/8/message" && (call[1] as RequestInit)?.method === "POST")).toBe(true)
    })
    await waitFor(() => expect(textarea).toHaveValue(""))

    fireEvent.keyDown(textarea, { key: "ArrowUp" })

    expect(textarea).toHaveValue("Please summarize the latest incident.")
    expect(screen.getByTestId("chat-history-indicator")).toHaveTextContent("History 1/1")
  })

  it("walks composer history with ArrowUp and ArrowDown, then restores the pre-history draft", async () => {
    window.localStorage.setItem("syrus.chat.history.8", JSON.stringify(["Older prompt", "Newer prompt"]))
    mockChatRouteFetch()
    renderRoute()

    const textarea = (await screen.findByPlaceholderText("Ask about this repository...")) as HTMLTextAreaElement
    fireEvent.change(textarea, { target: { value: "Unsent draft" } })
    textarea.setSelectionRange(0, 0)

    fireEvent.keyDown(textarea, { key: "ArrowUp" })
    expect(textarea).toHaveValue("Newer prompt")
    expect(screen.getByTestId("chat-history-indicator")).toHaveTextContent("History 2/2")
    expect(screen.getByText("History entry 2 of 2")).toBeInTheDocument()

    fireEvent.keyDown(textarea, { key: "ArrowUp" })
    expect(textarea).toHaveValue("Older prompt")
    expect(screen.getByTestId("chat-history-indicator")).toHaveTextContent("History 1/2")

    fireEvent.keyDown(textarea, { key: "ArrowDown" })
    expect(textarea).toHaveValue("Newer prompt")
    expect(screen.getByTestId("chat-history-indicator")).toHaveTextContent("History 2/2")

    fireEvent.keyDown(textarea, { key: "ArrowDown" })
    expect(textarea).toHaveValue("Unsent draft")
    expect(screen.queryByTestId("chat-history-indicator")).not.toBeInTheDocument()
  })

  it("exits composer history mode when the operator edits a recalled prompt", async () => {
    window.localStorage.setItem("syrus.chat.history.8", JSON.stringify(["Recall me"]))
    mockChatRouteFetch()
    renderRoute()

    const textarea = (await screen.findByPlaceholderText("Ask about this repository...")) as HTMLTextAreaElement
    fireEvent.keyDown(textarea, { key: "ArrowUp" })
    expect(textarea).toHaveValue("Recall me")

    fireEvent.change(textarea, { target: { value: "Recall me, but edited" } })

    expect(textarea).toHaveValue("Recall me, but edited")
    expect(screen.queryByTestId("chat-history-indicator")).not.toBeInTheDocument()
  })

  it("leaves slash command palette ArrowUp and ArrowDown for command navigation", async () => {
    window.localStorage.setItem("syrus.chat.history.8", JSON.stringify(["Previous chat prompt"]))
    mockChatRouteFetch()
    renderRoute()

    const textarea = (await screen.findByPlaceholderText("Ask about this repository...")) as HTMLTextAreaElement
    fireEvent.change(textarea, { target: { value: "/" } })
    fireEvent.keyDown(textarea, { key: "ArrowUp" })
    fireEvent.keyDown(textarea, { key: "ArrowDown" })

    expect(textarea).toHaveValue("/")
    expect(screen.queryByTestId("chat-history-indicator")).not.toBeInTheDocument()
  })

  it("clears stale slash command confirmation when history recall replaces the composer text", async () => {
    window.localStorage.setItem("syrus.chat.history.8", JSON.stringify(["Previous chat prompt"]))
    mockChatRouteFetch()
    renderRoute()

    const textarea = (await screen.findByPlaceholderText("Ask about this repository...")) as HTMLTextAreaElement
    fireEvent.change(textarea, { target: { value: "/approve 123" } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))

    expect(await screen.findByText("Confirm /approve")).toBeInTheDocument()

    textarea.setSelectionRange(0, 0)
    fireEvent.keyDown(textarea, { key: "ArrowUp" })

    expect(textarea).toHaveValue("Previous chat prompt")
    expect(screen.queryByText("Confirm /approve")).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Send message" })).not.toBeDisabled()
  })

  it("preserves normal multiline ArrowUp and ArrowDown navigation away from composer history boundaries", async () => {
    window.localStorage.setItem("syrus.chat.history.8", JSON.stringify(["Previous chat prompt"]))
    mockChatRouteFetch()
    renderRoute()

    const textarea = (await screen.findByPlaceholderText("Ask about this repository...")) as HTMLTextAreaElement
    fireEvent.change(textarea, { target: { value: "First line\nSecond line" } })

    textarea.setSelectionRange("First line\nSecond line".length, "First line\nSecond line".length)
    fireEvent.keyDown(textarea, { key: "ArrowUp" })
    expect(textarea).toHaveValue("First line\nSecond line")
    expect(screen.queryByTestId("chat-history-indicator")).not.toBeInTheDocument()

    textarea.setSelectionRange(0, 0)
    fireEvent.keyDown(textarea, { key: "ArrowDown" })
    expect(textarea).toHaveValue("First line\nSecond line")
    expect(screen.queryByTestId("chat-history-indicator")).not.toBeInTheDocument()

    textarea.setSelectionRange("First line\nSecond line".length, "First line\nSecond line".length)
    fireEvent.keyDown(textarea, { key: "ArrowDown" })
    expect(textarea).toHaveValue("First line\nSecond line")
    expect(screen.queryByTestId("chat-history-indicator")).not.toBeInTheDocument()

    textarea.setSelectionRange(0, 0)
    fireEvent.keyDown(textarea, { key: "ArrowUp" })
    expect(textarea).toHaveValue("Previous chat prompt")
    expect(screen.getByTestId("chat-history-indicator")).toHaveTextContent("History 1/1")
  })
})

describe("chat main container width", () => {
  it("stretches the chat main element to fill its flex column instead of sizing to content", async () => {
    // Regression guard: this <main> needs an explicit width inside
    // AppChromeV2's `flex flex-col` page wrapper.
    // Auto side margins on a flex item cancel the default cross-axis
    // stretch and fall back to content-based (fit-content) sizing instead —
    // fine on desktop, where fit-content and stretch happen to agree, but
    // on a narrow mobile viewport the un-wrappable composer control row's
    // min-content width exceeds the viewport, so fit-content sizes <main>
    // to that oversized min-content instead of the viewport, pushing the
    // floating composer (and the whole page) into horizontal overflow.
    // `w-full` makes the width explicit so it always matches the flex
    // column's cross size, regardless of content.
    mockChatRouteFetch()
    renderRoute()

    const main = await screen.findByRole("main", { name: "Chat" })
    expect(main.className).toContain("w-full")
    expect(main.className).not.toContain("max-w-[96rem]")
  })
})

describe("chat composer dictation", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  afterEach(() => {
    delete window.syrusShell
  })

  it("hides the microphone button when speech-to-text is feature-disabled", async () => {
    mockChatRouteFetch(chatPayload())
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.queryByRole("button", { name: /dictation/i })).not.toBeInTheDocument()
  })

  it("uses streaming dictation first and does not auto-send", async () => {
    installMediaRecorderMock()
    mockAudioPermission()
    const fetchMock = mockDictationFetch(chatPayloadWithDictation({ streaming: true, batch: true, browser: true }))
    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "Review" } })
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))

    await waitFor(() => expect(dictationSubscription()).toBeDefined())
    await act(async () => {
      dictationSubscription()?.mixin.connected?.()
      dictationSubscription()?.mixin.received({ type: "transcript_delta", text: "the failing grader", final: true })
      dictationSubscription()?.mixin.received({ type: "done" })
    })

    await waitFor(() => expect(textarea).toHaveValue("Review the failing grader"))
    expect(fetchMock.mock.calls.some((call) => String(call[0]) === "/api/v1/app/chats/8/message")).toBe(false)

    fireEvent.click(screen.getByRole("button", { name: "Send message" }))
    await waitFor(() => {
      expect(
        fetchMock.mock.calls.some((call) => String(call[0]) === "/api/v1/app/chats/8/message" && (call[1] as RequestInit | undefined)?.method === "POST")
      ).toBe(true)
    })
  })

  it("caps recorder audio bitrate before uploading speech", async () => {
    let recorderOptions: MediaRecorderOptions | undefined
    class BitrateMediaRecorder {
      static isTypeSupported() {
        return true
      }

      state: RecordingState = "inactive"
      ondataavailable: ((event: BlobEvent) => void) | null = null
      onstop: (() => void) | null = null

      constructor(_stream: MediaStream, options?: MediaRecorderOptions) {
        recorderOptions = options
      }

      start() {
        this.state = "recording"
      }

      stop() {
        this.state = "inactive"
      }
    }
    vi.stubGlobal("MediaRecorder", BitrateMediaRecorder)
    mockAudioPermission()
    mockDictationFetch(chatPayloadWithDictation({ batch: true }))
    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Start dictation" }))

    await waitFor(() => expect(recorderOptions?.audioBitsPerSecond).toBe(32_000))
  })

  it("replaces interim streaming hypotheses and commits the final text once", async () => {
    installMediaRecorderMock()
    mockAudioPermission()
    mockDictationFetch(chatPayloadWithDictation({ streaming: true, batch: true }))
    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "Review" } })
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))
    await waitFor(() => expect(dictationSubscription()).toBeDefined())
    await act(async () => {
      dictationSubscription()?.mixin.connected?.()
      dictationSubscription()?.mixin.received({ type: "transcript_delta", text: "the fail", final: false })
    })
    expect(textarea).toHaveValue("Review the fail")

    await act(async () => {
      dictationSubscription()?.mixin.received({ type: "transcript_delta", text: "the failing grader", final: false })
      dictationSubscription()?.mixin.received({ type: "transcript_delta", text: "the failing grader", final: true })
      dictationSubscription()?.mixin.received({ type: "done" })
    })
    expect(textarea).toHaveValue("Review the failing grader")
  })

  it("prewarms desktop microphone permission before backend recording", async () => {
    installMediaRecorderMock()
    const prewarmMicrophone = vi.fn(() => Promise.resolve({ granted: true }))
    window.syrusShell = {
      dictation: { prewarmMicrophone }
    } as unknown as typeof window.syrusShell
    mockAudioPermission()
    mockDictationFetch(chatPayloadWithDictation({ batch: true }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))

    await waitFor(() => expect(prewarmMicrophone).toHaveBeenCalled())
    expect(navigator.mediaDevices.getUserMedia).toHaveBeenCalled()
    const prewarmOrder = prewarmMicrophone.mock.invocationCallOrder[0]
    const getUserMediaOrder = vi.mocked(navigator.mediaDevices.getUserMedia).mock.invocationCallOrder[0]
    expect(prewarmOrder).toBeLessThan(getUserMediaOrder)
  })

  it("falls back from streaming failure to backend batch transcription", async () => {
    installMediaRecorderMock()
    mockAudioPermission()
    mockDictationFetch(chatPayloadWithDictation({ streaming: true, batch: true, browser: true }), { batchText: "batch fallback text" })
    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))

    await waitFor(() => expect(dictationSubscription()).toBeDefined())
    await act(async () => {
      dictationSubscription()?.mixin.connected?.()
      dictationSubscription()?.mixin.received({ type: "error", message: "stream unavailable" })
    })

    await waitFor(() => expect(textarea).toHaveValue("batch fallback text"))
    expect(dictationBatchRequests).toHaveLength(1)
    const calls = dictationSubscription()?.perform.mock.calls || []
    expect(calls.filter(([, payload]) => payload?.type === "stop")).toHaveLength(0)
  })

  it("preserves progressive text when stream finalization and batch fallback fail", async () => {
    installMediaRecorderMock()
    mockAudioPermission()
    mockDictationFetch(chatPayloadWithDictation({ streaming: true, batch: true }), { batchError: true })
    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "Keep" } })
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))
    await waitFor(() => expect(dictationSubscription()).toBeDefined())
    await act(async () => {
      dictationSubscription()?.mixin.connected?.()
      dictationSubscription()?.mixin.received({ type: "transcript_delta", text: "partial words", final: false })
      dictationSubscription()?.mixin.received({ type: "error", message: "stream unavailable" })
    })

    expect(await screen.findByText("model unavailable")).toBeInTheDocument()
    expect(textarea).toHaveValue("Keep partial words")
    expect(dictationBatchRequests).toHaveLength(1)
  })

  it("does not abort an in-flight batch fallback when the stream tears down", async () => {
    const requests: ControlledDictationXMLHttpRequest[] = []
    class ControlledDictationXMLHttpRequest {
      responseType = ""
      response: unknown = null
      status = 0
      onload: (() => void) | null = null
      onerror: (() => void) | null = null
      onabort: (() => void) | null = null
      aborted = false
      constructor() {
        requests.push(this)
      }
      open() {}
      setRequestHeader() {}
      send() {}
      abort() {
        this.aborted = true
        this.onabort?.()
      }
      respond(text: string) {
        this.status = 200
        this.response = { transcript: { text, source: "backend_batch", confidence: null } }
        this.onload?.()
      }
    }
    vi.stubGlobal("XMLHttpRequest", ControlledDictationXMLHttpRequest)
    installMediaRecorderMock()
    mockAudioPermission()
    const payload = chatPayloadWithDictation({ streaming: true, batch: true })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/speech_to_text/stream" && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse({
            stream: { transport: "action_cable", channel: "ChatDictationChannel", chat_session_id: 8, events: [] }
          })
        )
      }
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") return Promise.resolve(new Response(null, { status: 204 }))
      return Promise.resolve(jsonResponse(payload))
    })
    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))
    await waitFor(() => expect(dictationSubscription()).toBeDefined())
    await act(async () => {
      dictationSubscription()?.mixin.connected?.()
      dictationSubscription()?.mixin.received({ type: "error", message: "stream unavailable" })
    })
    await waitFor(() => expect(requests).toHaveLength(1))

    await act(async () => dictationSubscription()?.mixin.received({ type: "done" }))
    expect(requests[0].aborted).toBe(false)
    await act(async () => requests[0].respond("fallback survived teardown"))

    expect(textarea).toHaveValue("fallback survived teardown")
    expect(requests).toHaveLength(1)
  })

  it("waits for the terminal recorder chunk before final batch transcription", async () => {
    class TerminalChunkMediaRecorder {
      static isTypeSupported() {
        return true
      }

      state: "inactive" | "recording" = "inactive"
      ondataavailable: ((event: BlobEvent) => void) | null = null
      onstop: (() => void) | null = null

      constructor(_stream: MediaStream, _options?: MediaRecorderOptions) {}
      start() {
        this.state = "recording"
      }
      stop() {
        this.state = "inactive"
        window.setTimeout(() => {
          this.ondataavailable?.({ data: new Blob(["a".repeat(512)], { type: "audio/webm" }) } as BlobEvent)
          this.onstop?.()
        }, 0)
      }
    }
    vi.stubGlobal("MediaRecorder", TerminalChunkMediaRecorder)
    mockAudioPermission()
    mockDictationFetch(chatPayloadWithDictation({ batch: true }), { batchText: "terminal chunk text" })
    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))
    fireEvent.click(await screen.findByRole("button", { name: "Stop dictation" }))

    await waitFor(() => expect(textarea).toHaveValue("terminal chunk text"))
  })

  it("does not upload a rapid-stop recording and preserves composer text", async () => {
    class TinyMediaRecorder {
      static isTypeSupported() {
        return true
      }
      state: "inactive" | "recording" = "inactive"
      ondataavailable: ((event: BlobEvent) => void) | null = null
      onstop: (() => void) | null = null
      constructor(_stream: MediaStream, _options?: MediaRecorderOptions) {}
      start() {
        this.state = "recording"
      }
      stop() {
        this.state = "inactive"
        this.ondataavailable?.({ data: new Blob(["tiny"], { type: "audio/webm" }) } as BlobEvent)
        this.onstop?.()
      }
    }
    vi.stubGlobal("MediaRecorder", TinyMediaRecorder)
    mockAudioPermission()
    mockDictationFetch(chatPayloadWithDictation({ batch: true }))
    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "Keep this" } })
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))
    fireEvent.click(await screen.findByRole("button", { name: "Stop dictation" }))

    expect(await screen.findByText("No speech detected.")).toBeInTheDocument()
    expect(textarea).toHaveValue("Keep this")
    expect(dictationBatchRequests).toHaveLength(0)
  })

  it("handles repeated short, long, and rapid-stop cycles without duplicate uploads", async () => {
    installMediaRecorderMock()
    mockAudioPermission()
    mockDictationFetch(chatPayloadWithDictation({ batch: true }), { batchText: "dictated" })
    const now = vi.spyOn(Date, "now")
    now.mockReturnValue(1_000)
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))
    const shortStop = await screen.findByRole("button", { name: "Stop dictation" })
    now.mockReturnValue(3_000)
    fireEvent.click(shortStop)
    await screen.findByRole("button", { name: "Start dictation" })

    now.mockReturnValue(10_000)
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))
    const longStop = await screen.findByRole("button", { name: "Stop dictation" })
    now.mockReturnValue(21_000)
    fireEvent.click(longStop)
    await waitFor(() => expect(dictationBatchRequests).toHaveLength(2))

    const longForm = dictationBatchRequests[1].body as FormData
    expect(longForm.get("duration_seconds")).toBe("11")

    class RapidStopMediaRecorder {
      static isTypeSupported() {
        return true
      }
      state: "inactive" | "recording" = "inactive"
      ondataavailable: ((event: BlobEvent) => void) | null = null
      onstop: (() => void) | null = null
      constructor(_stream: MediaStream, _options?: MediaRecorderOptions) {}
      start() {
        this.state = "recording"
      }
      stop() {
        this.state = "inactive"
        this.ondataavailable?.({ data: new Blob(["tiny"], { type: "audio/webm" }) } as BlobEvent)
        this.onstop?.()
      }
    }
    vi.stubGlobal("MediaRecorder", RapidStopMediaRecorder)
    fireEvent.click(await screen.findByRole("button", { name: "Start dictation" }))
    fireEvent.click(await screen.findByRole("button", { name: "Stop dictation" }))
    await screen.findByText("No speech detected.")

    expect(dictationBatchRequests).toHaveLength(2)
    expect(screen.queryByText("Dictation failed.")).not.toBeInTheDocument()
  })

  it("keeps browser speech recognition active after backend batch transcription fails", async () => {
    installMediaRecorderMock()
    const recognition = installSpeechRecognitionMock()
    mockAudioPermission()
    mockDictationFetch(chatPayloadWithDictation({ batch: true, browser: true }), { batchError: true })
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))
    fireEvent.click(await screen.findByRole("button", { name: "Stop dictation" }))

    await waitFor(() => expect(recognition.lastInstance?.start).toHaveBeenCalled())
    expect(recognition.lastInstance?.stop).not.toHaveBeenCalled()
    expect(screen.getByRole("button", { name: "Stop dictation" })).toBeInTheDocument()
  })

  it("falls back to browser speech recognition when backend modes are absent", async () => {
    const recognition = installSpeechRecognitionMock()
    mockDictationFetch(chatPayloadWithDictation({ browser: true }))
    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "Please" } })
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))

    await act(async () => {
      recognition.lastInstance?.onresult?.({
        resultIndex: 0,
        results: [{ isFinal: true, 0: { transcript: "summarize this" } }]
      })
    })

    await waitFor(() => expect(textarea).toHaveValue("Please summarize this"))
  })

  it("replaces browser interim results without duplicating pre-existing composer text", async () => {
    const recognition = installSpeechRecognitionMock()
    mockDictationFetch(chatPayloadWithDictation({ browser: true }))
    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "Please" } })
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))
    await act(async () => recognition.lastInstance?.onresult?.({ resultIndex: 0, results: [{ isFinal: false, 0: { transcript: "sum" } }] }))
    expect(textarea).toHaveValue("Please sum")
    await act(async () => recognition.lastInstance?.onresult?.({ resultIndex: 0, results: [{ isFinal: false, 0: { transcript: "summarize" } }] }))
    expect(textarea).toHaveValue("Please summarize")
    await act(async () => recognition.lastInstance?.onresult?.({ resultIndex: 0, results: [{ isFinal: true, 0: { transcript: "summarize this" } }] }))
    expect(textarea).toHaveValue("Please summarize this")
  })

  it("keeps browser speech recognition permission errors visible after recognition ends", async () => {
    const recognition = installSpeechRecognitionMock()
    mockDictationFetch(chatPayloadWithDictation({ browser: true }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))

    await act(async () => {
      recognition.lastInstance?.onerror?.({ error: "not-allowed" })
      recognition.lastInstance?.onend?.()
    })

    expect(await screen.findByText("Microphone permission was denied.")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Retry dictation" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Start dictation" })).not.toBeInTheDocument()
  })

  it("shows a permission-denied error when microphone access is rejected", async () => {
    installMediaRecorderMock()
    mockAudioPermission(() => Promise.reject(new DOMException("denied", "NotAllowedError")))
    mockDictationFetch(chatPayloadWithDictation({ batch: true }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))

    expect(await screen.findByText("Microphone permission was denied.")).toBeInTheDocument()
  })

  it("quietly resets to idle without an error toast on no-speech", async () => {
    const recognition = installSpeechRecognitionMock()
    mockDictationFetch(chatPayloadWithDictation({ browser: true }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))

    await act(async () => {
      recognition.lastInstance?.onerror?.({ error: "no-speech" })
    })

    expect(await screen.findByText("No speech detected.")).toBeInTheDocument()
    expect(screen.queryByText("Dictation failed.")).not.toBeInTheDocument()
    expect(await screen.findByRole("button", { name: "Start dictation" })).toBeInTheDocument()
  })

  it("quietly resets to idle without an error toast when aborted follows a user-initiated stop", async () => {
    const recognition = installSpeechRecognitionMock()
    mockDictationFetch(chatPayloadWithDictation({ browser: true }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))
    await screen.findByRole("button", { name: "Stop dictation" })

    fireEvent.click(screen.getByRole("button", { name: "Stop dictation" }))
    await act(async () => {
      recognition.lastInstance?.onerror?.({ error: "aborted" })
    })

    expect(screen.queryByText("Dictation failed.")).not.toBeInTheDocument()
    expect(await screen.findByRole("button", { name: "Start dictation" })).toBeInTheDocument()
  })

  it("shows the error toast when aborted fires without a user-initiated stop", async () => {
    const recognition = installSpeechRecognitionMock()
    mockDictationFetch(chatPayloadWithDictation({ browser: true }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))

    await act(async () => {
      recognition.lastInstance?.onerror?.({ error: "aborted" })
    })

    expect(await screen.findByText("Dictation failed.")).toBeInTheDocument()
  })

  it("shows the error toast for unrecognized error codes", async () => {
    const recognition = installSpeechRecognitionMock()
    mockDictationFetch(chatPayloadWithDictation({ browser: true }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Start dictation" }))

    await act(async () => {
      recognition.lastInstance?.onerror?.({ error: "audio-capture" })
    })

    expect(await screen.findByText("Dictation failed.")).toBeInTheDocument()
  })
})

describe("chat attachment popup", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("renders upload and scratch pad without manual context attachment controls", async () => {
    mockChatRouteFetch()
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Add attachment" }))

    const dialog = screen.getByRole("dialog", { name: "Add attachment" })
    expect(within(dialog).getByRole("button", { name: "Upload file" })).toBeInTheDocument()
    expect(within(dialog).getByRole("button", { name: "Scratch pad" })).toBeInTheDocument()
    for (const label of ["Repo", "Epic", "Job", "Doc"]) {
      expect(within(dialog).queryByRole("button", { name: label })).not.toBeInTheDocument()
    }
  })

  it("keeps the upload file row wired to the hidden file picker", async () => {
    mockChatRouteFetch()
    const inputClickSpy = vi.spyOn(HTMLInputElement.prototype, "click").mockImplementation(() => undefined)

    try {
      renderRoute()

      await screen.findByPlaceholderText("Ask about this repository...")
      fireEvent.click(screen.getByRole("button", { name: "Add attachment" }))
      fireEvent.click(screen.getByRole("button", { name: "Upload file" }))

      expect(inputClickSpy).toHaveBeenCalled()
    } finally {
      inputClickSpy.mockRestore()
    }
  })
})

describe("chat slash commands", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("navigates /jobs to the jobs route", async () => {
    mockChatRouteFetch()
    renderRouteWithLocation()

    await submitSlashCommand("/jobs stale")

    expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/jobs?q=stale")
  })

  it("navigates /job to the Job detail route", async () => {
    mockChatRouteFetch()
    renderRouteWithLocation()

    await submitSlashCommand("/job 42")

    expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/jobs/42")
  })

  it("navigates /epic to the Epic detail route", async () => {
    mockChatRouteFetch()
    renderRouteWithLocation()

    await submitSlashCommand("/epic 7")

    expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/epics/7")
  })

  it("schedules a message immediately when /schedule has time and message args", async () => {
    const fetchMock = mockChatRouteFetch()
    const before = Date.now()
    renderRoute()

    await submitSlashCommand("/schedule 2h check JOB-123")

    await waitFor(() => {
      expect(fetchMock.mock.calls.some(([input]) => String(input) === "/api/v1/app/chats/8/scheduled_messages")).toBe(true)
    })
    const scheduleCall = fetchMock.mock.calls.find(([input]) => String(input) === "/api/v1/app/chats/8/scheduled_messages")
    const scheduledMessage = JSON.parse(scheduleCall?.[1]?.body as string).scheduled_message
    expect(scheduleCall?.[1]?.method).toBe("POST")
    expect(scheduledMessage.body).toBe("check JOB-123")
    expect(new Date(scheduledMessage.fire_at).getTime()).toBeGreaterThanOrEqual(before + 2 * 60 * 60 * 1000)
    expect(new Date(scheduledMessage.fire_at).getTime()).toBeLessThanOrEqual(Date.now() + 2 * 60 * 60 * 1000)
    expect(await screen.findByText(/Message scheduled for/)).toBeInTheDocument()
  })

  it("opens a schedule modal when /schedule is missing args", async () => {
    const fetchMock = mockChatRouteFetch()
    renderRoute()

    await submitSlashCommand("/schedule")

    const dialog = await screen.findByRole("dialog", { name: "Schedule Message" })
    fireEvent.change(within(dialog).getByLabelText("Time"), { target: { value: "30m" } })
    fireEvent.change(within(dialog).getByLabelText("Message"), { target: { value: "Check the landing queue" } })
    fireEvent.click(within(dialog).getByRole("button", { name: "Schedule" }))

    await waitFor(() => {
      expect(fetchMock.mock.calls.some(([input]) => String(input) === "/api/v1/app/chats/8/scheduled_messages")).toBe(true)
    })
    const scheduleCall = fetchMock.mock.calls.find(([input]) => String(input) === "/api/v1/app/chats/8/scheduled_messages")
    expect(JSON.parse(scheduleCall?.[1]?.body as string).scheduled_message.body).toBe("Check the landing queue")
  })

  for (const action of ["pause", "resume", "stop"]) {
    it(`treats bare /goal ${action} as a goal control`, async () => {
      const fetchMock = mockChatRouteFetch(chatPayload({}, { active_goal: chatGoal() }))
      renderRoute()

      await submitSlashCommand(`/goal ${action}`)

      await waitFor(() => {
        expect(fetchMock).toHaveBeenCalledWith(`/api/v1/app/chats/8/goal/${action}`, expect.objectContaining({ method: "POST" }))
      })
      expect(fetchMock.mock.calls.some(([input]) => String(input) === "/api/v1/app/chats/8/goal")).toBe(false)
    })
  }

  for (const [prefix, objective] of [
    ["pause", "pause polling for new issues"],
    ["resume", "resume the migration work"],
    ["stop", "stop flaky tests from failing CI"]
  ] as const) {
    it(`treats /goal ${prefix} with trailing text as a new objective`, async () => {
      const fetchMock = mockChatRouteFetch(chatPayload({}, { active_goal: chatGoal() }))
      renderRoute()

      await submitSlashCommand(`/goal ${objective}`)

      await waitFor(() => {
        expect(fetchMock).toHaveBeenCalledWith("/api/v1/app/chats/8/goal", expect.objectContaining({ method: "PATCH" }))
      })
      const goalCall = fetchMock.mock.calls.find(([input]) => String(input) === "/api/v1/app/chats/8/goal")
      expect(JSON.parse(goalCall?.[1]?.body as string)).toEqual({ goal: { prompt: objective } })
      expect(fetchMock.mock.calls.some(([input]) => String(input) === `/api/v1/app/chats/8/goal/${prefix}`)).toBe(false)
    })
  }

  for (const command of ["/discard JOB-DRAFT-1", "/cancel 42", "/retry 42"]) {
    it(`shows confirmation before executing ${command}`, async () => {
      const fetchMock = mockChatRouteFetch(
        chatPayload({
          messages: [messageWithProposal(9, proposal())]
        })
      )
      renderRoute()

      await submitSlashCommand(command)

      expect(screen.getByText(`Confirm ${command.split(" ")[0]}`)).toBeInTheDocument()
      expect(
        fetchMock.mock.calls.some(
          ([input]) =>
            String(input).includes("/reject") ||
            String(input).includes("/cancel") ||
            String(input).includes("/run_again") ||
            String(input).includes("/whiteboard")
        )
      ).toBe(false)
    })
  }

  it("scrolls the active command into view when navigating with arrow keys", async () => {
    const scrollIntoView = vi.fn()
    Object.defineProperty(HTMLElement.prototype, "scrollIntoView", {
      configurable: true,
      value: scrollIntoView
    })
    mockChatRouteFetch()
    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "/" } })
    fireEvent.keyDown(textarea, { key: "ArrowDown" })

    await waitFor(() => {
      expect(scrollIntoView).toHaveBeenCalledWith({ block: "nearest" })
    })
  })

  it("approves a JOB-prefixed /approve argument after confirmation", async () => {
    const fetchMock = mockChatRouteFetch()
    renderRoute()

    await submitSlashCommand("/approve job-95")

    expect(await screen.findByText("Confirm /approve")).toBeInTheDocument()
    expect(screen.getByText("Approve JOB-95 for landing?")).toBeInTheDocument()
    expect(fetchMock).not.toHaveBeenCalledWith("/api/v1/app/jobs/95/approve", expect.objectContaining({ method: "POST" }))

    fireEvent.click(screen.getByRole("button", { name: "Confirm" }))

    await waitFor(() => {
      expect(fetchMock).toHaveBeenCalledWith(
        "/api/v1/app/jobs/95/approve",
        expect.objectContaining({ method: "POST", body: jsonRequestBody({ expected_revision: 31 }) })
      )
    })
    expect(await screen.findByRole("status")).toHaveTextContent("Job approved")
  })

  it("opens the implemented-job picker for /approve without an ID", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/jobs?state=implemented&repo=acme%2Fwidgets&fields=picker&include_active_work=true&limit=50") {
        return Promise.resolve(
          jsonResponse({
            count: 1,
            jobs: [{ id: 2203, title: "Approve slash command", issue_title: "Approve slash command", state: "implemented", repository_slug: "acme/widgets" }]
          })
        )
      }
      if (path === "/api/v1/app/jobs/2203") {
        return Promise.resolve(jsonResponse({ job: { entity_revision: 47 } }))
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })
    renderRoute()

    await submitSlashCommand("/approve")
    fireEvent.click(await screen.findByText("Approve slash command"))

    expect(screen.getByText("Approve JOB-2203 for landing?")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Confirm" }))

    await waitFor(() => {
      expect(fetchMock).toHaveBeenCalledWith(
        "/api/v1/app/jobs/2203/approve",
        expect.objectContaining({ method: "POST", body: jsonRequestBody({ expected_revision: 47 }) })
      )
    })
  })

  it("opens the job picker for /diff without an ID and sends the selected job prompt", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/jobs?repo=acme%2Fwidgets&fields=picker&include_active_work=true&limit=50") {
        return Promise.resolve(
          jsonResponse({
            count: 1,
            jobs: [
              { id: 2204, title: "Diff slash command", issue_title: "Diff slash command", state: "implemented", repository_slug: "acme/widgets", pr_url: null }
            ]
          })
        )
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })
    renderRoute()

    await submitSlashCommand("/diff")
    fireEvent.click(await screen.findByText("Diff slash command"))

    await waitFor(() => {
      expect(fetchMock).toHaveBeenCalledWith("/api/v1/app/chats/8/message", expect.objectContaining({ method: "POST" }))
    })
    const messageCall = fetchMock.mock.calls.find(([input]) => String(input) === "/api/v1/app/chats/8/message")
    expect(JSON.parse(messageCall?.[1]?.body as string).chat_message.text).toContain("get_job_diff MCP tool for job 2204")
  })
})

describe("chat title layout", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  afterEach(() => {
    vi.restoreAllMocks()
  })

  it("keeps the desktop chat title to one truncating line with the full title available as a tooltip", async () => {
    const title = "Coding: Fix split review diff panes to divide the viewport evenly across a very long chat header"
    mockChatPayload(chatPayload({ chat: { title } }))

    renderRoute()

    const heading = await screen.findByRole("heading", { name: title })
    expect(heading).not.toHaveClass("break-words")
    const titleText = screen.getByTitle(title)
    expect(titleText).toHaveClass("truncate")
    expect(titleText).toHaveClass("flex-1")
  })
})

describe("chat temporal markers", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("renders a timestamp between same-day messages at least five minutes apart", async () => {
    const firstDate = localDateAt(9, 0)
    const secondDate = localDateAt(9, 6)
    mockChatPayload(
      chatPayload({
        messages: [chatMessage(9, "assistant", "First update.", firstDate), chatMessage(10, "assistant", "Second update.", secondDate)]
      })
    )

    renderRoute()

    expect(await screen.findByText("First update.")).toBeInTheDocument()
    expect(screen.getByText(shortTime(secondDate))).toBeInTheDocument()
    expect(screen.getByText(shortTime(secondDate)).closest("[title]")?.getAttribute("title")).toContain("EST")
  })

  it("renders a day divider between messages on different local days", async () => {
    const firstDate = localDateAt(23, 58, -1)
    const secondDate = localDateAt(0, 3)
    mockChatPayload(
      chatPayload({
        messages: [chatMessage(9, "assistant", "Yesterday's note.", firstDate), chatMessage(10, "user", "Today's note.", secondDate)]
      })
    )

    renderRoute()

    expect(await screen.findByText("Yesterday's note.")).toBeInTheDocument()
    expect(screen.getByText(dayLabel(secondDate))).toBeInTheDocument()
  })

  it("does not render an extra timestamp between messages less than five minutes apart", async () => {
    const firstDate = localDateAt(9, 0)
    const secondDate = localDateAt(9, 4)
    mockChatPayload(
      chatPayload({
        messages: [chatMessage(9, "assistant", "First nearby update.", firstDate), chatMessage(10, "assistant", "Second nearby update.", secondDate)]
      })
    )

    renderRoute()

    expect(await screen.findByText("First nearby update.")).toBeInTheDocument()
    expect(screen.getByText(shortTime(firstDate))).toBeInTheDocument()
    expect(screen.queryByText(shortTime(secondDate))).not.toBeInTheDocument()
  })
})

describe("proposal outcome system events", () => {
  beforeEach(() => {
    window.localStorage.clear()
    Object.defineProperty(window, "matchMedia", {
      configurable: true,
      writable: true,
      value: vi.fn((query: string) => ({
        matches: query.includes("min-width: 1024px") || query.includes("pointer: fine"),
        media: query,
        onchange: null,
        addEventListener: vi.fn(),
        removeEventListener: vi.fn(),
        addListener: vi.fn(),
        removeListener: vi.fn(),
        dispatchEvent: vi.fn()
      }))
    })
  })

  afterEach(() => {
    restoreClipboardMock?.()
    restoreClipboardMock = null
    vi.restoreAllMocks()
  })

  it("shows proposal confirmations as system events with copyable job hover-card references", async () => {
    const clipboard = mockClipboardWrite()
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/jobs/88") {
        return Promise.resolve(
          jsonResponse({
            job: {
              id: 88,
              state: "open",
              issue_title: "Map auth",
              issue_body: "Add the auth route map.",
              title_pending: false,
              start_blocked_reason: null,
              start_blocked_details: null
            }
          })
        )
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [
              {
                ...chatMessage(9, "system", 'Proposal confirmed. JOB-88 "Map auth" was created.', localDateAt(9, 0)),
                content: {
                  text: 'Proposal confirmed. JOB-88 "Map auth" was created.',
                  source: "proposal_notification",
                  outcome: "confirmed",
                  acknowledgment: "Confirmed JOB-88."
                },
                bookmarkable: false
              }
            ]
          })
        )
      )
    })

    renderRoute()

    const notice = await screen.findByText((_, element) => element?.textContent === 'Proposal confirmed. JOB-88 "Map auth" was created.')
    expect(notice).toBeInTheDocument()
    expect(notice.closest("[class*='bg-brand']")).toBeNull()
    expect(notice.closest(".flex.justify-center")).toBeInTheDocument()
    const slug = screen.getByRole("button", { name: "Copy JOB-88 to clipboard" })
    fireEvent.click(slug)
    await waitFor(() => expect(clipboard).toHaveBeenCalledWith("JOB-88"))
    fireEvent.mouseEnter(slug.parentElement!)
    expect(await screen.findByText("Add the auth route map.")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Show 1 hidden system message" })).not.toBeInTheDocument()
  })

  it("renders a long system message collapsed to a single-line bubble with an expand/collapse toggle", async () => {
    const longBody =
      'Proposal confirmed. Epic #241 "Workout planning" was created. Child jobs: JOB-211 "Group workout exercises into blocks", JOB-212 "Plan, Goal, and PlannedWorkout models", JOB-213 "Progression engine". The Epic was started; ready child Jobs are dispatching.'
    mockChatPayload(
      chatPayload({
        messages: [
          {
            ...chatMessage(9, "system", longBody, localDateAt(9, 0)),
            content: { text: longBody, source: "proposal_notification", outcome: "confirmed" },
            bookmarkable: false
          }
        ]
      })
    )

    renderRoute()

    const summary = await screen.findByTestId("system-message-summary")
    expect(summary).toHaveTextContent(longBody)
    expect(summary.className).toContain("truncate")
    expect(screen.queryByTestId("system-message-details")).not.toBeInTheDocument()

    const toggle = screen.getByRole("button", { name: "Show system message details" })
    expect(toggle).toHaveAttribute("aria-expanded", "false")

    fireEvent.click(toggle)

    const details = await screen.findByTestId("system-message-details")
    expect(details).toHaveTextContent(longBody)
    const collapseToggle = screen.getByRole("button", { name: "Hide system message details" })
    expect(collapseToggle).toHaveAttribute("aria-expanded", "true")

    fireEvent.click(collapseToggle)

    expect(screen.queryByTestId("system-message-details")).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Show system message details" })).toBeInTheDocument()
  })
})

describe("scoped event evaluator handoffs", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("hides evaluator handoff context while rendering the assistant result", async () => {
    const handoffText = "A scoped Syrus event evaluator decided this event needs a live chat turn."
    mockChatPayload(
      chatPayload({
        messages: [
          {
            ...chatMessage(9, "system", `${handoffText}\n\nEvaluator decision: {"decision":"respond"}`, localDateAt(9, 0)),
            content: {
              text: `${handoffText}\n\nEvaluator decision: {"decision":"respond"}`,
              source: "scoped_event_wakeup",
              kind: "scoped_event_evaluator_handoff",
              scoped_event_wakeup: true
            },
            bookmarkable: false
          },
          chatMessage(10, "assistant", "JOB-252 comments were addressed on PR #23.", localDateAt(9, 1))
        ]
      })
    )

    renderRoute()

    expect(await screen.findByText(/comments were addressed on PR #23/)).toBeInTheDocument()
    expect(screen.queryByText(/A scoped Syrus event evaluator decided/)).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Show 1 hidden system message" })).toBeInTheDocument()
  })
})

describe("dismissed scoped event audit rows", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("reactively collapses a live turn and preserves manual expansion across unrelated updates", async () => {
    const event = {
      id: 41,
      disposition: "active",
      dismissal_reason: null as string | null,
      subject: { kind: "job", id: 7, label: "JOB-7", path: "/jobs/7" },
      created_at: "2026-12-19T12:00:00Z",
      dismissed_at: null as string | null
    }
    const eventMessages = () => [
      { ...chatMessage(9, "system", "Automation prompt", new Date(event.created_at)), bookmarkable: false, scoped_event_turn: { ...event } },
      {
        type: "message",
        id: 10,
        role: "tool_use",
        tool_name: "read_job",
        content: { type: "tool_use", id: "read-1", name: "read_job", input: { job_id: 7 } },
        text: "",
        bookmarkable: false,
        scoped_event_turn: { ...event }
      },
      {
        type: "message",
        id: 11,
        role: "tool_result",
        tool_name: "read_job",
        content: { type: "tool_result", tool_use_id: "read-1", content: "No change" },
        text: "",
        bookmarkable: false,
        scoped_event_turn: { ...event }
      }
    ]
    let currentPayload = chatPayload({ messages: eventMessages() })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input).endsWith("/mark_read") && init?.method === "PATCH") return Promise.resolve(new Response(null, { status: 204 }))
      return Promise.resolve(jsonResponse(currentPayload))
    })

    renderRoute()
    fireEvent.click(await screen.findByRole("button", { name: "Show 1 hidden system message" }))
    expect(await screen.findByText("Automation prompt")).toBeInTheDocument()
    expect(screen.queryByTestId("scoped-event-audit-41")).not.toBeInTheDocument()

    event.disposition = "dismissed"
    event.dismissal_reason = "Nothing changed."
    event.dismissed_at = "2026-12-19T12:01:00Z"
    currentPayload = chatPayload({
      messages: eventMessages(),
      agent_questions: [
        {
          id: 5,
          chat_scoped_event_id: event.id,
          questions: [{ question: "Should the operator intervene?", options: null, multiple: false }],
          asked_at: "2026-12-19T12:00:30Z",
          app_answer_path: "/api/v1/app/chats/8/agent_questions/5/answer"
        }
      ]
    })
    act(() => {
      actionCableSubscriptions
        .find((subscription) => subscription.params.channel === "ChatChannel")
        ?.mixin.received({
          type: "updated",
          resource: "chat",
          id: 8,
          changed: ["messages", "scoped_event_turn"],
          payload: { action: "invalidate" }
        })
    })

    expect(await screen.findByText("Automation prompt")).toBeInTheDocument()
    expect(screen.queryByTestId("scoped-event-audit-41")).not.toBeInTheDocument()

    currentPayload = chatPayload({ messages: eventMessages(), agent_questions: [] })
    act(() => {
      actionCableSubscriptions
        .find((subscription) => subscription.params.channel === "ChatChannel")
        ?.mixin.received({
          type: "updated",
          resource: "chat",
          id: 8,
          changed: ["agent_questions"],
          payload: { action: "invalidate" }
        })
    })

    const disclosure = await screen.findByRole("button", { name: /Automation.*JOB-7 checked.*No update needed/ })
    expect(disclosure).toHaveAttribute("aria-expanded", "false")
    expect(screen.queryByText("Automation prompt")).not.toBeInTheDocument()
    expect(within(screen.getByTestId("scoped-event-audit-41")).getByRole("link", { name: "JOB-7 checked" })).toHaveAttribute("href", "/app-shell/jobs/7")

    fireEvent.click(disclosure)
    expect(disclosure).toHaveAttribute("aria-expanded", "true")
    expect(await screen.findByText("Automation prompt")).toBeInTheDocument()
    expect(screen.getByText("Nothing changed.")).toBeInTheDocument()

    currentPayload = chatPayload({ messages: [...eventMessages(), chatMessage(12, "user", "Unrelated update", new Date("2026-12-19T12:02:00Z"))] })
    act(() => {
      actionCableSubscriptions
        .find((subscription) => subscription.params.channel === "ChatChannel")
        ?.mixin.received({
          type: "updated",
          resource: "chat",
          id: 8,
          changed: ["messages"],
          payload: { action: "invalidate" }
        })
    })

    expect(await screen.findByText("Unrelated update")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: /Automation.*JOB-7 checked.*No update needed/ })).toHaveAttribute("aria-expanded", "true")
    expect(screen.getByText("Automation prompt")).toBeInTheDocument()
  })
})

describe("chat bookmark picker command", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
    Object.defineProperty(HTMLElement.prototype, "scrollIntoView", {
      configurable: true,
      value: vi.fn()
    })
  })

  it("opens a bookmark picker from /bookmarks and renders bookmark labels", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/bookmarks") {
        return Promise.resolve(
          jsonResponse({
            bookmarks: [
              { id: 1, label: "Aqueduct marker", chat_message_id: 9, anchor_message_id: 9 },
              { id: 2, label: "Canal follow-up", chat_message_id: 10, anchor_message_id: 10 }
            ]
          })
        )
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "/bookmarks" } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))

    const dialog = await screen.findByRole("dialog", { name: "Bookmarks" })
    expect(await within(dialog).findByText("Aqueduct marker")).toBeInTheDocument()
    expect(within(dialog).getByText("Canal follow-up")).toBeInTheDocument()
  })

  it("loads bookmark labels on demand when the chat payload did not preload them", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/bookmarks") {
        return Promise.resolve(
          jsonResponse({
            bookmarks: [{ id: 1, label: "Lazy aqueduct marker", chat_message_id: 9, anchor_message_id: 9 }]
          })
        )
      }

      return Promise.resolve(jsonResponse(chatPayload({ bookmarks: [] })))
    })

    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "/bookmarks" } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))

    const dialog = await screen.findByRole("dialog", { name: "Bookmarks" })
    expect(await within(dialog).findByText("Lazy aqueduct marker")).toBeInTheDocument()
    expect(fetchMock).toHaveBeenCalledWith("/api/v1/app/chats/8/bookmarks", expect.anything())
  })

  it("jumps to the selected bookmark and closes the picker", async () => {
    const scrollIntoView = vi.fn()
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/bookmarks") {
        return Promise.resolve(
          jsonResponse({
            bookmarks: [{ id: 1, label: "Aqueduct marker", chat_message_id: 99, anchor_message_id: 9 }]
          })
        )
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "/bookmarks" } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))

    const target = await screen.findByText("Aqueduct marker")
    Object.defineProperty(document.getElementById("message-9"), "scrollIntoView", {
      configurable: true,
      value: scrollIntoView
    })
    fireEvent.click(target)

    await waitFor(() => {
      expect(scrollIntoView).toHaveBeenCalledWith({ block: "start", behavior: "smooth" })
    })
    expect(screen.queryByRole("dialog", { name: "Bookmarks" })).not.toBeInTheDocument()
  })

  it("shows an empty state when the chat has no bookmarks", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/bookmarks") {
        return Promise.resolve(jsonResponse({ bookmarks: [] }))
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "/bookmarks" } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))

    expect(await screen.findByRole("dialog", { name: "Bookmarks" })).toBeInTheDocument()
    expect(await screen.findByText("No bookmarks yet")).toBeInTheDocument()
  })

  it("closes from the backdrop and close button without navigating", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/bookmarks") {
        return Promise.resolve(
          jsonResponse({
            bookmarks: [{ id: 1, label: "Aqueduct marker", chat_message_id: 9, anchor_message_id: 9 }]
          })
        )
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "/bookmarks" } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))

    const firstDialog = await screen.findByRole("dialog", { name: "Bookmarks" })
    fireEvent.click(firstDialog.parentElement!)
    expect(screen.queryByRole("dialog", { name: "Bookmarks" })).not.toBeInTheDocument()

    fireEvent.change(textarea, { target: { value: "/bookmarks" } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))
    expect(await screen.findByRole("dialog", { name: "Bookmarks" })).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Close bookmarks" }))

    expect(screen.queryByRole("dialog", { name: "Bookmarks" })).not.toBeInTheDocument()
  })
})

// Dashboard "Proposed" cards (and origin_chat links on Job/Epic detail pages)
// deep-link into a chat via a #message-<id> URL hash carrying the anchor
// message id -- the same format ProposalCards.tsx already uses for in-chat
// jumps. MessageStream's bookmark-jump machinery (findChatMessageAnchor,
// paging in older messages via loadOlder, then scrollIntoView) is reused
// unchanged; this only covers the new entry point of arriving with the hash
// already set on mount, including a target message that isn't in the first
// page and needs an older-messages fetch first.
describe("deep link to a chat message via URL hash", () => {
  it("loads the older page containing the hash target and scrolls it into view on mount", async () => {
    const scrollIntoView = vi.fn()
    Object.defineProperty(HTMLElement.prototype, "scrollIntoView", {
      configurable: true,
      value: scrollIntoView
    })
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/messages?before=9") {
        return Promise.resolve(
          jsonResponse({
            has_more_older: false,
            messages: [
              {
                type: "message",
                id: 4,
                role: "user",
                tool_name: null,
                content: { text: "What did the aqueduct plan say?" },
                text: "What did the aqueduct plan say?",
                bookmarkable: true
              }
            ]
          })
        )
      }

      return Promise.resolve(jsonResponse(chatPayload({}, { has_more_older: true })))
    })

    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter initialEntries={["/app-shell/chats/8#message-4"]}>
          <Routes>
            <Route element={<ChatRoute />} path="/app-shell/chats/:id" />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    )

    await waitFor(() => {
      expect(fetchMock).toHaveBeenCalledWith("/api/v1/app/chats/8/messages?before=9", expect.anything())
    })

    const target = await screen.findByText("What did the aqueduct plan say?")
    await waitFor(() => {
      expect(scrollIntoView).toHaveBeenCalledWith({ block: "start", behavior: "smooth" })
    })
    expect(target).toBeInTheDocument()
  })
})

describe("pinned messages bar", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
    Object.defineProperty(HTMLElement.prototype, "scrollIntoView", {
      configurable: true,
      value: vi.fn()
    })
  })

  function mockPinsFetch(pins: Array<Record<string, unknown>>, payload = chatPayload()) {
    return vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/pins") {
        return Promise.resolve(jsonResponse({ pins }))
      }

      return Promise.resolve(jsonResponse(payload))
    })
  }

  it("renders up to 3 most-recently-pinned messages newest first, with a hook for the rest", async () => {
    mockPinsFetch([
      { id: 1, chat_message_id: 21, text: "First pinned note.", role: "user" },
      { id: 2, chat_message_id: 22, text: "Second pinned note.", role: "assistant" },
      { id: 3, chat_message_id: 23, text: "Third pinned note.", role: "user" },
      { id: 4, chat_message_id: 24, text: "Fourth pinned note.", role: "assistant" },
      { id: 5, chat_message_id: 25, text: "Fifth pinned note.", role: "user" }
    ])

    renderRoute()

    const bar = await screen.findByTestId("pinned-messages-bar")
    const previews = within(bar).getAllByRole("button", { name: /pinned note\./ })
    expect(previews.map((button) => button.textContent)).toEqual(["Fifth pinned note.", "Fourth pinned note.", "Third pinned note."])
    expect(within(bar).getByRole("button", { name: "+2 more" })).toBeInTheDocument()
  })

  it("renders nothing when the chat has no pinned messages", async () => {
    mockPinsFetch([])
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.queryByTestId("pinned-messages-bar")).not.toBeInTheDocument()
  })

  it("scrolls to and highlights the message when a pinned preview is clicked", async () => {
    const scrollIntoView = vi.fn()
    mockPinsFetch([{ id: 1, chat_message_id: 9, text: "Discuss aqueducts.", role: "assistant" }])

    renderRoute()

    const preview = await screen.findByRole("button", { name: /Discuss aqueducts\./ })
    Object.defineProperty(document.getElementById("message-9"), "scrollIntoView", {
      configurable: true,
      value: scrollIntoView
    })
    fireEvent.click(preview)

    await waitFor(() => {
      expect(scrollIntoView).toHaveBeenCalledWith({ block: "start", behavior: "smooth" })
    })
  })

  it("opens the Pinned workspace tab when the 'view all' affordance is clicked", async () => {
    const pins = [
      { id: 1, chat_message_id: 21, text: "First pinned note.", role: "user", created_at: "2026-08-10T10:00:00Z" },
      { id: 2, chat_message_id: 22, text: "Second pinned note.", role: "assistant", created_at: "2026-08-11T10:00:00Z" },
      { id: 3, chat_message_id: 23, text: "Third pinned note.", role: "user", created_at: "2026-08-12T10:00:00Z" },
      { id: 4, chat_message_id: 24, text: "Fourth pinned note.", role: "assistant", created_at: "2026-08-13T10:00:00Z" },
      { id: 5, chat_message_id: 25, text: "Fifth pinned note.", role: "user", created_at: "2026-08-14T10:00:00Z" }
    ]
    mockPinsFetch(pins)

    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "+2 more" }))

    const workspace = await screen.findByRole("complementary", { name: "Chat workspace" })
    expect(within(workspace).getByRole("button", { name: "Pinned" })).toHaveClass("border-brand")
    const items = within(workspace).getAllByRole("listitem")
    for (const pin of pins) {
      expect(
        items.filter((item) => within(item).queryByText(pin.text)),
        pin.text
      ).toHaveLength(1)
    }
  })
})

describe("chat pending proposal jump banner", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
    Object.defineProperty(HTMLElement.prototype, "scrollIntoView", {
      configurable: true,
      value: vi.fn()
    })
  })

  it("shows the number of pending proposals above compose", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [
              messageWithProposal(9, proposal({ id: 1, title: "Survey aqueduct route" })),
              messageWithProposal(10, proposal({ id: 2, title: "Draft build plan" }))
            ]
          })
        )
      )
    })

    renderRoute()

    expect(await screen.findByText("2 pending proposals")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Jump (1 of 2)" })).toBeInTheDocument()
  })

  it("shows pending proposal count from the chat payload when proposal messages are not loaded", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      if (path === "/api/v1/app/chats/8/messages?before=9") {
        return Promise.resolve(
          jsonResponse({
            has_more_older: false,
            messages: [messageWithProposal(4, proposal({ id: 1, title: "Survey aqueduct route" }))]
          })
        )
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload(
            {
              messages: [
                {
                  type: "message",
                  id: 9,
                  role: "assistant",
                  tool_name: null,
                  content: { text: "Latest update." },
                  text: "Latest update.",
                  bookmarkable: true
                }
              ]
            },
            { has_more_older: true, pending_proposal_count: 1 }
          )
        )
      )
    })

    renderRoute()

    expect(await screen.findByText("1 pending proposal")).toBeInTheDocument()
    const loadEarlier = screen.getByRole("button", { name: "Load earlier messages" })
    fireEvent.click(loadEarlier)

    await waitFor(() => {
      expect(fetchMock).toHaveBeenCalledWith("/api/v1/app/chats/8/messages?before=9", expect.anything())
    })
  })

  it("jumps through pending proposal messages in order", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [
              messageWithProposal(9, proposal({ id: 1, title: "Survey aqueduct route" })),
              messageWithProposal(10, proposal({ id: 2, title: "Draft build plan" }))
            ]
          })
        )
      )
    })

    renderRoute()

    const jump = await screen.findByRole("button", { name: "Jump (1 of 2)" })
    const firstScroll = vi.fn()
    const secondScroll = vi.fn()
    Object.defineProperty(document.getElementById("chat_message_9"), "scrollIntoView", {
      configurable: true,
      value: firstScroll
    })
    Object.defineProperty(document.getElementById("chat_message_10"), "scrollIntoView", {
      configurable: true,
      value: secondScroll
    })

    fireEvent.click(jump)

    expect(firstScroll).toHaveBeenCalledWith({ behavior: "smooth", block: "start" })
    expect(secondScroll).not.toHaveBeenCalled()

    fireEvent.click(await screen.findByRole("button", { name: "Jump (2 of 2)" }))

    expect(secondScroll).toHaveBeenCalledWith({ behavior: "smooth", block: "start" })
  })

  it("counts each pending proposal only once when the same proposal id appears in multiple messages", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [
              messageWithProposal(9, proposal({ id: 1, title: "Survey aqueduct route" })),
              messageWithProposal(10, proposal({ id: 1, title: "Survey aqueduct route" }))
            ]
          })
        )
      )
    })

    renderRoute()

    expect(await screen.findByText("1 pending proposal")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Jump ↑" })).toBeInTheDocument()
  })

  it("does not show the banner for resolved proposals", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [messageWithProposal(9, proposal({ proposed: false, resolved: true, state: "confirmed", state_label: "Confirmed" }))]
          })
        )
      )
    })

    renderRoute()

    expect(await screen.findByText("Discuss proposal 9.")).toBeInTheDocument()
    expect(screen.queryByText("1 pending proposal")).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Jump ↑" })).not.toBeInTheDocument()
  })

  it("clears the banner immediately after confirming a proposal, without waiting for a full refetch", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path.startsWith("/api/v1/app/chats/8/proposals/1/confirm") && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse({
            message: "Proposal confirmed. JOB-99 was created.",
            proposal: proposal({ proposed: false, resolved: true, state: "confirmed", state_label: "Confirmed" }),
            messages: [],
            pending_proposal_count: 0
          })
        )
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload(
            {
              messages: [messageWithProposal(9, proposal())]
            },
            { pending_proposal_count: 1 }
          )
        )
      )
    })

    renderRoute()

    expect(await screen.findByText("1 pending proposal")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Confirm proposal and implement" }))

    await waitFor(() => {
      expect(screen.queryByText("1 pending proposal")).not.toBeInTheDocument()
    })

    const chatPayloadFetches = fetchMock.mock.calls.filter((call) => String(call[0]) === "/api/v1/app/chats/8")
    expect(chatPayloadFetches.length).toBe(1)
  })
})

describe("chat proposal cards", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("renders the proposal slug as a copyable button", async () => {
    Object.assign(navigator, {
      clipboard: { writeText: vi.fn().mockResolvedValue(undefined) }
    })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [messageWithProposal(9, proposal({ slug: "JOB-DRAFT-1" }))]
          })
        )
      )
    })

    renderRoute()

    const copyButton = await screen.findByRole("button", { name: "Copy JOB-DRAFT-1 to clipboard" })
    expect(copyButton).toBeInTheDocument()
    fireEvent.click(copyButton)
    expect(navigator.clipboard.writeText).toHaveBeenCalledWith("JOB-DRAFT-1")
  })

  it("shows an edit button only for proposed proposal cards", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [
              messageWithProposal(9, proposal({ slug: "JOB-DRAFT-1" })),
              messageWithProposal(10, proposal({ id: 2, slug: "JOB-DRAFT-2", proposed: false, resolved: true, state: "confirmed", state_label: "Confirmed" }))
            ]
          })
        )
      )
    })

    renderRoute()

    expect(await screen.findByRole("button", { name: "Edit JOB-DRAFT-1" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Edit JOB-DRAFT-2" })).not.toBeInTheDocument()
  })

  it("opens the edit modal and saves a title change", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/proposals/1" && init?.method === "PATCH") {
        return Promise.resolve(
          jsonResponse(
            chatPayload({
              messages: [messageWithProposal(9, proposal({ title: "Survey north aqueduct" }))]
            })
          )
        )
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [messageWithProposal(9, proposal())]
          })
        )
      )
    })

    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Edit JOB-DRAFT-1" }))
    const dialog = screen.getByRole("dialog", { name: "Edit proposal" })
    expect(dialog.parentElement?.parentElement).toBe(document.body)
    fireEvent.change(screen.getByLabelText("Title"), { target: { value: "Survey north aqueduct" } })
    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    await waitFor(() => {
      expect(fetchMock).toHaveBeenCalledWith("/api/v1/app/chats/8/proposals/1", expect.objectContaining({ method: "PATCH" }))
    })
    const patchCall = fetchMock.mock.calls.find(
      (call) => String(call[0]) === "/api/v1/app/chats/8/proposals/1" && (call[1] as RequestInit | undefined)?.method === "PATCH"
    )
    expect(JSON.parse(String((patchCall?.[1] as RequestInit).body))).toMatchObject({
      proposal: { title: "Survey north aqueduct" }
    })
    expect(await screen.findByText("Survey north aqueduct")).toBeInTheDocument()
  })

  it("removes the target epic from a job proposal in the edit modal", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/proposals/1" && init?.method === "PATCH") {
        return Promise.resolve(
          jsonResponse(
            chatPayload({
              messages: [messageWithProposal(9, proposal({ target_epic_id: null, target_epic_label: null }))]
            })
          )
        )
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [messageWithProposal(9, proposal({ target_epic_id: 42, target_epic_label: "EPIC-42" }))]
          })
        )
      )
    })

    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Edit JOB-DRAFT-1" }))
    const dialog = screen.getByRole("dialog", { name: "Edit proposal" })
    expect(within(dialog).getByText("EPIC-42")).toBeInTheDocument()

    fireEvent.click(within(dialog).getByRole("button", { name: "Remove target epic" }))
    expect(within(dialog).queryByText("EPIC-42")).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    await waitFor(() => {
      expect(fetchMock).toHaveBeenCalledWith("/api/v1/app/chats/8/proposals/1", expect.objectContaining({ method: "PATCH" }))
    })
    const patchCall = fetchMock.mock.calls.find(
      (call) => String(call[0]) === "/api/v1/app/chats/8/proposals/1" && (call[1] as RequestInit | undefined)?.method === "PATCH"
    )
    expect(JSON.parse(String((patchCall?.[1] as RequestInit).body))).toMatchObject({
      proposal: { target_epic_id: null }
    })
  })

  it("closes the edit modal on Escape when the proposal is unchanged", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [messageWithProposal(9, proposal())]
          })
        )
      )
    })

    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Edit JOB-DRAFT-1" }))
    expect(screen.getByRole("dialog", { name: "Edit proposal" })).toBeInTheDocument()

    fireEvent.keyDown(document, { key: "Escape" })

    await waitFor(() => {
      expect(screen.queryByRole("dialog", { name: "Edit proposal" })).not.toBeInTheDocument()
    })
    expect(screen.queryByText("Discard unsaved proposal changes?")).not.toBeInTheDocument()
  })

  it("asks before discarding proposal edits on Escape when fields changed", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [messageWithProposal(9, proposal())]
          })
        )
      )
    })

    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Edit JOB-DRAFT-1" }))
    fireEvent.change(screen.getByLabelText("Title"), { target: { value: "Survey north aqueduct" } })

    fireEvent.keyDown(document, { key: "Escape" })

    expect(await screen.findByText("Discard unsaved proposal changes?")).toBeInTheDocument()
    expect(screen.getByRole("dialog", { name: "Edit proposal" })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Keep editing" }))
    await waitFor(() => {
      expect(screen.queryByText("Discard unsaved proposal changes?")).not.toBeInTheDocument()
    })
    expect(screen.getByRole("dialog", { name: "Edit proposal" })).toBeInTheDocument()

    fireEvent.keyDown(document, { key: "Escape" })
    fireEvent.click(await screen.findByRole("button", { name: "Discard changes" }))

    await waitFor(() => {
      expect(screen.queryByRole("dialog", { name: "Edit proposal" })).not.toBeInTheDocument()
    })
  })

  it("searches proposal dependencies and adds a selected result as a pill", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path.startsWith("/api/v1/app/chats/8/proposals/search")) {
        return Promise.resolve(
          jsonResponse({
            proposals: [{ id: 2, slug: "api-build", title: "Build API", state: "proposed" }]
          })
        )
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [messageWithProposal(9, proposal())]
          })
        )
      )
    })

    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Edit JOB-DRAFT-1" }))
    fireEvent.change(screen.getByPlaceholderText("Search proposals"), { target: { value: "api" } })

    await waitFor(() => {
      expect(fetchMock.mock.calls.some((call) => String(call[0]).startsWith("/api/v1/app/chats/8/proposals/search?q=api"))).toBe(true)
    })
    fireEvent.click(await screen.findByRole("button", { name: /api-build/ }))

    expect(screen.getByText("api-build")).toBeInTheDocument()
  })

  it("does not show edit or reject buttons on child proposals of a withdrawn epic bundle", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [
              messageWithProposal(
                9,
                proposal({
                  kind: "epic",
                  kind_label: "Epic",
                  title: "Plan onboarding",
                  slug: "EPIC-DRAFT-1",
                  proposed: false,
                  resolved: true,
                  state: "withdrawn",
                  state_label: "Withdrawn",
                  epic_bundle: true,
                  active_children_count: 1,
                  children: [
                    {
                      id: 11,
                      title: "Build first step",
                      slug: "JOB-DRAFT-1",
                      body: "Create the first onboarding step.",
                      state: "proposed",
                      state_label: "Pending",
                      proposed: true,
                      repository_slug: "acme/widgets",
                      dependencies: [],
                      app_update_path: "/api/v1/app/chats/8/proposals/11",
                      app_reject_path: "/api/v1/app/chats/8/proposals/11/reject"
                    }
                  ]
                })
              )
            ]
          })
        )
      )
    })

    renderRoute()

    expect(await screen.findByText("Build first step")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Edit JOB-DRAFT-1" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Reject child Job" })).not.toBeInTheDocument()
  })

  it("hides dependency slugs on child proposals of a linear epic", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [
              messageWithProposal(
                9,
                proposal({
                  kind: "epic",
                  kind_label: "Epic",
                  title: "Plan onboarding",
                  slug: "EPIC-DRAFT-1",
                  epic_bundle: true,
                  active_children_count: 2,
                  children: [
                    {
                      id: 11,
                      title: "Build first step",
                      slug: "JOB-DRAFT-1",
                      body: "Create the first onboarding step.",
                      state: "proposed",
                      state_label: "Pending",
                      proposed: true,
                      repository_slug: "acme/widgets",
                      dependencies: ["job-build-second-step"],
                      app_update_path: "/api/v1/app/chats/8/proposals/11",
                      app_reject_path: "/api/v1/app/chats/8/proposals/11/reject"
                    },
                    {
                      id: 12,
                      title: "Build second step",
                      slug: "JOB-DRAFT-2",
                      body: "Create the second onboarding step.",
                      state: "proposed",
                      state_label: "Pending",
                      proposed: true,
                      repository_slug: "acme/widgets",
                      dependencies: [],
                      app_update_path: "/api/v1/app/chats/8/proposals/12",
                      app_reject_path: "/api/v1/app/chats/8/proposals/12/reject"
                    }
                  ]
                })
              )
            ]
          })
        )
      )
    })

    renderRoute()

    expect(await screen.findByText("Build first step")).toBeInTheDocument()
    expect(screen.queryByText(/depends on/)).not.toBeInTheDocument()
  })

  it("shows explicit backlog and implement routes for an Epic proposal", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [
              messageWithProposal(
                9,
                proposal({
                  kind: "epic",
                  kind_label: "Epic",
                  title: "Plan onboarding",
                  slug: "EPIC-DRAFT-1",
                  epic_bundle: true,
                  active_children_count: 0,
                  children: []
                })
              )
            ]
          })
        )
      )
    })

    renderRoute()

    const backlogButton = await screen.findByRole("button", { name: "Confirm proposal to backlog" })
    expect(backlogButton).toHaveTextContent("Backlog")
    expect(backlogButton).toHaveAttribute("title", "Confirm proposal to backlog")
    expect(screen.getByRole("button", { name: "Confirm proposal and implement" })).toHaveTextContent("Implement")
  })

  it("shows explicit backlog and implement routes for an Epic proposal with Jobs", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [
              messageWithProposal(
                9,
                proposal({
                  kind: "epic",
                  kind_label: "Epic",
                  title: "Plan onboarding",
                  slug: "EPIC-DRAFT-1",
                  epic_bundle: true,
                  active_children_count: 1,
                  children: [
                    {
                      id: 11,
                      title: "Build first step",
                      slug: "JOB-DRAFT-1",
                      body: "Create the first onboarding step.",
                      state: "proposed",
                      state_label: "Pending",
                      proposed: true,
                      repository_slug: "acme/widgets",
                      dependencies: [],
                      app_update_path: "/api/v1/app/chats/8/proposals/11",
                      app_reject_path: "/api/v1/app/chats/8/proposals/1/children/11/reject"
                    }
                  ]
                })
              )
            ]
          })
        )
      )
    })

    renderRoute()

    const backlogButton = await screen.findByRole("button", { name: "Confirm proposal to backlog" })
    expect(backlogButton).toHaveTextContent("Backlog")
    expect(backlogButton).toHaveAttribute("title", "Confirm proposal to backlog")
    expect(screen.getByRole("button", { name: "Confirm proposal and implement" })).toHaveTextContent("Implement")
  })

  it("offers Implement on Epic proposals to developers and sends route and start flags", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/bootstrap") {
        return Promise.resolve(jsonResponse({ current_user: developerUser() }))
      }
      if (path.startsWith("/api/v1/app/chats/8/proposals/1/confirm") && init?.method === "POST") {
        return Promise.resolve(jsonResponse(chatPayload({ messages: [] })))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [
              messageWithProposal(
                9,
                proposal({
                  kind: "epic",
                  kind_label: "Epic",
                  title: "Plan onboarding",
                  slug: "EPIC-DRAFT-1",
                  epic_bundle: true,
                  active_children_count: 0,
                  children: []
                })
              )
            ]
          })
        )
      )
    })

    renderRoute()

    const startButton = await screen.findByRole("button", { name: "Confirm proposal and implement" })
    expect(startButton).toHaveTextContent("Implement")
    expect(startButton).toHaveAttribute("title", "Confirm proposal and implement")

    fireEvent.click(startButton)

    await waitFor(() => {
      const confirmCall = fetchMock.mock.calls.find((call) => String(call[0]).startsWith("/api/v1/app/chats/8/proposals/1/confirm"))
      expect(confirmCall).toBeTruthy()
      expect(JSON.parse(confirmCall?.[1]?.body as string)).toEqual({ start: true, route_to_backlog: false })
    })
  })

  it("offers backlog and implement routes to non-developers on Epic proposals", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/bootstrap") {
        return Promise.resolve(jsonResponse({ current_user: { ...developerUser(), role: "product_owner" } }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [
              messageWithProposal(
                9,
                proposal({
                  kind: "epic",
                  kind_label: "Epic",
                  title: "Plan onboarding",
                  slug: "EPIC-DRAFT-1",
                  epic_bundle: true,
                  active_children_count: 0,
                  children: []
                })
              )
            ]
          })
        )
      )
    })

    renderRoute()

    expect(await screen.findByRole("button", { name: "Confirm proposal to backlog" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Confirm proposal and implement" })).toBeInTheDocument()
  })

  it("keeps Epic proposal action labels on one row at mobile width", async () => {
    mockMobileViewport()
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/bootstrap") {
        return Promise.resolve(jsonResponse({ current_user: developerUser() }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [
              messageWithProposal(
                9,
                proposal({
                  kind: "epic",
                  kind_label: "Epic",
                  title: "Plan onboarding",
                  slug: "EPIC-DRAFT-1",
                  epic_bundle: true,
                  active_children_count: 1,
                  children: [
                    {
                      id: 11,
                      title: "Build first step",
                      slug: "JOB-DRAFT-1",
                      body: "Create the first onboarding step.",
                      state: "proposed",
                      state_label: "Pending",
                      proposed: true,
                      repository_slug: "acme/widgets",
                      dependencies: [],
                      app_update_path: "/api/v1/app/chats/8/proposals/11",
                      app_reject_path: "/api/v1/app/chats/8/proposals/1/children/11/reject"
                    }
                  ]
                })
              )
            ]
          })
        )
      )
    })

    renderRoute()

    await screen.findByRole("button", { name: "Confirm proposal to backlog" })
    const footer = screen.getByTestId("proposal-action-footer")
    await within(footer).findByText("Implement")
    expect(footer).toHaveClass("flex-nowrap", "overflow-hidden")
    expect(footer).not.toHaveClass("flex-wrap")
    expect(within(footer).getByText("Backlog")).toBeInTheDocument()
    expect(within(footer).getByText("Implement")).toBeInTheDocument()
    expect(within(footer).getByText("Reject")).toBeInTheDocument()
    for (const button of within(footer).getAllByRole("button")) {
      expect(button).toHaveClass("min-w-0", "flex-1", "whitespace-nowrap")
    }
  })

  it("does not offer Create Epic & Start Implementing on non-Epic proposals", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [messageWithProposal(9, proposal())]
          })
        )
      )
    })

    renderRoute()

    expect(await screen.findByRole("button", { name: "Confirm proposal and implement" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Create Epic & Start Implementing" })).not.toBeInTheDocument()
  })

  it("updates a proposal card loaded via Load earlier messages after confirming it, without a full chat refetch", async () => {
    // Regression test: a proposal scrolled above the latest page lives in
    // MessageStream's separate olderMessages state, not the React Query
    // cache. Confirming it must patch that state directly (via the
    // syrus:proposal-updated event) instead of relying on a refetch that
    // only ever returns the newest page and would never reach this card.
    const confirmedProposal = proposal({
      slug: "JOB-DRAFT-OLD",
      title: "Old scrolled proposal",
      proposed: false,
      resolved: true,
      state: "confirmed",
      state_label: "Confirmed"
    })
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/messages?before=9") {
        return Promise.resolve(
          jsonResponse({
            has_more_older: false,
            messages: [messageWithProposal(4, proposal({ slug: "JOB-DRAFT-OLD", title: "Old scrolled proposal" }))]
          })
        )
      }
      if (path.startsWith("/api/v1/app/chats/8/proposals/1/confirm") && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse({
            message: "Proposal confirmed. JOB-99 was created.",
            proposal: confirmedProposal,
            messages: [],
            pending_proposal_count: 0
          })
        )
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload(
            {
              messages: [
                {
                  type: "message",
                  id: 9,
                  role: "assistant",
                  tool_name: null,
                  content: { text: "Latest update." },
                  text: "Latest update.",
                  bookmarkable: true
                }
              ]
            },
            { has_more_older: true, pending_proposal_count: 1 }
          )
        )
      )
    })

    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Load earlier messages" }))
    fireEvent.click(await screen.findByRole("button", { name: "Confirm proposal and implement" }))

    await waitFor(() => {
      const card = document.getElementById("chat_message_4")
      expect(card).not.toBeNull()
      expect(within(card as HTMLElement).getAllByText("Confirmed").length).toBeGreaterThan(0)
    })
    expect(screen.queryByRole("button", { name: "Confirm proposal and implement" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Reject proposal" })).not.toBeInTheDocument()

    const chatPayloadFetches = fetchMock.mock.calls.filter((call) => String(call[0]) === "/api/v1/app/chats/8")
    expect(chatPayloadFetches.length).toBe(1)
  })
})

describe("chat compose image attachments", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("shows an edit glyph on the annotate thumbnail affordance", async () => {
    mockFetchWithUploads((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(screen.getByLabelText("Chat attachments"), { target: { files: [new File(["pixels"], "screen.png", { type: "image/png" })] } })

    const annotateButton = await screen.findByRole("button", { name: "Annotate screen.png" })
    expect(annotateButton.querySelector("svg")).toBeInTheDocument()
    expect(annotateButton.querySelector("span")).toHaveClass("group-hover:opacity-100", "group-focus-visible:opacity-100")
    expect(screen.getByRole("button", { name: "Remove screen.png" }).querySelector("svg")).toBeInTheDocument()
  })

  it("removes the textarea required constraint when an attachment is present without text", async () => {
    mockChatRouteFetch()
    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    expect(textarea).toBeRequired()

    fireEvent.change(screen.getByLabelText("Chat attachments"), {
      target: { files: [new File(["pixels"], "attach.png", { type: "image/png" })] }
    })

    await screen.findByRole("button", { name: "Remove attach.png" })
    expect(textarea).not.toBeRequired()
  })
})

describe("chat compose attachment persistence across remounts", () => {
  beforeEach(() => {
    window.localStorage.clear()
  })

  it("keeps an in-progress attachment after navigating away from the chat and back", async () => {
    mockDesktopViewport()
    mockChatRouteFetch()
    renderRouteWithAwayLink()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(screen.getByLabelText("Chat attachments"), {
      target: { files: [new File(["pixels"], "kept.png", { type: "image/png" })] }
    })
    await screen.findByRole("button", { name: "Remove kept.png" })

    fireEvent.click(screen.getByText("Go away"))
    await screen.findByText("Away page")

    fireEvent.click(screen.getByText("Go back"))
    await screen.findByPlaceholderText("Ask about this repository...")

    expect(await screen.findByRole("button", { name: "Remove kept.png" })).toBeInTheDocument()
  })

  it("keeps an in-progress attachment when crossing the mobile/desktop breakpoint mid-session", async () => {
    mockChatRouteFetch()
    const viewport = mockDynamicViewport(true)
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(screen.getByLabelText("Chat attachments"), {
      target: { files: [new File(["pixels"], "kept.png", { type: "image/png" })] }
    })
    await screen.findByRole("button", { name: "Remove kept.png" })

    // ChatWorkspace renders an entirely different JSX branch per isDesktop,
    // so flipping it remounts the ChatColumn/Compose subtree — the exact
    // mechanism the bug report described for the breakpoint-crossing trigger.
    act(() => {
      viewport.setDesktop(false)
    })
    await screen.findByPlaceholderText("Ask about this repository...")

    expect(await screen.findByRole("button", { name: "Remove kept.png" })).toBeInTheDocument()
  })
})

describe("chat composer paste-to-attach", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("attaches a pasted image through the same funnel as the picker", async () => {
    mockChatRouteFetch()
    renderRoute()
    const textarea = await screen.findByPlaceholderText("Ask about this repository...")

    const file = new File(["pixels"], "pasted.png", { type: "image/png" })
    fireEvent.paste(textarea, {
      clipboardData: { files: [file], items: [{ kind: "file", type: "image/png", getAsFile: () => file }], getData: () => "" }
    })

    expect(await screen.findByRole("button", { name: "Remove pasted.png" })).toBeInTheDocument()
  })

  it("falls back to clipboard items when files is empty (Safari)", async () => {
    mockChatRouteFetch()
    renderRoute()
    const textarea = await screen.findByPlaceholderText("Ask about this repository...")

    const file = new File(["pixels"], "safari.png", { type: "image/png" })
    fireEvent.paste(textarea, {
      clipboardData: { files: [], items: [{ kind: "file", type: "image/png", getAsFile: () => file }], getData: () => "" }
    })

    expect(await screen.findByRole("button", { name: "Remove safari.png" })).toBeInTheDocument()
  })

  it("leaves plain-text pastes to the browser default", async () => {
    mockChatRouteFetch()
    renderRoute()
    const textarea = await screen.findByPlaceholderText("Ask about this repository...")

    fireEvent.paste(textarea, {
      clipboardData: { files: [], items: [{ kind: "string", type: "text/plain", getAsFile: () => null }], getData: () => "hello" }
    })

    await waitFor(() => {
      expect(screen.queryByRole("button", { name: /^Remove / })).not.toBeInTheDocument()
    })
  })
})

describe("attaching a media gallery image to the composer", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("attaches a media library image (e.g. a Runtime Session screenshot) to the composer through the same funnel as a paste", async () => {
    window.localStorage.setItem("syrus.chat.workspace.collapsed", "false")
    window.localStorage.setItem("syrus.chat.workspace.tab", "files")
    mockFetchWithUploads((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/media") {
        return Promise.resolve(
          jsonResponse({
            snapshots: [],
            chat_images: [
              {
                id: 1,
                title: "runtime-frame.png",
                filename: "runtime-frame.png",
                content_type: "image/png",
                image_url: "/api/v1/app/repository_documents/1/file"
              }
            ],
            typed_artifacts: [],
            whiteboard_has_unsaved_content: false
          })
        )
      }
      if (path === "/api/v1/app/repository_documents/1/file") {
        return Promise.resolve(new Response("pixels", { status: 200, headers: { "Content-Type": "image/png" } }))
      }

      return Promise.resolve(jsonResponse(chatPayload({ chat: { has_chat_images: true } })))
    })

    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Media" }))
    const workspace = screen.getByRole("complementary", { name: "Chat workspace" })
    await within(workspace).findByText("runtime-frame.png")

    fireEvent.click(within(workspace).getByRole("button", { name: "Attach runtime-frame.png to message" }))

    expect(await screen.findByRole("button", { name: "Remove runtime-frame.png" })).toBeInTheDocument()
    expect(await screen.findByText("Added to message composer")).toBeInTheDocument()
  })

  it("attaches a media library image on mobile, where the Media tab and the composer are mutually exclusive views", async () => {
    mockMobileViewport()
    mockFetchWithUploads((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/media") {
        return Promise.resolve(
          jsonResponse({
            snapshots: [],
            chat_images: [
              {
                id: 1,
                title: "runtime-frame.png",
                filename: "runtime-frame.png",
                content_type: "image/png",
                image_url: "/api/v1/app/repository_documents/1/file"
              }
            ],
            typed_artifacts: [],
            whiteboard_has_unsaved_content: false
          })
        )
      }
      if (path === "/api/v1/app/repository_documents/1/file") {
        return Promise.resolve(new Response("pixels", { status: 200, headers: { "Content-Type": "image/png" } }))
      }

      return Promise.resolve(jsonResponse(chatPayload({ chat: { has_chat_images: true } })))
    })

    renderRoute()

    // The mobile single-pane layout renders the Media tab and the composer
    // (under the Chat tab) as mutually exclusive alternatives -- there is no
    // mounted Compose to receive an event while the Media tab is active.
    fireEvent.click(await screen.findByRole("button", { name: "Media" }))
    await screen.findByText("runtime-frame.png")
    expect(screen.queryByRole("textbox", { name: "Ask about this repository..." })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Attach runtime-frame.png to message" }))
    expect(await screen.findByText("Added to message composer")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Chat" }))

    expect(await screen.findByRole("button", { name: "Remove runtime-frame.png" })).toBeInTheDocument()
  })
})

describe("chat message entrance", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("animates only messages that arrive after the initial load", () => {
    expect(shouldAnimateMessageEntrance(10, 5)).toBe(true)
    // History and older pages stay at rest; null ids gate hard.
    expect(shouldAnimateMessageEntrance(5, 5)).toBe(false)
    expect(shouldAnimateMessageEntrance(3, 5)).toBe(false)
    expect(shouldAnimateMessageEntrance(null, 5)).toBe(false)
    expect(shouldAnimateMessageEntrance(10, null)).toBe(false)
  })

  it("renders initially loaded messages at rest", async () => {
    mockChatRouteFetch()

    renderRoute()
    await screen.findByText("Discuss aqueducts.")

    const article = document.getElementById("chat_message_9")
    expect(article).not.toBeNull()
    expect(article!.className).not.toContain("animate-chat-message-in")
  })

  it("never pins a lingering transform after the entrance animation finishes", () => {
    // A "forwards"/"both" fill-mode keeps the animation's final `transform`
    // applied to the message <article> forever. Even a no-op translateY(0)
    // creates a CSS containing block for any `position: fixed` descendant
    // (e.g. the image lightbox modal in MessageCards.tsx), trapping it
    // inside the message bubble instead of covering the viewport.
    const match = tailwindConfigSource.match(/"chat-message-in":\s*"chat-message-in [^"]*"/)
    expect(match).not.toBeNull()
    expect(match![0]).not.toMatch(/\b(both|forwards)\b/)
  })
})

describe("chat message image attachments", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("renders image thumbnails and opens a dismissible lightbox", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [
              {
                type: "message",
                id: 9,
                role: "user",
                tool_name: null,
                content: { text: "Inspect this." },
                text: "Inspect this.",
                bookmarkable: true,
                attachments: [
                  { name: "diagram.png", mime_type: "image/png", url: "/attachments/diagram", size: 6 },
                  { name: "notes.pdf", mime_type: "application/pdf", url: "/attachments/notes", size: 3 },
                  { name: "untrusted.svg", mime_type: "image/svg+xml", url: "/attachments/untrusted", size: 11 },
                  { name: "page.html", mime_type: "text/html", url: "/attachments/page", size: 14 }
                ]
              }
            ]
          })
        )
      )
    })

    renderRoute()

    const thumbnail = await screen.findByRole("button", { name: "Open diagram.png" })
    expect(screen.getByAltText("diagram.png")).toHaveAttribute("src", "/attachments/diagram")
    // Non-image attachments (a PDF) render as a labeled chip, not a thumbnail, so
    // they never leave a blank bubble and are always visible in the transcript.
    expect(screen.getByText("notes.pdf")).toBeInTheDocument()
    expect(screen.queryByAltText("untrusted.svg")).not.toBeInTheDocument()
    expect(screen.getByRole("link", { name: /untrusted.svg/ })).toHaveAttribute("download", "untrusted.svg")
    expect(screen.getByRole("link", { name: /untrusted.svg/ })).toHaveAttribute("href", "/attachments/untrusted")
    expect(screen.getByRole("link", { name: /page.html/ })).toHaveAttribute("download", "page.html")

    fireEvent.click(thumbnail)

    expect(screen.getByRole("dialog", { name: "diagram.png" })).toBeInTheDocument()

    fireEvent.keyDown(window, { key: "Escape" })

    await waitFor(() => {
      expect(screen.queryByRole("dialog", { name: "diagram.png" })).not.toBeInTheDocument()
    })
  })

  it("navigates between multiple image attachments in the lightbox", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [
              {
                type: "message",
                id: 9,
                role: "user",
                tool_name: null,
                content: { text: "Inspect these." },
                text: "Inspect these.",
                bookmarkable: true,
                attachments: [
                  { name: "before.png", mime_type: "image/png", data: "YmVmb3Jl" },
                  { name: "after.png", mime_type: "image/png", data: "YWZ0ZXI=" }
                ]
              }
            ]
          })
        )
      )
    })

    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Open before.png" }))

    expect(screen.getByRole("dialog", { name: "before.png" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Previous image" })).toBeDisabled()
    expect(screen.getByRole("button", { name: "Next image" })).toBeEnabled()

    fireEvent.keyDown(window, { key: "ArrowRight" })

    expect(screen.getByRole("dialog", { name: "after.png" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Previous image" })).toBeEnabled()
    expect(screen.getByRole("button", { name: "Next image" })).toBeDisabled()

    fireEvent.click(screen.getByRole("button", { name: "Previous image" }))

    expect(screen.getByRole("dialog", { name: "before.png" })).toBeInTheDocument()
  })

  it("shows all shared images in the media tab with downloads and lightbox preview", async () => {
    window.localStorage.setItem("syrus.chat.workspace.collapsed", "false")
    window.localStorage.setItem("syrus.chat.workspace.tab", "files")
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      // The media tab sources its gallery from GET /media (the chat's full
      // history), not from the currently loaded `messages` window.
      if (path === "/api/v1/app/chats/8/media") {
        return Promise.resolve(
          jsonResponse({
            snapshots: [],
            chat_images: [
              {
                id: 1,
                title: "diagram.png",
                filename: "diagram.png",
                content_type: "image/png",
                image_url: "/api/v1/app/chats/8/media/chat_images/1/file",
                thumbnail_url: "/api/v1/app/chats/8/media/chat_images/1/thumbnail"
              },
              {
                id: 2,
                title: "mockup.jpg",
                filename: "mockup.jpg",
                content_type: "image/jpeg",
                image_url: "/api/v1/app/chats/8/media/chat_images/2/file",
                thumbnail_url: "/api/v1/app/chats/8/media/chat_images/2/thumbnail"
              }
            ],
            typed_artifacts: [],
            pagination: {
              chat_images: { offset: 0, limit: 24, has_more: true, next_offset: 2 },
              typed_artifacts: { offset: 0, limit: 24, has_more: false, next_offset: null }
            },
            whiteboard_has_unsaved_content: false
          })
        )
      }
      if (path === "/api/v1/app/chats/8/media?chat_images_offset=2") {
        return Promise.resolve(
          jsonResponse({
            snapshots: [],
            chat_images: [
              {
                id: 3,
                title: "more.png",
                filename: "more.png",
                content_type: "image/png",
                image_url: "/api/v1/app/chats/8/media/chat_images/3/file",
                thumbnail_url: "/api/v1/app/chats/8/media/chat_images/3/thumbnail"
              }
            ],
            typed_artifacts: [],
            pagination: {
              chat_images: { offset: 2, limit: 24, has_more: false, next_offset: null },
              typed_artifacts: { offset: 0, limit: 24, has_more: false, next_offset: null }
            },
            whiteboard_has_unsaved_content: false
          })
        )
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            chat: { has_chat_images: true },
            messages: [
              {
                type: "message",
                id: 9,
                role: "user",
                tool_name: null,
                content: { text: "First image." },
                text: "First image.",
                bookmarkable: true,
                attachments: [
                  { name: "diagram.png", mime_type: "image/png", url: "/attachments/diagram", size: 6 },
                  { name: "notes.pdf", mime_type: "application/pdf", url: "/attachments/notes", size: 3 }
                ]
              },
              {
                type: "message",
                id: 10,
                role: "assistant",
                tool_name: null,
                content: { text: "Second image." },
                text: "Second image.",
                bookmarkable: true,
                attachments: [{ name: "mockup.jpg", mime_type: "image/jpeg", url: "/attachments/mockup", size: 4 }]
              }
            ]
          })
        )
      )
    })

    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Media" }))

    const workspace = screen.getByRole("complementary", { name: "Chat workspace" })
    expect(await within(workspace).findByText("diagram.png")).toBeInTheDocument()
    expect(within(workspace).getByRole("img", { name: "diagram.png" })).toHaveAttribute("src", "/api/v1/app/chats/8/media/chat_images/1/thumbnail")
    expect(within(workspace).getByText("mockup.jpg")).toBeInTheDocument()

    const download = within(workspace).getByRole("link", { name: "Download diagram.png" })
    expect(download).toHaveAttribute("href", "/api/v1/app/chats/8/media/chat_images/1/file")
    expect(download).toHaveAttribute("download", "diagram.png")

    fireEvent.click(within(workspace).getByRole("button", { name: "Load more images" }))
    expect(await within(workspace).findByText("more.png")).toBeInTheDocument()

    fireEvent.click(within(workspace).getByRole("button", { name: "Open mockup.jpg" }))

    expect(screen.getByRole("dialog", { name: "mockup.jpg" })).toBeInTheDocument()
  })

  it("keeps Chat active when a user-uploaded screenshot first enables Media on mobile", async () => {
    mockMobileViewport()
    mockFetchWithUploads((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/message" && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse(
            chatPayload({
              chat: { chat_image_count: 1, has_chat_images: true }
            })
          )
        )
      }
      if (path === "/api/v1/app/chats/8/media") {
        return Promise.resolve(
          jsonResponse({
            snapshots: [],
            chat_images: [
              { id: 1, title: "uploaded.png", filename: "uploaded.png", content_type: "image/png", image_url: "/api/v1/app/chats/8/media/chat_images/1/file" }
            ],
            typed_artifacts: [],
            whiteboard_has_unsaved_content: false
          })
        )
      }
      if (path === "/api/v1/app/chats/8") {
        return Promise.resolve(
          jsonResponse(
            chatPayload({
              chat: { chat_image_count: 0, has_chat_images: false }
            })
          )
        )
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()

    await screen.findByText("Discuss aqueducts.")
    expect(screen.queryByRole("button", { name: "Media" })).not.toBeInTheDocument()

    fireEvent.change(screen.getByLabelText("Chat attachments"), {
      target: { files: [new File(["pixels"], "uploaded.png", { type: "image/png" })] }
    })
    await screen.findByRole("button", { name: "Remove uploaded.png" })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))

    expect(await screen.findByRole("button", { name: /^Media\s*1 new item$/ })).toBeInTheDocument()
    expect(screen.getByPlaceholderText("Ask about this repository...")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: /^Media/ }))
    const workspace = await screen.findByRole("complementary", { name: "Chat workspace" })
    expect(await within(workspace).findByText("uploaded.png")).toBeInTheDocument()
  })

  it("reports user image attachments before publishing the updated chat payload", async () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const key = chatQueryKey(8, "")
    const events: string[] = []
    const unsubscribe = queryClient.getQueryCache().subscribe(() => {
      if (queryClient.getQueryData<ChatPayload>(key)?.chat.chat_image_count === 1) events.push("published")
    })
    const onMessageSent = vi.fn(() => {
      events.push("sent")
    })
    mockFetchWithUploads((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/message" && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse(
            chatPayload({
              chat: { chat_image_count: 1, has_chat_images: true }
            })
          )
        )
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })

    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={["/app-shell/chats/8"]}>
          <Compose
            chatId="8"
            commandHandlers={{ openBookmarks: vi.fn(), openSettings: vi.fn() }}
            onMessageSent={onMessageSent}
            onNotice={vi.fn()}
            payload={chatPayload() as unknown as ChatPayload}
            prefix="/app-shell"
            queryKey={chatQueryKey(8, "")}
          />
        </MemoryRouter>
      </QueryClientProvider>
    )

    fireEvent.change(screen.getByLabelText("Chat attachments"), {
      target: { files: [new File(["pixels"], "uploaded.png", { type: "image/png" })] }
    })
    await screen.findByRole("button", { name: "Remove uploaded.png" })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))

    await waitFor(() => expect(onMessageSent).toHaveBeenCalledWith(expect.objectContaining({ hadImageAttachments: true })))
    await waitFor(() => expect(events).toContain("published"))
    unsubscribe()
    expect(events.indexOf("sent"), "The composer must report the attachment before the new media count is published").toBeLessThan(events.indexOf("published"))
  })

  it("keeps a collapsed workspace collapsed and signals new media on the open button", async () => {
    window.localStorage.setItem("syrus.chat.workspace.collapsed", "true")
    let chatFetches = 0
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") return Promise.resolve(new Response(null, { status: 204 }))
      if (path === "/api/v1/app/chats/8") {
        chatFetches += 1
        return Promise.resolve(jsonResponse(chatPayload({ chat: { chat_image_count: chatFetches > 1 ? 2 : 1, has_chat_images: true } })))
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()

    await screen.findByText("Discuss aqueducts.")
    expect(screen.queryByTestId("workspace-open-attention")).not.toBeInTheDocument()

    act(() => {
      actionCableSubscriptions
        .find((subscription) => subscription.params.channel === "ChatChannel")
        ?.mixin.received({ type: "updated", resource: "chat", id: 8, changed: ["media"] })
    })

    expect(await screen.findByTestId("workspace-open-attention")).toHaveTextContent("Workspace has new activity")
    expect(screen.queryByRole("complementary", { name: "Chat workspace" })).not.toBeInTheDocument()
  })

  it("badges a first media tab without selecting it when an open desktop workspace starts with no tabs", async () => {
    window.localStorage.setItem("syrus.chat.workspace.collapsed", "false")
    let chatFetches = 0
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") return Promise.resolve(new Response(null, { status: 204 }))
      if (path === "/api/v1/app/chats/8") {
        chatFetches += 1
        return Promise.resolve(jsonResponse(chatPayload({ chat: { chat_image_count: chatFetches > 1 ? 1 : 0, has_chat_images: chatFetches > 1 } })))
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()

    await screen.findByText("Discuss aqueducts.")
    act(() => {
      actionCableSubscriptions
        .find((subscription) => subscription.params.channel === "ChatChannel")
        ?.mixin.received({ type: "updated", resource: "chat", id: 8, changed: ["media"] })
    })

    const workspace = await screen.findByRole("complementary", { name: "Chat workspace" })
    const mediaTab = await within(workspace).findByRole("button", { name: /^Media\s*1 new item$/ })
    expect(mediaTab).not.toHaveClass("text-brand")
    expect(within(workspace).getByTestId("workspace-tab-badge")).toBeInTheDocument()
  })

  it("badges Media instead of switching to it when a runtime screenshot adds another chat image", async () => {
    window.localStorage.setItem("syrus.chat.workspace.collapsed", "false")
    window.localStorage.setItem("syrus.chat.workspace.tab", "plugin:whiteboard.canvas")
    let chatFetches = 0
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/media") {
        return Promise.resolve(
          jsonResponse({
            snapshots: [],
            chat_images: [
              { id: 1, title: "uploaded.png", filename: "uploaded.png", content_type: "image/png", image_url: "/api/v1/app/chats/8/media/chat_images/1/file" },
              {
                id: 2,
                title: "runtime-capture.png",
                filename: "runtime-capture.png",
                content_type: "image/png",
                image_url: "/api/v1/app/chats/8/media/chat_images/2/file"
              }
            ],
            typed_artifacts: [],
            whiteboard_has_unsaved_content: false
          })
        )
      }
      if (path === "/api/v1/app/chats/8") {
        chatFetches += 1
        return Promise.resolve(
          jsonResponse(
            chatPayload({
              chat: { chat_image_count: chatFetches > 1 ? 2 : 1, has_chat_images: true }
            })
          )
        )
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()

    await screen.findByText("Discuss aqueducts.")
    const workspace = await screen.findByRole("complementary", { name: "Chat workspace" })
    expect(await within(workspace).findByRole("button", { name: "Whiteboard" })).toBeInTheDocument()

    act(() => {
      actionCableSubscriptions
        .find((subscription) => subscription.params.channel === "ChatChannel")
        ?.mixin.received({
          type: "updated",
          resource: "chat",
          id: 8,
          changed: ["media"]
        })
    })

    const mediaTab = await within(workspace).findByRole("button", { name: /^Media\s*1 new item$/ })
    expect(within(workspace).queryByText("runtime-capture.png")).not.toBeInTheDocument()
    expect(within(workspace).getByRole("button", { name: "Whiteboard" })).toHaveClass("text-brand")

    // A second addition accumulates, and viewing the tab clears the badge.
    fireEvent.click(mediaTab)
    expect(await within(workspace).findByText("runtime-capture.png")).toBeInTheDocument()
    expect(within(workspace).getByRole("button", { name: "Media" })).toBeInTheDocument()
    expect(within(workspace).queryByTestId("workspace-tab-badge")).not.toBeInTheDocument()
  })

  it("hides the media tab and falls back to another tab when no media has been shared", async () => {
    window.localStorage.setItem("syrus.chat.workspace.collapsed", "false")
    window.localStorage.setItem("syrus.chat.workspace.tab", "media")
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()

    const workspace = await screen.findByRole("complementary", { name: "Chat workspace" })
    expect(within(workspace).queryByRole("button", { name: "Media" })).not.toBeInTheDocument()
    expect(screen.queryByText("No media shared yet.")).not.toBeInTheDocument()
  })

  it("includes media in the mobile chat tab list once there is something to show", async () => {
    mockMobileViewport()
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            chat: { has_chat_images: true },
            messages: [
              {
                type: "message",
                id: 9,
                role: "user",
                tool_name: null,
                content: { text: "Screenshot." },
                text: "Screenshot.",
                bookmarkable: true,
                attachments: [{ name: "diagram.png", mime_type: "image/png", url: "/attachments/diagram", size: 6 }]
              }
            ]
          })
        )
      )
    })

    renderRoute()

    expect(await screen.findByRole("button", { name: "Media" })).toBeInTheDocument()
  })
})

describe("chat jobs tab", () => {
  beforeEach(() => {
    window.localStorage.clear()
    window.localStorage.setItem("syrus.chat.workspace.collapsed", "false")
    mockDesktopViewport()
  })

  it("does not show the Jobs tab when there are no confirmed proposals", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(jsonResponse(chatPayload({ chat: { confirmed_proposal_count: 0 } })))
    })

    renderRoute()

    await screen.findByText("Discuss aqueducts.")
    expect(screen.queryByRole("button", { name: "Jobs" })).not.toBeInTheDocument()
  })

  it("shows the Jobs tab when there is at least one confirmed proposal", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/job_status") {
        return Promise.resolve(jsonResponse([]))
      }

      return Promise.resolve(jsonResponse(chatPayload({ chat: { confirmed_proposal_count: 1 } })))
    })

    renderRoute()

    await screen.findByText("Discuss aqueducts.")
    expect(await screen.findByRole("button", { name: "Jobs" })).toBeInTheDocument()
  })

  it("shows the Jobs tab when there is at least one linked direct job", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/job_status") {
        return Promise.resolve(jsonResponse([]))
      }

      return Promise.resolve(jsonResponse(chatPayload({ chat: { confirmed_proposal_count: 0, linked_direct_job_count: 1 } })))
    })

    renderRoute()

    await screen.findByText("Discuss aqueducts.")
    expect(await screen.findByRole("button", { name: "Jobs" })).toBeInTheDocument()
  })

  it("shows the job status panel content when the Jobs tab is active", async () => {
    window.localStorage.setItem("syrus.chat.workspace.tab", "jobs")
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/job_status") {
        return Promise.resolve(jsonResponse([]))
      }

      return Promise.resolve(jsonResponse(chatPayload({ chat: { confirmed_proposal_count: 2 } })))
    })

    renderRoute()

    expect(await screen.findByText("No confirmed proposals yet.")).toBeInTheDocument()
  })

  it("reveals and badges the Jobs tab without selecting it after confirming the first job proposal", async () => {
    window.localStorage.setItem("syrus.chat.workspace.collapsed", "false")
    window.localStorage.setItem("syrus.chat.workspace.tab", "plugin:whiteboard.canvas")
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/job_status") {
        return Promise.resolve(jsonResponse([]))
      }
      if (path.startsWith("/api/v1/app/chats/8/proposals/1/confirm") && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse({
            message: "Proposal confirmed. JOB-99 was created.",
            proposal: proposal({ proposed: false, resolved: true, state: "confirmed", state_label: "Confirmed" }),
            messages: [],
            pending_proposal_count: 0
          })
        )
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            chat: { confirmed_proposal_count: 0 },
            messages: [messageWithProposal(9, proposal())]
          })
        )
      )
    })

    renderRoute()

    await screen.findByText("Discuss proposal 9.")
    expect(screen.queryByRole("button", { name: "Jobs" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Confirm proposal and implement" }))

    const jobsTab = await screen.findByRole("button", { name: /^Jobs\s*1 new item$/ })
    expect(screen.queryByText("No confirmed proposals yet.")).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Whiteboard" })).toHaveClass("text-brand")

    fireEvent.click(jobsTab)

    expect(await screen.findByText("No confirmed proposals yet.")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Jobs" })).toBeInTheDocument()
  })

  it("keeps Chat selected on mobile after confirming the first job proposal", async () => {
    mockMobileViewport()
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/job_status") {
        return Promise.resolve(jsonResponse([]))
      }
      if (path.startsWith("/api/v1/app/chats/8/proposals/1/confirm") && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse({
            message: "Proposal confirmed. JOB-99 was created.",
            proposal: proposal({ proposed: false, resolved: true, state: "confirmed", state_label: "Confirmed" }),
            messages: [],
            pending_proposal_count: 0
          })
        )
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            chat: { confirmed_proposal_count: 0 },
            messages: [messageWithProposal(9, proposal())]
          })
        )
      )
    })

    renderRoute()

    await screen.findByText("Discuss proposal 9.")
    expect(screen.queryByRole("button", { name: "Jobs" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Confirm proposal and implement" }))

    const mobileTabs = screen.getByRole("navigation", { name: "Chat mobile tabs" })
    await waitFor(() => expect(within(mobileTabs).getByRole("button", { name: /^Jobs\s*1 new item$/ })).toBeInTheDocument())
    expect(within(mobileTabs).getByRole("button", { name: "Chat" })).toHaveClass("text-brand")
    expect(screen.getByPlaceholderText("Ask about this repository...")).toBeInTheDocument()
    expect(screen.queryByText("No confirmed proposals yet.")).not.toBeInTheDocument()

    fireEvent.click(within(mobileTabs).getByRole("button", { name: /^Jobs/ }))

    expect(await screen.findByText("No confirmed proposals yet.")).toBeInTheDocument()
    expect(within(mobileTabs).getByRole("button", { name: "Jobs" })).toBeInTheDocument()
  })

  it("keeps the Jobs tab available on mobile after confirming a pending job proposal to backlog", async () => {
    mockMobileViewport()
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/job_status") {
        return Promise.resolve(jsonResponse({ pending_proposals: [], items: [] }))
      }
      if (path.startsWith("/api/v1/app/chats/8/proposals/1/confirm") && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse({
            message: "Proposal confirmed. JOB-99 was created.",
            proposal: proposal({
              proposed: false,
              resolved: true,
              state: "confirmed",
              state_label: "Confirmed",
              route_to_backlog: true,
              materialized: { kind: "job", job_id: 99, job_title: "Survey aqueduct route", job_state: "open" }
            }),
            messages: [],
            pending_proposal_count: 0
          })
        )
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload(
            {
              chat: { confirmed_proposal_count: 0 },
              messages: [messageWithProposal(9, proposal({ route_to_backlog: true }))]
            },
            { pending_proposal_count: 1 }
          )
        )
      )
    })

    renderRoute()

    await screen.findByText("Discuss proposal 9.")
    const mobileTabs = screen.getByRole("navigation", { name: "Chat mobile tabs" })
    expect(within(mobileTabs).getByRole("button", { name: "Jobs" })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Confirm proposal to backlog" }))

    await waitFor(() => expect(within(mobileTabs).getByRole("button", { name: /^Jobs\s*1 new item$/ })).toBeInTheDocument())
    expect(within(mobileTabs).getByRole("button", { name: "Chat" })).toHaveClass("text-brand")
    expect(screen.getByPlaceholderText("Ask about this repository...")).toBeInTheDocument()

    fireEvent.click(within(mobileTabs).getByRole("button", { name: /^Jobs/ }))

    expect(await screen.findByText("No confirmed proposals yet.")).toBeInTheDocument()
  })
})

describe("chat pinned tab", () => {
  beforeEach(() => {
    window.localStorage.clear()
    window.localStorage.setItem("syrus.chat.workspace.collapsed", "false")
    mockDesktopViewport()
  })

  function mockPinsFetch(pins: Array<Record<string, unknown>>, payload = chatPayload()) {
    return vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/pins") {
        return Promise.resolve(jsonResponse({ pins }))
      }

      return Promise.resolve(jsonResponse(payload))
    })
  }

  it("does not show the Pinned tab when there are no pinned messages", async () => {
    mockPinsFetch([])

    renderRoute()

    await screen.findByText("Discuss aqueducts.")
    await waitFor(() => {
      expect(screen.queryByRole("button", { name: "Pinned" })).not.toBeInTheDocument()
    })
  })

  it("shows the Pinned tab when there is at least one pinned message", async () => {
    mockPinsFetch([{ id: 1, chat_message_id: 9, text: "Discuss aqueducts.", role: "assistant" }])

    renderRoute()

    expect(await screen.findByRole("button", { name: "Pinned" })).toBeInTheDocument()
  })
})

describe("repositoryless chat compose", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("invites open-ended chat and allows submit without an attached repository", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(jsonResponse(chatPayload({ chat: { repository: null }, messages: [] })))
    })

    renderRoute()

    expect(await screen.findByText("Ask anything, or attach a repository for code context.")).toBeInTheDocument()
    const textarea = await screen.findByPlaceholderText("Ask anything — or attach a repository to give the agent context...")
    fireEvent.change(textarea, { target: { value: "Can you help me plan a release?" } })

    expect(screen.getByRole("button", { name: "Send message" })).toBeEnabled()
  })
})

describe("chat settings gear button", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("renders a gear button with aria-label 'Chat settings' in the header", async () => {
    mockChatRouteFetch()
    renderRoute()

    expect(await screen.findByRole("button", { name: "Chat settings" })).toBeInTheDocument()
  })

  it("opens the settings dialog when the gear button is clicked", async () => {
    mockChatRouteFetch()
    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Chat settings" }))

    expect(await screen.findByRole("dialog", { name: "Chat settings" })).toBeInTheDocument()
  })

  it("does not render the gear button on mobile where the header is hidden", async () => {
    mockMobileViewport()
    mockChatRouteFetch()
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.queryByRole("button", { name: "Chat settings" })).not.toBeInTheDocument()
  })

  it("opens the settings dialog from the /settings slash command", async () => {
    mockChatRouteFetch()
    renderRoute()

    await submitSlashCommand("/settings")

    expect(await screen.findByRole("dialog", { name: "Chat settings" })).toBeInTheDocument()
  })
})

describe("chat slash commands", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("copies the last assistant response to the clipboard", async () => {
    const writeText = vi.fn().mockResolvedValue(undefined)
    Object.defineProperty(navigator, "clipboard", {
      configurable: true,
      value: { writeText }
    })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [
              {
                type: "message",
                id: 9,
                role: "assistant",
                tool_name: null,
                content: { text: "First assistant response." },
                text: "First assistant response.",
                bookmarkable: true
              },
              {
                type: "message",
                id: 10,
                role: "user",
                tool_name: null,
                content: { text: "Thanks." },
                text: "Thanks.",
                bookmarkable: true
              },
              {
                type: "message",
                id: 11,
                role: "assistant",
                tool_name: null,
                content: { text: "Latest assistant response." },
                text: "Latest assistant response.",
                bookmarkable: true
              }
            ]
          })
        )
      )
    })

    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "/copy" } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))

    expect(writeText).toHaveBeenCalledWith("Latest assistant response.")
    expect(await screen.findByText("Copied to clipboard")).toBeInTheDocument()
  })

  it("does not render assistant messages with empty text (thinking-only turns)", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }

      return Promise.resolve(
        jsonResponse(
          chatPayload({
            messages: [
              {
                type: "message",
                id: 9,
                role: "assistant",
                tool_name: null,
                content: { text: "" },
                text: "",
                bookmarkable: true
              },
              {
                type: "message",
                id: 10,
                role: "assistant",
                tool_name: null,
                content: { text: "Here is the answer." },
                text: "Here is the answer.",
                bookmarkable: true
              }
            ]
          })
        )
      )
    })

    renderRoute()

    expect(await screen.findByText("Here is the answer.")).toBeInTheDocument()
    expect(document.getElementById("chat_message_9")).not.toBeInTheDocument()
    expect(document.getElementById("chat_message_10")).toBeInTheDocument()
  })
})

describe("composer next-step suggestion", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  function findComposerTextarea() {
    return screen.findByRole("textbox")
  }

  function stubGhostSuggestionMeasurements({ buttonHeight = 0, textHeight }: { buttonHeight?: number; textHeight: number }) {
    const scrollHeightDescriptor = Object.getOwnPropertyDescriptor(window.HTMLElement.prototype, "scrollHeight")
    const originalGetBoundingClientRect = window.HTMLElement.prototype.getBoundingClientRect
    Object.defineProperty(window.HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get() {
        if (this instanceof HTMLElement && this.dataset.testid === "chat-suggestion-ghost-text") return textHeight
        return scrollHeightDescriptor?.get?.call(this) ?? 0
      }
    })
    window.HTMLElement.prototype.getBoundingClientRect = function getBoundingClientRect() {
      if (this instanceof HTMLElement && this.dataset.testid === "chat-suggestion-accept-button") {
        return {
          height: buttonHeight,
          width: buttonHeight,
          top: 0,
          left: 0,
          right: buttonHeight,
          bottom: buttonHeight,
          x: 0,
          y: 0,
          toJSON: () => ({})
        } as DOMRect
      }

      return originalGetBoundingClientRect.call(this)
    }

    return () => {
      window.HTMLElement.prototype.getBoundingClientRect = originalGetBoundingClientRect
      if (scrollHeightDescriptor) {
        Object.defineProperty(window.HTMLElement.prototype, "scrollHeight", scrollHeightDescriptor)
      } else {
        Reflect.deleteProperty(window.HTMLElement.prototype, "scrollHeight")
      }
    }
  }

  it("renders the suggestion as ghost text with a tappable accept button when the composer is empty", async () => {
    mockChatRouteFetch(chatPayload({ chat: { suggested_next_step: "Create an Epic from these findings" } }))

    renderRoute()

    const ghost = await screen.findByTestId("chat-suggestion-ghost")
    expect(ghost).toHaveTextContent("Create an Epic from these findings")
    const acceptButton = within(ghost).getByRole("button", { name: "Accept suggested message: Create an Epic from these findings" })
    expect(acceptButton).toBeInTheDocument()
    expect(acceptButton).toHaveClass("grid", "place-items-center")
    expect(acceptButton.className).not.toMatch(/\bborder(?:-|$)/)
    expect(
      screen.getByText("Suggested next message: Create an Epic from these findings. Tap the suggestion button or press Tab to accept.")
    ).toBeInTheDocument()
  })

  it("sizes short ghost suggestions to their content instead of reserving the row limit", async () => {
    mockMobileViewport()
    const restoreMeasurements = stubGhostSuggestionMeasurements({ buttonHeight: 32, textHeight: 20 })
    mockChatRouteFetch(chatPayload({ chat: { suggested_next_step: "Check whether these rows need a second bug" } }))

    try {
      renderRoute()

      const ghostText = await screen.findByTestId("chat-suggestion-ghost-text")
      const textarea = await findComposerTextarea()

      expect(ghostText).toHaveTextContent("Check whether these rows need a second bug")
      expect(screen.getByTestId("chat-suggestion-accept-button").getBoundingClientRect().height).toBe(32)
      expect(textarea).toHaveStyle({ height: "32px", overflowY: "hidden" })
    } finally {
      restoreMeasurements()
    }
  })

  it("wraps long ghost suggestions and keeps them scrollable within the composer row limit", async () => {
    mockMobileViewport()
    const restoreMeasurements = stubGhostSuggestionMeasurements({ buttonHeight: 32, textHeight: 180 })
    const longSuggestion = [
      "Draft a follow-up to expose PR coverage in the Source diff settings too.",
      "Mention that operators should open the review diff, use the settings gear, and check the metric gutter dropdown."
    ].join(" ")
    mockChatRouteFetch(chatPayload({ chat: { suggested_next_step: longSuggestion } }))

    try {
      renderRoute()

      const ghostText = await screen.findByTestId("chat-suggestion-ghost-text")
      const textarea = await findComposerTextarea()

      expect(ghostText).toHaveTextContent(longSuggestion)
      expect(ghostText).toHaveClass("pointer-events-auto", "max-h-full", "whitespace-pre-wrap", "break-words", "overflow-y-auto")
      expect(ghostText).not.toHaveClass("truncate")
      expect(textarea).toHaveStyle({ height: "100px", overflowY: "auto" })
    } finally {
      restoreMeasurements()
    }
  })

  it("does not render ghost text when no suggestion is stored", async () => {
    mockChatRouteFetch(chatPayload())

    renderRoute()

    expect(await screen.findByText("Discuss aqueducts.")).toBeInTheDocument()
    expect(screen.queryByTestId("chat-suggestion-ghost")).not.toBeInTheDocument()
  })

  it("fills the composer with the suggestion on Tab after the grace period", async () => {
    mockChatRouteFetch(chatPayload({ chat: { suggested_next_step: "Create an Epic from these findings" } }))

    renderRoute()

    await screen.findByTestId("chat-suggestion-ghost")
    const textarea = await findComposerTextarea()
    const nowSpy = vi.spyOn(Date, "now").mockReturnValue(Date.now() + 300)
    fireEvent.keyDown(textarea, { key: "Tab" })
    nowSpy.mockRestore()

    expect(textarea).toHaveValue("Create an Epic from these findings")
    expect(screen.queryByTestId("chat-suggestion-ghost")).not.toBeInTheDocument()
  })

  it("fills the composer with the suggestion when tapping the mobile accept button", async () => {
    mockMobileViewport()
    mockChatRouteFetch(chatPayload({ chat: { suggested_next_step: "Create an Epic from these findings" } }))

    renderRoute()

    const ghost = await screen.findByTestId("chat-suggestion-ghost")
    const textarea = await findComposerTextarea()
    fireEvent.click(within(ghost).getByRole("button", { name: "Accept suggested message: Create an Epic from these findings" }))

    expect(textarea).toHaveValue("Create an Epic from these findings")
    expect(screen.queryByTestId("chat-suggestion-ghost")).not.toBeInTheDocument()
  })

  it("focuses the composer when clicking the ghost suggestion text", async () => {
    mockChatRouteFetch(chatPayload({ chat: { suggested_next_step: "Create an Epic from these findings" } }))

    renderRoute()

    const ghostText = await screen.findByTestId("chat-suggestion-ghost-text")
    const textarea = await findComposerTextarea()
    expect(textarea).not.toHaveFocus()

    const defaultNotPrevented = fireEvent.mouseDown(ghostText)

    expect(defaultNotPrevented).toBe(false)
    expect(textarea).toHaveFocus()
    expect(textarea).toHaveValue("")
    expect(screen.getByTestId("chat-suggestion-ghost")).toBeInTheDocument()
  })

  it("does not hijack Tab while the suggestion is inside the arrival grace period", async () => {
    mockChatRouteFetch(chatPayload({ chat: { suggested_next_step: "Create an Epic from these findings" } }))
    // Freeze the clock across render AND keydown so the Tab lands
    // "immediately" after the suggestion's arrival timestamp — inside
    // the grace period — regardless of real render latency.
    const nowSpy = vi.spyOn(Date, "now").mockReturnValue(1_700_000_000_000)

    try {
      renderRoute()

      await screen.findByTestId("chat-suggestion-ghost")
      const textarea = await findComposerTextarea()
      const defaultNotPrevented = fireEvent.keyDown(textarea, { key: "Tab" })

      expect(defaultNotPrevented).toBe(true)
      expect(textarea).toHaveValue("")
      expect(screen.getByTestId("chat-suggestion-ghost")).toBeInTheDocument()
    } finally {
      nowSpy.mockRestore()
    }
  })

  it("leaves Shift+Tab focus navigation alone even when the ghost renders", async () => {
    mockChatRouteFetch(chatPayload({ chat: { suggested_next_step: "Create an Epic from these findings" } }))

    renderRoute()

    await screen.findByTestId("chat-suggestion-ghost")
    const textarea = await findComposerTextarea()
    const nowSpy = vi.spyOn(Date, "now").mockReturnValue(Date.now() + 300)
    const defaultNotPrevented = fireEvent.keyDown(textarea, { key: "Tab", shiftKey: true })
    nowSpy.mockRestore()

    expect(defaultNotPrevented).toBe(true)
    expect(textarea).toHaveValue("")
    expect(screen.getByTestId("chat-suggestion-ghost")).toBeInTheDocument()
  })

  it("leaves modifier-chord Tab presses alone even when the ghost renders", async () => {
    mockChatRouteFetch(chatPayload({ chat: { suggested_next_step: "Create an Epic from these findings" } }))

    renderRoute()

    await screen.findByTestId("chat-suggestion-ghost")
    const textarea = await findComposerTextarea()
    const nowSpy = vi.spyOn(Date, "now").mockReturnValue(Date.now() + 300)
    const defaultNotPrevented = fireEvent.keyDown(textarea, { key: "Tab", ctrlKey: true })
    nowSpy.mockRestore()

    expect(defaultNotPrevented).toBe(true)
    expect(textarea).toHaveValue("")
    expect(screen.getByTestId("chat-suggestion-ghost")).toBeInTheDocument()
  })

  it("dismisses the suggestion for the session on Escape", async () => {
    mockChatRouteFetch(chatPayload({ chat: { suggested_next_step: "Create an Epic from these findings" } }))

    renderRoute()

    await screen.findByTestId("chat-suggestion-ghost")
    const textarea = await findComposerTextarea()
    fireEvent.keyDown(textarea, { key: "Escape" })

    expect(screen.queryByTestId("chat-suggestion-ghost")).not.toBeInTheDocument()
    expect(textarea).toHaveValue("")
  })

  it("hides the ghost while the operator is typing", async () => {
    mockChatRouteFetch(chatPayload({ chat: { suggested_next_step: "Create an Epic from these findings" } }))

    renderRoute()

    await screen.findByTestId("chat-suggestion-ghost")
    const textarea = await findComposerTextarea()
    fireEvent.change(textarea, { target: { value: "My own idea" } })

    expect(screen.queryByTestId("chat-suggestion-ghost")).not.toBeInTheDocument()

    fireEvent.change(textarea, { target: { value: "" } })

    expect(await screen.findByTestId("chat-suggestion-ghost")).toBeInTheDocument()
  })
})

describe("bang command mode (the chat shell-command cancellation feature)", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("flips into warning-styled command mode when ! is typed as the first character, in a Coding Mode chat", async () => {
    mockChatRouteFetch(chatPayload({ chat: { mode: "coding" } }))
    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    expect(textarea.className).not.toMatch(/border-red-300/)

    fireEvent.change(textarea, { target: { value: "!" } })
    expect(textarea.className).toMatch(/border-red-300/)
    expect(textarea.className).toMatch(/bg-red-50/)
    expect(textarea.className).toMatch(/text-red-700/)

    fireEvent.change(textarea, { target: { value: "!ls -la" } })
    expect(textarea.className).toMatch(/border-red-300/)

    fireEvent.change(textarea, { target: { value: "" } })
    expect(textarea.className).not.toMatch(/border-red-300/)
  })

  it("flips into warning-styled command mode when ! is typed as the first character, in a Local Mode chat", async () => {
    mockChatRouteFetch(chatPayload({ chat: { mode: "local" } }))
    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "!npm test" } })
    expect(textarea.className).toMatch(/border-red-300/)
  })

  it("rehydrates the stop control from the payload when the composer mounts with a command already running (remount fix)", async () => {
    mockChatRouteFetch(
      chatPayload(
        { chat: { mode: "coding" } },
        {
          chat_shell_command_in_flight: {
            id: 501,
            chat_session_id: 8,
            command: "sleep 100",
            output: null,
            outcome: null,
            exit_status: null,
            started_at: "2026-09-07T00:00:00Z",
            finished_at: null,
            running: true,
            cancellable: true
          }
        }
      )
    )
    renderRoute()

    expect(await screen.findByRole("button", { name: "Stop command" })).toBeInTheDocument()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "!pwd" } })
    expect(screen.getByRole("button", { name: "Send message" })).toBeDisabled()
  })

  it("does not enter command mode outside Coding Mode and Local Mode chats", async () => {
    const fetchMock = mockChatRouteFetch(chatPayload({ chat: { mode: "planning" } }))
    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "!ls -la" } })
    expect(textarea.className).not.toMatch(/border-red-300/)

    fireEvent.click(screen.getByRole("button", { name: "Send message" }))

    await waitFor(() => {
      expect(fetchMock.mock.calls.some((call) => String(call[0]) === "/api/v1/app/chats/8/message" && (call[1] as RequestInit)?.method === "POST")).toBe(true)
    })
    expect(fetchMock.mock.calls.some((call) => String(call[0]) === "/api/v1/app/chats/8/shell_commands")).toBe(false)
  })

  it("submits a ! command to the shell command endpoint, clears the composer, and surfaces a stop control while it runs", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/shell_commands" && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse(
            {
              id: 501,
              chat_session_id: 8,
              command: "ls -la",
              output: null,
              outcome: null,
              exit_status: null,
              started_at: "2026-09-07T00:00:00Z",
              finished_at: null,
              running: true,
              cancellable: false
            },
            201
          )
        )
      }

      return Promise.resolve(jsonResponse(chatPayload({ chat: { mode: "coding" } })))
    })

    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "!ls -la" } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))

    await waitFor(() => {
      expect(
        fetchMock.mock.calls.some(
          (call) =>
            String(call[0]) === "/api/v1/app/chats/8/shell_commands" &&
            (call[1] as RequestInit)?.method === "POST" &&
            (call[1] as RequestInit)?.body === JSON.stringify({ command: "ls -la" })
        )
      ).toBe(true)
    })

    await waitFor(() => expect(textarea).toHaveValue(""))
    expect(await screen.findByRole("button", { name: "Stop command" })).toBeInTheDocument()
    expect(screen.getByTestId("shell-command-running-banner")).toHaveTextContent("Running shell command")
    expect(screen.getByTestId("shell-command-running-banner")).toHaveTextContent("ls -la")
  })

  it("shows a running shell command from the chat payload above the composer", async () => {
    mockChatRouteFetch(
      chatPayload(
        { chat: { mode: "coding" } },
        {
          chat_shell_command_in_flight: {
            id: 501,
            chat_session_id: 8,
            command: "bin/rails db:migrate",
            output: null,
            outcome: null,
            exit_status: null,
            started_at: "2026-09-07T00:00:00Z",
            finished_at: null,
            running: true,
            cancellable: true
          }
        }
      )
    )

    renderRoute()

    const banner = await screen.findByTestId("shell-command-running-banner")
    expect(banner).toHaveTextContent("Running shell command")
    expect(banner).toHaveTextContent("bin/rails db:migrate")
    expect(within(banner).getByRole("button", { name: "Stop command" })).toBeInTheDocument()
  })

  it("blocks a second ! submission while one is already running", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/shell_commands" && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse(
            {
              id: 501,
              chat_session_id: 8,
              command: "ls -la",
              output: null,
              outcome: null,
              exit_status: null,
              started_at: "2026-09-07T00:00:00Z",
              finished_at: null,
              running: true,
              cancellable: false
            },
            201
          )
        )
      }

      return Promise.resolve(jsonResponse(chatPayload({ chat: { mode: "coding" } })))
    })

    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "!ls -la" } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))
    await screen.findByRole("button", { name: "Stop command" })

    const shellCommandPosts = () =>
      fetchMock.mock.calls.filter((call) => String(call[0]) === "/api/v1/app/chats/8/shell_commands" && (call[1] as RequestInit)?.method === "POST").length
    expect(shellCommandPosts()).toBe(1)

    fireEvent.change(textarea, { target: { value: "!pwd" } })
    expect(screen.getByRole("button", { name: "Send message" })).toBeDisabled()
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))

    expect(shellCommandPosts()).toBe(1)
  })

  it("cancels the running command via the stop control", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/shell_commands" && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse(
            {
              id: 501,
              chat_session_id: 8,
              command: "sleep 100",
              output: null,
              outcome: null,
              exit_status: null,
              started_at: "2026-09-07T00:00:00Z",
              finished_at: null,
              running: true,
              cancellable: true
            },
            201
          )
        )
      }
      if (path === "/api/v1/app/chats/8/shell_commands/501/cancel" && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse({
            id: 501,
            chat_session_id: 8,
            command: "sleep 100",
            output: null,
            outcome: null,
            exit_status: null,
            started_at: "2026-09-07T00:00:00Z",
            finished_at: null,
            running: true,
            cancellable: true
          })
        )
      }

      return Promise.resolve(jsonResponse(chatPayload({ chat: { mode: "coding" } })))
    })

    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "!sleep 100" } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))

    const stopButton = await screen.findByRole("button", { name: "Stop command" })
    fireEvent.click(stopButton)

    await waitFor(() => {
      expect(
        fetchMock.mock.calls.some((call) => String(call[0]) === "/api/v1/app/chats/8/shell_commands/501/cancel" && (call[1] as RequestInit)?.method === "POST")
      ).toBe(true)
    })
  })
})

describe("scratchpad stash button", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("shows the stash button when the agent is idle and textarea has text", async () => {
    mockChatRouteFetch(chatPayload({ chat: { agent_busy: false } }))
    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "Draft idea" } })

    expect(screen.getByRole("button", { name: "Stash" })).toBeInTheDocument()
  })

  it("does not show the stash button when the textarea is empty and agent is active", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      return Promise.resolve(jsonResponse({ ...chatPayload(), agent_busy: true }))
    })
    renderRoute()

    await screen.findByPlaceholderText("Queue a follow-up message...")
    expect(screen.queryByRole("button", { name: "Stash" })).not.toBeInTheDocument()
  })

  it("shows the stash button when agent is active and textarea has text", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      return Promise.resolve(jsonResponse({ ...chatPayload(), agent_busy: true }))
    })
    renderRoute()

    const textarea = await screen.findByPlaceholderText("Queue a follow-up message...")
    fireEvent.change(textarea, { target: { value: "Draft idea" } })

    expect(screen.getByRole("button", { name: "Stash" })).toBeInTheDocument()
  })

  it("calls POST scratchpad_items and clears the textarea on stash", async () => {
    const updatedPayload = {
      ...chatPayload({
        scratchpad_items: [
          { id: 1, content: "Draft idea", app_update_path: "/api/v1/app/chats/8/scratchpad_items/1", app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1" }
        ]
      }),
      agent_busy: true
    }

    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (String(input) === "/api/v1/app/chats/8/scratchpad_items" && (init as RequestInit)?.method === "POST") {
        return Promise.resolve(jsonResponse(updatedPayload))
      }
      return Promise.resolve(jsonResponse({ ...chatPayload(), agent_busy: true }))
    })

    renderRoute()

    const textarea = await screen.findByPlaceholderText("Queue a follow-up message...")
    fireEvent.change(textarea, { target: { value: "Draft idea" } })
    fireEvent.click(screen.getByRole("button", { name: "Stash" }))

    await waitFor(() => {
      expect(textarea).toHaveValue("")
    })

    const stashCalls = fetchMock.mock.calls.filter(
      (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/scratchpad_items" && (call[1] as RequestInit)?.method === "POST"
    )
    expect(stashCalls).toHaveLength(1)
    expect(JSON.parse((stashCalls[0][1] as RequestInit).body as string)).toEqual({ scratchpad_item: { content: "Draft idea" } })
  })

  it("stashes composer attachments with the draft and clears attachment chips", async () => {
    const updatedPayload = {
      ...chatPayload({
        scratchpad_items: [
          {
            id: 1,
            content: "Draft idea",
            text: "Draft idea",
            attachments: [{ id: 991, name: "screen.png", mime_type: "image/png", size: 6, url: "/api/v1/app/chats/8/attachments/991/file" }],
            app_update_path: "/api/v1/app/chats/8/scratchpad_items/1",
            app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1"
          }
        ]
      }),
      agent_busy: true
    }

    const fetchMock = mockFetchWithUploads((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (String(input) === "/api/v1/app/chats/8/scratchpad_items" && (init as RequestInit)?.method === "POST") {
        return Promise.resolve(jsonResponse(updatedPayload))
      }
      return Promise.resolve(jsonResponse({ ...chatPayload(), agent_busy: true }))
    })

    renderRoute()

    const textarea = await screen.findByPlaceholderText("Queue a follow-up message...")
    fireEvent.change(textarea, { target: { value: "Draft idea" } })
    fireEvent.change(screen.getByLabelText("Chat attachments"), {
      target: { files: [new File(["pixels"], "screen.png", { type: "image/png" })] }
    })
    await screen.findByRole("button", { name: "Remove screen.png" })

    fireEvent.click(screen.getByRole("button", { name: "Stash" }))

    await waitFor(() => {
      expect(textarea).toHaveValue("")
      expect(screen.queryByRole("button", { name: "Remove screen.png" })).not.toBeInTheDocument()
    })

    const stashCalls = fetchMock.mock.calls.filter(
      (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/scratchpad_items" && (call[1] as RequestInit)?.method === "POST"
    )
    expect(JSON.parse((stashCalls[0][1] as RequestInit).body as string)).toEqual({
      scratchpad_item: {
        content: "Draft idea",
        attachments: [{ id: 991 }]
      }
    })
  })

  it("stashes composer attachments supplied with the /scratch command", async () => {
    const updatedPayload = {
      ...chatPayload({
        scratchpad_items: [
          {
            id: 1,
            content: "Command note",
            text: "Command note",
            attachments: [{ id: 991, name: "command.png", mime_type: "image/png", size: 6, url: "/api/v1/app/chats/8/attachments/991/file" }],
            app_update_path: "/api/v1/app/chats/8/scratchpad_items/1",
            app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1"
          }
        ]
      }),
      agent_busy: true
    }

    const fetchMock = mockFetchWithUploads((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (String(input) === "/api/v1/app/chats/8/scratchpad_items" && (init as RequestInit)?.method === "POST") {
        return Promise.resolve(jsonResponse(updatedPayload))
      }
      return Promise.resolve(jsonResponse({ ...chatPayload(), agent_busy: true }))
    })

    renderRoute()

    const textarea = await screen.findByPlaceholderText("Queue a follow-up message...")
    fireEvent.change(screen.getByLabelText("Chat attachments"), {
      target: { files: [new File(["pixels"], "command.png", { type: "image/png" })] }
    })
    await screen.findByRole("button", { name: "Remove command.png" })
    fireEvent.change(textarea, { target: { value: "/scratch Command note" } })
    fireEvent.click(screen.getByRole("button", { name: "Enqueue message" }))

    await waitFor(() => {
      expect(textarea).toHaveValue("")
      expect(screen.queryByRole("button", { name: "Remove command.png" })).not.toBeInTheDocument()
    })

    const stashCalls = fetchMock.mock.calls.filter(
      (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/scratchpad_items" && (call[1] as RequestInit)?.method === "POST"
    )
    expect(stashCalls).toHaveLength(1)
    expect(JSON.parse((stashCalls[0][1] as RequestInit).body as string)).toEqual({
      scratchpad_item: {
        content: "Command note",
        attachments: [{ id: 991 }]
      }
    })
  })

  it("stashes attachment-only composer drafts", async () => {
    const updatedPayload = {
      ...chatPayload({
        scratchpad_items: [
          {
            id: 1,
            content: "",
            text: "",
            attachments: [{ id: 991, name: "only.png", mime_type: "image/png", size: 6, url: "/api/v1/app/chats/8/attachments/991/file" }],
            app_update_path: "/api/v1/app/chats/8/scratchpad_items/1",
            app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1"
          }
        ]
      }),
      agent_busy: true
    }

    const fetchMock = mockFetchWithUploads((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (String(input) === "/api/v1/app/chats/8/scratchpad_items" && (init as RequestInit)?.method === "POST") {
        return Promise.resolve(jsonResponse(updatedPayload))
      }
      return Promise.resolve(jsonResponse({ ...chatPayload(), agent_busy: true }))
    })

    renderRoute()

    await screen.findByPlaceholderText("Queue a follow-up message...")
    fireEvent.change(screen.getByLabelText("Chat attachments"), {
      target: { files: [new File(["pixels"], "only.png", { type: "image/png" })] }
    })
    await screen.findByRole("button", { name: "Remove only.png" })

    fireEvent.click(screen.getByRole("button", { name: "Stash" }))

    await waitFor(() => {
      expect(
        fetchMock.mock.calls.filter(
          (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/scratchpad_items" && (call[1] as RequestInit)?.method === "POST"
        )
      ).toHaveLength(1)
    })
    const stashCalls = fetchMock.mock.calls.filter(
      (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/scratchpad_items" && (call[1] as RequestInit)?.method === "POST"
    )
    expect(JSON.parse((stashCalls[0][1] as RequestInit).body as string)).toEqual({
      scratchpad_item: {
        content: "",
        attachments: [{ id: 991 }]
      }
    })
  })

  it("shows 'Stash (Tab)' in the stash button tooltip", async () => {
    mockChatRouteFetch(chatPayload({ chat: { agent_busy: false } }))
    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "some text" } })

    expect(screen.getByRole("button", { name: "Stash" })).toHaveAttribute("title", "Stash (Tab)")
  })

  it("stashes on Tab when the textarea has text", async () => {
    const updatedPayload = chatPayload({
      scratchpad_items: [
        { id: 1, content: "Draft idea", app_update_path: "/api/v1/app/chats/8/scratchpad_items/1", app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1" }
      ]
    })

    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (String(input) === "/api/v1/app/chats/8/scratchpad_items" && (init as RequestInit)?.method === "POST") {
        return Promise.resolve(jsonResponse(updatedPayload))
      }
      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "Draft idea" } })
    const defaultNotPrevented = fireEvent.keyDown(textarea, { key: "Tab" })

    expect(defaultNotPrevented).toBe(false)

    await waitFor(() => {
      expect(textarea).toHaveValue("")
    })

    const stashCalls = fetchMock.mock.calls.filter(
      (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/scratchpad_items" && (call[1] as RequestInit)?.method === "POST"
    )
    expect(stashCalls).toHaveLength(1)
    expect(JSON.parse((stashCalls[0][1] as RequestInit).body as string)).toEqual({ scratchpad_item: { content: "Draft idea" } })
  })

  it("does not stash on Tab when the textarea is empty", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    const defaultNotPrevented = fireEvent.keyDown(textarea, { key: "Tab" })

    expect(defaultNotPrevented).toBe(true)
    expect(
      fetchMock.mock.calls.some((call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/scratchpad_items" && (call[1] as RequestInit)?.method === "POST")
    ).toBe(false)
  })

  it("does not stash on Shift+Tab when textarea has text", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      return Promise.resolve(jsonResponse(chatPayload()))
    })

    renderRoute()

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "Draft idea" } })
    const defaultNotPrevented = fireEvent.keyDown(textarea, { key: "Tab", shiftKey: true })

    expect(defaultNotPrevented).toBe(true)
    expect(
      fetchMock.mock.calls.some((call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/scratchpad_items" && (call[1] as RequestInit)?.method === "POST")
    ).toBe(false)
  })
})

describe("composer stop button", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("shows the stop button in the control row when agent is active", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      return Promise.resolve(jsonResponse({ ...chatPayload(), agent_busy: true }))
    })
    renderRoute()

    await screen.findByPlaceholderText("Queue a follow-up message...")
    expect(screen.getByRole("button", { name: "Stop agent" })).toBeInTheDocument()
  })

  it("does not show the stop button when agent is idle", async () => {
    mockChatRouteFetch(chatPayload())
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.queryByRole("button", { name: "Stop agent" })).not.toBeInTheDocument()
  })

  it("does not show the stop button when switching provider", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      return Promise.resolve(jsonResponse({ ...chatPayload(), agent_busy: true, switching_provider: true }))
    })
    renderRoute()

    await screen.findByRole("textbox")
    expect(screen.queryByRole("button", { name: "Stop agent" })).not.toBeInTheDocument()
  })
})

describe("floating composer control order", () => {
  function fullControlsPayload(chatOverrides: Record<string, unknown> = {}, rootOverrides: Record<string, unknown> = {}) {
    const base = chatPayload(
      {
        chat: {
          available_chat_models: [{ value: "claude-opus-4-7", label: "Opus 4.7" }],
          effective_chat_provider: "claude",
          ...chatOverrides
        }
      },
      { coding_mode_enabled: true, speech_to_text: speechCapability({ streaming: true }), ...rootOverrides }
    )
    return { ...base, paths: { ...base.paths, ...speechPaths() } }
  }

  function expectDocumentOrder(...elements: HTMLElement[]) {
    for (let index = 0; index < elements.length - 1; index += 1) {
      const [a, b] = [elements[index], elements[index + 1]]
      expect(Boolean(a.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING)).toBe(true)
    }
  }

  beforeEach(() => {
    window.localStorage.clear()
  })

  it("renders controls in the canonical order on a desktop viewport", async () => {
    mockDesktopViewport()
    mockChatRouteFetch(fullControlsPayload())
    renderRoute()

    const attachment = await screen.findByRole("button", { name: "Add attachment" })
    const dictation = screen.getByRole("button", { name: "Start dictation" })
    const mode = screen.getByRole("button", { name: "Change mode" })
    const model = screen.getByRole("button", { name: "Chat model" })
    const effort = screen.getByRole("button", { name: "Effort" })
    const send = screen.getByRole("button", { name: "Send message" })

    expectDocumentOrder(attachment, dictation, mode, model, effort, send)
  })

  it("renders controls in the canonical order on a mobile viewport", async () => {
    mockMobileViewport()
    mockChatRouteFetch(fullControlsPayload())
    renderRoute()

    const attachment = await screen.findByRole("button", { name: "Add attachment" })
    const dictation = screen.getByRole("button", { name: "Start dictation" })
    const mode = screen.getByRole("button", { name: "Change mode" })
    const model = screen.getByRole("button", { name: "Chat model" })
    const effort = screen.getByRole("button", { name: "Effort" })
    const send = screen.getByRole("button", { name: "Send message" })

    expectDocumentOrder(attachment, dictation, mode, model, effort, send)
  })

  it("hides (not merely disables) the mode, model, and effort selectors while a turn is in flight", async () => {
    mockDesktopViewport()
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      return Promise.resolve(jsonResponse({ ...fullControlsPayload(), agent_busy: true }))
    })
    renderRoute()

    await screen.findByPlaceholderText("Queue a follow-up message...")

    expect(screen.queryByRole("button", { name: "Change mode" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Chat model" })).not.toBeInTheDocument()
    // Regression guard: ChatEffortSelector previously had no agentActive gate at
    // all and stayed fully interactive mid-turn.
    expect(screen.queryByRole("button", { name: "Effort" })).not.toBeInTheDocument()

    expect(screen.getByRole("button", { name: "Enqueue message" })).toBeInTheDocument()
  })

  it("shows the mode, model, and effort selectors again once the agent goes idle", async () => {
    mockDesktopViewport()
    mockChatRouteFetch(fullControlsPayload())
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")

    expect(screen.getByRole("button", { name: "Change mode" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Chat model" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Effort" })).toBeInTheDocument()
  })

  // jsdom never loads compiled CSS, so a Tailwind `hidden sm:block` wrapper
  // can't be asserted via toBeInTheDocument()/toBeVisible() the way a
  // conditional-render gate (like the agentActive check above) can — assert
  // the responsive classes are present instead, mirroring how the
  // "floating composer positioning" suite already asserts `className`
  // content for CSS-driven behavior jsdom can't compute.
  it("only ever renders the effort selector at sm: and above, independent of agent state", async () => {
    mockDesktopViewport()
    mockChatRouteFetch(fullControlsPayload())
    renderRoute()

    const effort = await screen.findByRole("button", { name: "Effort" })
    const wrapper = effort.parentElement as HTMLElement
    expect(wrapper.className).toContain("hidden")
    expect(wrapper.className).toContain("sm:block")
  })

  it("renders selector triggers with the shared quiet composer treatment", async () => {
    mockDesktopViewport()
    mockChatRouteFetch(fullControlsPayload())
    renderRoute()

    const mode = await screen.findByRole("button", { name: "Change mode" })
    const model = screen.getByRole("button", { name: "Chat model" })
    const effort = screen.getByRole("button", { name: "Effort" })

    for (const button of [mode, model, effort]) {
      expect(button.className).toContain("!border-transparent")
      expect(button.className).toContain("!bg-transparent")
      expect(button.className).toContain("hover:!border-border")
      expect(button.className).toContain("focus-visible:!border-brand")
      expect(button.className).toContain("data-[open=true]:!border-border")
      expect(button).toHaveAttribute("data-open", "false")
      expect(button).toHaveTextContent(/\S/)
      expect(button.querySelector("svg")).toBeInTheDocument()
    }
    expect(effort.className).not.toMatch(/\btext-gray-600\b/)
    expect(effort.className).not.toContain("py-1 ")
  })

  it("marks selector triggers open so the quiet border can appear with the menu", async () => {
    mockDesktopViewport()
    mockChatRouteFetch(fullControlsPayload())
    renderRoute()

    const mode = await screen.findByRole("button", { name: "Change mode" })
    fireEvent.click(mode)

    expect(mode).toHaveAttribute("aria-expanded", "true")
    expect(mode).toHaveAttribute("data-open", "true")
    expect(screen.getByRole("listbox")).toHaveClass("border-gray-200")
  })

  it("sizes the dictation and attachment icon buttons without the text-oriented padding that squeezed their icons", async () => {
    mockDesktopViewport()
    mockChatRouteFetch(fullControlsPayload())
    renderRoute()

    const attachment = await screen.findByRole("button", { name: "Add attachment" })
    const dictation = screen.getByRole("button", { name: "Start dictation" })

    for (const button of [attachment, dictation]) {
      expect(button.className).not.toContain("px-2.5")
      expect(button.className).not.toContain("py-1.5")
      expect(button.className).toContain("!border-transparent")
      expect(button.className).toContain("!bg-transparent")
      expect(button.className).toContain("hover:bg-gray-100")
      expect(button.className).toContain("focus-visible:ring-2")
      expect(button.className).toContain("min-h-11")
      expect(button.className).toContain("min-w-11")
    }

    const micIcon = dictation.querySelector("svg")
    expect(micIcon).not.toBeNull()
    expect(micIcon?.getAttribute("class")).toContain("h-4")
    expect(micIcon?.getAttribute("class")).toContain("w-4")
  })
})

describe("floating composer positioning", () => {
  beforeEach(() => {
    window.localStorage.clear()
    window.localStorage.setItem("syrus.chat.workspace.collapsed", "false")
    mockDesktopViewport()
  })

  it("floats over the message list without sharing a containing block with the workspace panel", async () => {
    mockChatRouteFetch(chatPayload())
    renderRoute()

    const messageStream = await screen.findByTestId("chat-message-stream")
    const panel = await screen.findByRole("complementary", { name: "Chat workspace" })
    const composeForm = document.querySelector('[data-tour="chat-compose"]') as HTMLElement | null
    expect(composeForm).not.toBeNull()
    const form = composeForm as HTMLElement

    expect(form.className).toContain("absolute")

    let ancestor = form.parentElement
    while (ancestor && !ancestor.contains(messageStream)) {
      ancestor = ancestor.parentElement
    }

    expect(ancestor).not.toBeNull()
    const columnAncestor = ancestor as HTMLElement
    expect(columnAncestor.className).toContain("relative")
    expect(columnAncestor.contains(panel)).toBe(false)
  })

  it("pins both horizontal edges to the chat column ancestor so no max-width value can push it past the workspace panel", async () => {
    mockChatRouteFetch(chatPayload())
    renderRoute()

    const messageStream = await screen.findByTestId("chat-message-stream")
    const composeForm = document.querySelector('[data-tour="chat-compose"]') as HTMLElement

    // jsdom never runs layout, so a fabricated getBoundingClientRect can't
    // give this any real signal — it would just assert numbers this same
    // test chose. What jsdom CAN verify is the actual mechanism the "no
    // overlap" guarantee depends on: with both edges pinned to the
    // `position: relative` ancestor via `left`/`right` (mobile) and
    // `sm:left-2`/`sm:right-2` (desktop), CSS guarantees the rendered box
    // can never exceed that ancestor's own border box — `max-w-*` can only
    // ever shrink it from there, never grow past it. A regression here
    // (losing the `sm:left-2`/`sm:right-2` inset, switching `absolute` to
    // `fixed`, or reintroducing an unbounded width) is exactly the kind of
    // change that would let the pill escape its ancestor and overlap the
    // panel again.
    let ancestor = composeForm.parentElement
    while (ancestor && !ancestor.contains(messageStream)) {
      ancestor = ancestor.parentElement
    }
    expect(ancestor).not.toBeNull()

    expect(composeForm.className).toContain("absolute")
    expect(composeForm.className).not.toMatch(/(?:^|\s)fixed(?:\s|$)/)
    expect(composeForm.className).toContain("left-[max(0.5rem,env(safe-area-inset-left))]")
    expect(composeForm.className).toContain("right-[max(0.5rem,env(safe-area-inset-right))]")
    expect(composeForm.className).toContain("sm:left-2")
    expect(composeForm.className).toContain("sm:right-2")
    expect(composeForm.className).toContain("sm:bottom-2")
    expect(composeForm.className).not.toContain("sm:left-14")
    expect(composeForm.className).not.toContain("sm:right-14")
    expect(composeForm.className).not.toMatch(/(?:^|\s)w-screen(?:\s|$)/)
    expect(composeForm.className).not.toMatch(/(?:^|\s)w-full(?:\s|$)/)
  })

  // Regression coverage for the tight split layout: the composer should hug
  // the chat panel instead of adding its own wide horizontal gutter.
  it("keeps the floating composer inset small so it tracks the chat panel edges", async () => {
    mockChatRouteFetch(chatPayload())
    renderRoute()

    await screen.findByTestId("chat-message-stream")
    const composeForm = document.querySelector('[data-tour="chat-compose"]') as HTMLElement
    expect(composeForm).not.toBeNull()

    expect(composeForm.className).toContain("sm:left-2")
    expect(composeForm.className).toContain("sm:right-2")
    expect(composeForm.className).not.toContain("sm:left-14")
    expect(composeForm.className).not.toContain("sm:right-14")
  })

  it.each([
    ["minimum workspace panel", CHAT_WORKSPACE_MIN_WIDTH, 1920],
    ["default workspace panel", CHAT_WORKSPACE_DEFAULT_WIDTH, 1920],
    ["narrow desktop split with maximum workspace panel", CHAT_WORKSPACE_MAX_WIDTH, CHAT_WORKSPACE_SPLIT_MIN_WIDTH]
  ])("keeps the floating composer within ChatColumn bounds when the %s is open", async (_label, workspaceWidth, viewportWidth) => {
    window.localStorage.setItem(CHAT_WORKSPACE_WIDTH_KEY, String(workspaceWidth))
    mockViewportWidth(viewportWidth)
    mockChatRouteFetch(chatPayload())
    renderRoute()

    const messageStream = await screen.findByTestId("chat-message-stream")
    const panel = await screen.findByRole("complementary", { name: "Chat workspace" })
    const composeForm = document.querySelector('[data-tour="chat-compose"]') as HTMLElement
    const chatColumn = messageStream.closest("section") as HTMLElement
    const splitGrid = chatColumn.parentElement as HTMLElement

    expect(chatColumn).not.toBeNull()
    expect(splitGrid).not.toBeNull()
    expect(splitGrid.style.gridTemplateColumns).toContain(`minmax(${CHAT_WORKSPACE_MIN_WIDTH}px,${workspaceWidth}px)`)
    expect(chatColumn).not.toContainElement(panel)

    expect(composeForm.className).toContain("absolute")
    expect(chatColumn.className).toContain("relative")
    expect(chatColumn.className).not.toContain("sm:px-8")
    expect(composeForm.className).toContain("sm:right-2")
    expect(splitGrid.style.gridTemplateColumns).toContain("0.25rem")
    expect(composeForm.className).not.toMatch(/(?:^|\s)(?:fixed|w-screen|w-full|right-0)(?:\s|$)/)

    const expectedChatColumnRight = viewportWidth - 4 - workspaceWidth
    const composerRight = desktopComposerRightEdge(composeForm, chatColumn, viewportWidth, workspaceWidth)

    expect(composerRight).toBeLessThanOrEqual(expectedChatColumnRight)
    expect(composerRight).toBeLessThan(viewportWidth)
  })

  // Regression coverage for the banner-painted-under-the-pill bug: the
  // banner used to be a plain in-flow sibling of the (absolutely
  // positioned) composer, so the composer's own box didn't push it up and
  // the composer painted over it instead. It now lives inside the same
  // positioned box as the composer (`[data-tour="chat-compose"]`) and uses
  // `bottom-full`, so it always sits exactly at the composer's current top
  // edge, however tall the composer grows.
  it("positions the pending-proposal banner with bottom-full inside the composer's own positioned box", async () => {
    mockChatRouteFetch(
      chatPayload({
        messages: [messageWithProposal(9, proposal({ id: 1, title: "Survey aqueduct route" }))]
      })
    )
    renderRoute()

    const bannerText = await screen.findByText("1 pending proposal")
    const banner = bannerText.closest("div") as HTMLElement
    const bannerStack = banner.parentElement as HTMLElement
    expect(bannerStack.className).toContain("absolute")
    expect(bannerStack.className).toContain("bottom-full")

    const composerBox = document.querySelector('[data-tour="chat-compose"]') as HTMLElement
    expect(composerBox).not.toBeNull()
    expect(composerBox.contains(bannerStack)).toBe(true)
    expect(composerBox.className).toContain("absolute")
  })
})

function desktopComposerRightEdge(composer: HTMLElement, chatColumn: HTMLElement, viewportWidth: number, workspaceWidth: number) {
  if (composer.className.match(/(?:^|\s)(?:fixed|w-screen)(?:\s|$)/)) return viewportWidth
  if (composer.className.match(/(?:^|\s)w-full(?:\s|$)/)) return viewportWidth
  if (!chatColumn.className.match(/(?:^|\s)relative(?:\s|$)/)) return viewportWidth
  const rightMatch = composer.className.match(/(?:^|\s)sm:right-(\d+)(?:\s|$)/)
  if (!rightMatch) return viewportWidth

  return viewportWidth - 4 - workspaceWidth - tailwindSpacingPx(Number(rightMatch[1]))
}

function tailwindSpacingPx(step: number) {
  return step * 4
}

// jsdom has no ResizeObserver (Compose already no-ops when it's undefined,
// same guard pattern as Terminal.tsx), so these tests install a synchronous
// stub to exercise the propagation path: Compose measures its floating
// form -> reports the height up to ChatColumn -> ChatColumn exposes it as
// `--chat-composer-height` on the chat column section, which the message
// stream's padding, the "new messages" pill, and the pending-proposal
// banner all read from.
describe("floating composer height tracking", () => {
  let observedElements: HTMLElement[]

  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
    observedElements = []

    class StubResizeObserver {
      private callback: () => void

      constructor(callback: () => void) {
        this.callback = callback
      }

      observe(element: HTMLElement) {
        observedElements.push(element)
        // A real ResizeObserver reports asynchronously (never inside the
        // same effect flush that called observe()) — mirror that here so
        // this doesn't race ChatColumn's own synchronous mount-time reset
        // effect the way a same-tick callback would.
        void Promise.resolve().then(() => this.callback())
      }

      unobserve() {}
      disconnect() {}
    }

    vi.stubGlobal("ResizeObserver", StubResizeObserver)
  })

  afterEach(() => {
    vi.unstubAllGlobals()
  })

  it("exposes the composer's measured height as --chat-composer-height on the chat column", async () => {
    // The stub's observe() invokes its callback synchronously (mirroring a
    // real ResizeObserver's initial report), so the mocked height needs to
    // be in place before the composer's mount-time effect calls observe().
    vi.spyOn(HTMLFormElement.prototype, "getBoundingClientRect").mockReturnValue({
      height: 240,
      width: 600,
      top: 0,
      left: 0,
      right: 600,
      bottom: 240,
      x: 0,
      y: 0,
      toJSON: () => ({})
    } as DOMRect)

    mockChatRouteFetch(chatPayload())
    renderRoute()

    const messageStream = await screen.findByTestId("chat-message-stream")
    const form = document.querySelector('[data-tour="chat-compose"] form') as HTMLFormElement
    expect(form).not.toBeNull()
    expect(observedElements).toContain(form)

    const columnAncestor = messageStream.closest("section") as HTMLElement | null
    expect(columnAncestor).not.toBeNull()
    if (!columnAncestor) throw new Error("expected chat column ancestor")

    await waitFor(() => {
      expect(columnAncestor.style.getPropertyValue("--chat-composer-height")).toBe("240px")
    })
  })

  it("wires the message stream padding and the new-messages pill to track --chat-composer-height without regressing their static fallback", async () => {
    mockChatRouteFetch(chatPayload())
    renderRoute()

    const messageStream = await screen.findByTestId("chat-message-stream")
    expect(messageStream.className).toContain("pb-[max(9rem,calc(var(--chat-composer-height,0px)+3.5rem))]")
    expect(messageStream.className).toContain("sm:pb-[max(10rem,calc(var(--chat-composer-height,0px)+4rem))]")
  })

  // Regression coverage: ChatColumn's composerHeight reset effect must be
  // scoped to chat.id alone. It used to also depend on has_more_older,
  // which can flip mid-session (e.g. after loading earlier messages) with
  // no accompanying composer resize — wiping the tracked height with
  // nothing left to re-measure it, silently reintroducing the covered
  // chat history bug this state exists to fix.
  it("does not reset the tracked composer height when has_more_older changes without a chat switch", async () => {
    vi.spyOn(HTMLFormElement.prototype, "getBoundingClientRect").mockReturnValue({
      height: 240,
      width: 600,
      top: 0,
      left: 0,
      right: 600,
      bottom: 240,
      x: 0,
      y: 0,
      toJSON: () => ({})
    } as DOMRect)

    const payload = chatPayload({}, { has_more_older: false, pending_proposal_count: 1 })
    mockChatRouteFetch(payload)
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={["/app-shell/chats/8"]}>
          <Routes>
            <Route element={<ChatRoute />} path="/app-shell/chats/:id" />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    )

    const messageStream = await screen.findByTestId("chat-message-stream")
    const form = document.querySelector('[data-tour="chat-compose"] form') as HTMLFormElement
    expect(form).not.toBeNull()
    const columnAncestor = messageStream.closest("section") as HTMLElement | null
    expect(columnAncestor).not.toBeNull()
    if (!columnAncestor) throw new Error("expected chat column ancestor")

    await waitFor(() => {
      expect(columnAncestor.style.getPropertyValue("--chat-composer-height")).toBe("240px")
    })

    expect(screen.getByRole("button", { name: "Scroll to top" })).toBeInTheDocument()
    act(() => {
      queryClient.setQueryData(chatQueryKey("8", ""), { ...payload, has_more_older: true })
    })
    await screen.findByRole("button", { name: "Load earlier messages" })

    expect(columnAncestor.style.getPropertyValue("--chat-composer-height")).toBe("240px")
  })
})

describe("composer textarea right padding", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  // The send/stash/stop cluster moved out of the textarea's corner and into the
  // bottom control row (canonical control order), so the textarea no longer
  // reserves growing right padding for an embedded button group.
  it("keeps a fixed right padding regardless of agent state or typed text", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      return Promise.resolve(jsonResponse({ ...chatPayload(), agent_busy: true }))
    })
    renderRoute()

    const textarea = await screen.findByPlaceholderText("Queue a follow-up message...")
    expect(textarea).toHaveClass("pr-3")
    fireEvent.change(textarea, { target: { value: "some text" } })
    expect(textarea).toHaveClass("pr-3")
  })
})

describe("scratchpad panel", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("does not render the scratchpad panel when there are no items", async () => {
    mockChatRouteFetch(chatPayload({ scratchpad_items: [] }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.queryByText("Scratch pad")).not.toBeInTheDocument()
  })

  it("renders the scratchpad panel with items when scratchpad_items is non-empty", async () => {
    mockChatRouteFetch(
      chatPayload({
        scratchpad_items: [
          {
            id: 1,
            content: "Review the aqueduct spec",
            app_update_path: "/api/v1/app/chats/8/scratchpad_items/1",
            app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1"
          }
        ]
      })
    )
    renderRoute()

    expect(await screen.findByText("Review the aqueduct spec")).toBeInTheDocument()
    expect(screen.getByText("Scratch pad")).toBeInTheDocument()
  })

  it("loads item content into the empty textarea and deletes the item on click", async () => {
    const afterDeletePayload = chatPayload({ scratchpad_items: [] })

    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (String(input) === "/api/v1/app/chats/8/scratchpad_items/1" && (init as RequestInit)?.method === "DELETE") {
        return Promise.resolve(jsonResponse(afterDeletePayload))
      }
      return Promise.resolve(
        jsonResponse(
          chatPayload({
            scratchpad_items: [
              {
                id: 1,
                content: "Check the aqueduct route",
                app_update_path: "/api/v1/app/chats/8/scratchpad_items/1",
                app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1"
              }
            ]
          })
        )
      )
    })

    renderRoute()

    await screen.findByText("Check the aqueduct route")
    fireEvent.click(screen.getByText("Check the aqueduct route"))

    const textarea = screen.getByPlaceholderText("Ask about this repository...") as HTMLTextAreaElement
    await waitFor(() => {
      expect(textarea).toHaveValue("Check the aqueduct route")
    })

    expect(
      fetchMock.mock.calls.some(
        (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/scratchpad_items/1" && (call[1] as RequestInit)?.method === "DELETE"
      )
    ).toBe(true)
  })

  it("loads scratchpad attachments back into the composer", async () => {
    const afterDeletePayload = chatPayload({ scratchpad_items: [] })

    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (String(input) === "/api/v1/app/chats/8/scratchpad_items/1" && (init as RequestInit)?.method === "DELETE") {
        return Promise.resolve(jsonResponse(afterDeletePayload))
      }
      return Promise.resolve(
        jsonResponse(
          chatPayload({
            scratchpad_items: [
              {
                id: 1,
                content: "",
                text: "",
                attachments: [{ id: 991, name: "diagram.png", mime_type: "image/png", size: 6, url: "/api/v1/app/chats/8/attachments/991/file" }],
                app_update_path: "/api/v1/app/chats/8/scratchpad_items/1",
                app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1"
              }
            ]
          })
        )
      )
    })

    renderRoute()

    await screen.findByText("Attachment-only draft")
    expect(screen.getByText("1 image")).toBeInTheDocument()
    fireEvent.click(screen.getByText("Attachment-only draft"))

    expect(await screen.findByRole("button", { name: "Remove diagram.png" })).toBeInTheDocument()
  })

  it("auto-stashes existing text and loads item when textarea has content on load", async () => {
    const afterStashPayload = chatPayload({
      scratchpad_items: [
        {
          id: 1,
          content: "Check the aqueduct route",
          app_update_path: "/api/v1/app/chats/8/scratchpad_items/1",
          app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1"
        },
        {
          id: 2,
          content: "Already have some text",
          app_update_path: "/api/v1/app/chats/8/scratchpad_items/2",
          app_delete_path: "/api/v1/app/chats/8/scratchpad_items/2"
        }
      ]
    })
    const afterDeletePayload = chatPayload({
      scratchpad_items: [
        {
          id: 2,
          content: "Already have some text",
          app_update_path: "/api/v1/app/chats/8/scratchpad_items/2",
          app_delete_path: "/api/v1/app/chats/8/scratchpad_items/2"
        }
      ]
    })

    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (String(input) === "/api/v1/app/chats/8/scratchpad_items" && (init as RequestInit)?.method === "POST") {
        return Promise.resolve(jsonResponse(afterStashPayload))
      }
      if (String(input) === "/api/v1/app/chats/8/scratchpad_items/1" && (init as RequestInit)?.method === "DELETE") {
        return Promise.resolve(jsonResponse(afterDeletePayload))
      }
      return Promise.resolve(
        jsonResponse(
          chatPayload({
            scratchpad_items: [
              {
                id: 1,
                content: "Check the aqueduct route",
                app_update_path: "/api/v1/app/chats/8/scratchpad_items/1",
                app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1"
              }
            ]
          })
        )
      )
    })

    renderRoute()

    const textarea = (await screen.findByPlaceholderText("Ask about this repository...")) as HTMLTextAreaElement
    fireEvent.change(textarea, { target: { value: "Already have some text" } })

    await screen.findByText("Check the aqueduct route")
    fireEvent.click(screen.getByText("Check the aqueduct route"))

    await waitFor(() => {
      expect(textarea).toHaveValue("Check the aqueduct route")
    })

    const stashCalls = fetchMock.mock.calls.filter(
      (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/scratchpad_items" && (call[1] as RequestInit)?.method === "POST"
    )
    expect(stashCalls).toHaveLength(1)
    expect(JSON.parse((stashCalls[0][1] as RequestInit).body as string)).toEqual({ scratchpad_item: { content: "Already have some text" } })

    const deleteCalls = fetchMock.mock.calls.filter(
      (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/scratchpad_items/1" && (call[1] as RequestInit)?.method === "DELETE"
    )
    expect(deleteCalls).toHaveLength(1)
  })

  it("calls DELETE when the delete button is clicked", async () => {
    const updatedPayload = chatPayload({ scratchpad_items: [] })

    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (String(input) === "/api/v1/app/chats/8/scratchpad_items/1" && (init as RequestInit)?.method === "DELETE") {
        return Promise.resolve(jsonResponse(updatedPayload))
      }
      return Promise.resolve(
        jsonResponse(
          chatPayload({
            scratchpad_items: [
              {
                id: 1,
                content: "Temporary note",
                app_update_path: "/api/v1/app/chats/8/scratchpad_items/1",
                app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1"
              }
            ]
          })
        )
      )
    })

    renderRoute()

    expect(await screen.findByText("Temporary note")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Delete item" }))

    await waitFor(() => {
      expect(screen.queryByText("Temporary note")).not.toBeInTheDocument()
    })

    expect(
      fetchMock.mock.calls.some(
        (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/scratchpad_items/1" && (call[1] as RequestInit)?.method === "DELETE"
      )
    ).toBe(true)
  })

  it("shows edit form when edit button is clicked and saves on save", async () => {
    const updatedPayload = chatPayload({
      scratchpad_items: [
        { id: 1, content: "Updated note", app_update_path: "/api/v1/app/chats/8/scratchpad_items/1", app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1" }
      ]
    })

    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (String(input) === "/api/v1/app/chats/8/scratchpad_items/1" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(jsonResponse(updatedPayload))
      }
      return Promise.resolve(
        jsonResponse(
          chatPayload({
            scratchpad_items: [
              {
                id: 1,
                content: "Original note",
                app_update_path: "/api/v1/app/chats/8/scratchpad_items/1",
                app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1"
              }
            ]
          })
        )
      )
    })

    renderRoute()

    await screen.findByText("Original note")
    fireEvent.click(screen.getByRole("button", { name: "Edit item" }))

    const editTextarea = screen.getByRole("textbox", { name: "Edit item" })
    fireEvent.change(editTextarea, { target: { value: "Updated note" } })
    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    await waitFor(() => {
      expect(fetchMock).toHaveBeenCalledWith("/api/v1/app/chats/8/scratchpad_items/1", expect.objectContaining({ method: "PATCH" }))
    })
    expect(await screen.findByText("Updated note")).toBeInTheDocument()
    expect(screen.queryByText("Original note")).not.toBeInTheDocument()
  })

  it("shows inline add field inside the panel and adds an item on Enter", async () => {
    const updatedPayload = chatPayload({
      scratchpad_items: [
        {
          id: 1,
          content: "New draft note",
          app_update_path: "/api/v1/app/chats/8/scratchpad_items/1",
          app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1"
        },
        { id: 2, content: "First item", app_update_path: "/api/v1/app/chats/8/scratchpad_items/2", app_delete_path: "/api/v1/app/chats/8/scratchpad_items/2" }
      ]
    })

    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (String(input) === "/api/v1/app/chats/8/scratchpad_items" && (init as RequestInit)?.method === "POST") {
        return Promise.resolve(jsonResponse(updatedPayload))
      }
      return Promise.resolve(
        jsonResponse(
          chatPayload({
            scratchpad_items: [
              {
                id: 2,
                content: "First item",
                app_update_path: "/api/v1/app/chats/8/scratchpad_items/2",
                app_delete_path: "/api/v1/app/chats/8/scratchpad_items/2"
              }
            ]
          })
        )
      )
    })

    renderRoute()

    await screen.findByText("First item")
    const addInput = screen.getByRole("textbox", { name: "Add a note..." })
    fireEvent.change(addInput, { target: { value: "New draft note" } })
    fireEvent.keyDown(addInput, { key: "Enter" })

    expect(await screen.findByText("New draft note")).toBeInTheDocument()
    expect(addInput).toHaveValue("")
  })

  it("collapses and expands the panel on header click", async () => {
    mockChatRouteFetch(
      chatPayload({
        scratchpad_items: [
          {
            id: 1,
            content: "Check the aqueduct route",
            app_update_path: "/api/v1/app/chats/8/scratchpad_items/1",
            app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1"
          }
        ]
      })
    )
    renderRoute()

    await screen.findByText("Check the aqueduct route")

    fireEvent.click(screen.getByRole("button", { name: /Scratch pad/ }))

    expect(screen.queryByText("Check the aqueduct route")).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: /Scratch pad/ }))

    expect(await screen.findByText("Check the aqueduct route")).toBeInTheDocument()
  })

  it("shows a Send message button on scratchpad items when the agent is idle", async () => {
    mockChatRouteFetch(
      chatPayload({
        scratchpad_items: [
          {
            id: 1,
            content: "Refactor the aqueduct service",
            app_update_path: "/api/v1/app/chats/8/scratchpad_items/1",
            app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1"
          }
        ]
      })
    )
    renderRoute()

    await screen.findByText("Refactor the aqueduct service")
    const sends = screen.getAllByRole("button", { name: "Send message" })
    // The empty composer cannot send, but the saved draft can.
    expect(sends.filter((button) => button.matches(":enabled"))).toHaveLength(1)
    expect(sends.filter((button) => button.matches(":disabled"))).toHaveLength(1)
    fireEvent.click(screen.getByRole("button", { name: /Scratch pad/ }))
    expect(screen.getByRole("button", { name: "Send message" })).toBeDisabled()
    expect(screen.queryByRole("button", { name: "Queue" })).not.toBeInTheDocument()
  })

  it("shows a Queue button on scratchpad items when the agent is active", async () => {
    mockChatRouteFetch({
      ...chatPayload({
        scratchpad_items: [
          {
            id: 1,
            content: "Refactor the aqueduct service",
            app_update_path: "/api/v1/app/chats/8/scratchpad_items/1",
            app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1"
          }
        ]
      }),
      agent_busy: true
    })
    renderRoute()

    await screen.findByText("Refactor the aqueduct service")
    expect(screen.getByRole("button", { name: "Queue" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Send message" })).not.toBeInTheDocument()
  })

  it("calls POST queued_messages then DELETE scratchpad item on Queue click", async () => {
    const afterEnqueue = {
      ...chatPayload({
        scratchpad_items: [
          {
            id: 1,
            content: "Refactor the aqueduct service",
            app_update_path: "/api/v1/app/chats/8/scratchpad_items/1",
            app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1"
          }
        ]
      }),
      agent_busy: true,
      queued_messages: [
        {
          id: 20,
          text: "Refactor the aqueduct service",
          created_at: null,
          app_update_path: "/api/v1/app/chats/8/queued_messages/20",
          app_delete_path: "/api/v1/app/chats/8/queued_messages/20"
        }
      ]
    }
    const afterDelete = chatPayload({ scratchpad_items: [], queued_messages: afterEnqueue.queued_messages })

    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (String(input) === "/api/v1/app/chats/8/queued_messages" && (init as RequestInit)?.method === "POST") {
        return Promise.resolve(jsonResponse(afterEnqueue))
      }
      if (String(input) === "/api/v1/app/chats/8/scratchpad_items/1" && (init as RequestInit)?.method === "DELETE") {
        return Promise.resolve(jsonResponse(afterDelete))
      }
      return Promise.resolve(
        jsonResponse({
          ...chatPayload({
            scratchpad_items: [
              {
                id: 1,
                content: "Refactor the aqueduct service",
                app_update_path: "/api/v1/app/chats/8/scratchpad_items/1",
                app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1"
              }
            ]
          }),
          agent_busy: true
        })
      )
    })

    renderRoute()

    await screen.findByText("Refactor the aqueduct service")
    fireEvent.click(screen.getByRole("button", { name: "Queue" }))

    await waitFor(() => {
      expect(screen.queryByText("Scratch pad")).not.toBeInTheDocument()
    })

    expect(
      fetchMock.mock.calls.some((call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/queued_messages" && (call[1] as RequestInit)?.method === "POST")
    ).toBe(true)
    expect(
      fetchMock.mock.calls.some(
        (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/scratchpad_items/1" && (call[1] as RequestInit)?.method === "DELETE"
      )
    ).toBe(true)

    const enqueueCalls = fetchMock.mock.calls.filter(
      (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/queued_messages" && (call[1] as RequestInit)?.method === "POST"
    )
    expect(JSON.parse((enqueueCalls[0][1] as RequestInit).body as string)).toMatchObject({ chat_message: { text: "Refactor the aqueduct service" } })
  })

  it("moves scratchpad attachments to the queue", async () => {
    const queuedAttachment = { id: 41, name: "diagram.png", mime_type: "image/png", size: 6, url: "/attachments/41" }
    const afterEnqueue = {
      ...chatPayload({
        scratchpad_items: [
          {
            id: 1,
            content: "",
            text: "",
            attachments: [queuedAttachment],
            app_update_path: "/api/v1/app/chats/8/scratchpad_items/1",
            app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1"
          }
        ]
      }),
      agent_busy: true,
      queued_messages: [
        {
          id: 20,
          text: "",
          attachments: [queuedAttachment],
          created_at: null,
          app_update_path: "/api/v1/app/chats/8/queued_messages/20",
          app_delete_path: "/api/v1/app/chats/8/queued_messages/20"
        }
      ]
    }
    const afterDelete = chatPayload({ scratchpad_items: [], queued_messages: afterEnqueue.queued_messages })

    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (String(input) === "/api/v1/app/chats/8/queued_messages" && (init as RequestInit)?.method === "POST") {
        return Promise.resolve(jsonResponse(afterEnqueue))
      }
      if (String(input) === "/api/v1/app/chats/8/scratchpad_items/1" && (init as RequestInit)?.method === "DELETE") {
        return Promise.resolve(jsonResponse(afterDelete))
      }
      return Promise.resolve(
        jsonResponse({
          ...chatPayload({
            scratchpad_items: [
              {
                id: 1,
                content: "",
                text: "",
                attachments: [queuedAttachment],
                app_update_path: "/api/v1/app/chats/8/scratchpad_items/1",
                app_delete_path: "/api/v1/app/chats/8/scratchpad_items/1"
              }
            ]
          }),
          agent_busy: true
        })
      )
    })

    renderRoute()

    await screen.findByText("Attachment-only draft")
    fireEvent.click(screen.getByRole("button", { name: "Queue" }))

    await waitFor(() => {
      expect(
        fetchMock.mock.calls.filter(
          (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/queued_messages" && (call[1] as RequestInit)?.method === "POST"
        )
      ).toHaveLength(1)
    })
    const enqueueCalls = fetchMock.mock.calls.filter(
      (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/queued_messages" && (call[1] as RequestInit)?.method === "POST"
    )
    expect(JSON.parse((enqueueCalls[0][1] as RequestInit).body as string)).toEqual({
      chat_message: { text: "", attachments: [{ id: 41 }] }
    })
  })

  it("does not show the panel when agent is active but scratchpad is empty", async () => {
    mockChatRouteFetch({ ...chatPayload({ scratchpad_items: [] }), agent_busy: true })
    renderRoute()

    await screen.findByPlaceholderText("Queue a follow-up message...")
    expect(screen.queryByText("Scratch pad")).not.toBeInTheDocument()
  })
})

describe("queued message stash", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("shows a Stash button on each queued message row", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      return Promise.resolve(
        jsonResponse(
          chatPayload({
            queued_messages: [
              {
                id: 14,
                text: "Check the forum routes",
                created_at: null,
                app_update_path: "/api/v1/app/chats/8/queued_messages/14",
                app_delete_path: "/api/v1/app/chats/8/queued_messages/14"
              }
            ]
          })
        )
      )
    })
    renderRoute()

    await screen.findByText("Check the forum routes")
    expect(screen.getByRole("button", { name: "Stash" })).toBeInTheDocument()
  })

  it("calls POST scratchpad_items then DELETE queued message on Stash click", async () => {
    const afterCreate = chatPayload({
      queued_messages: [
        {
          id: 14,
          text: "Check the forum routes",
          created_at: null,
          app_update_path: "/api/v1/app/chats/8/queued_messages/14",
          app_delete_path: "/api/v1/app/chats/8/queued_messages/14"
        }
      ],
      scratchpad_items: [
        {
          id: 5,
          content: "Check the forum routes",
          app_update_path: "/api/v1/app/chats/8/scratchpad_items/5",
          app_delete_path: "/api/v1/app/chats/8/scratchpad_items/5"
        }
      ]
    })
    const afterDelete = chatPayload({ scratchpad_items: afterCreate.scratchpad_items, queued_messages: [] })

    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (String(input) === "/api/v1/app/chats/8/scratchpad_items" && (init as RequestInit)?.method === "POST") {
        return Promise.resolve(jsonResponse(afterCreate))
      }
      if (String(input) === "/api/v1/app/chats/8/queued_messages/14" && (init as RequestInit)?.method === "DELETE") {
        return Promise.resolve(jsonResponse(afterDelete))
      }
      return Promise.resolve(
        jsonResponse(
          chatPayload({
            queued_messages: [
              {
                id: 14,
                text: "Check the forum routes",
                created_at: null,
                app_update_path: "/api/v1/app/chats/8/queued_messages/14",
                app_delete_path: "/api/v1/app/chats/8/queued_messages/14"
              }
            ]
          })
        )
      )
    })

    renderRoute()

    await screen.findByText("Check the forum routes")
    fireEvent.click(screen.getByRole("button", { name: "Stash" }))

    await waitFor(() => {
      expect(screen.queryByText("Queued messages")).not.toBeInTheDocument()
    })

    expect(
      fetchMock.mock.calls.some((call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/scratchpad_items" && (call[1] as RequestInit)?.method === "POST")
    ).toBe(true)
    expect(
      fetchMock.mock.calls.some(
        (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/queued_messages/14" && (call[1] as RequestInit)?.method === "DELETE"
      )
    ).toBe(true)

    const stashCalls = fetchMock.mock.calls.filter(
      (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/scratchpad_items" && (call[1] as RequestInit)?.method === "POST"
    )
    expect(JSON.parse((stashCalls[0][1] as RequestInit).body as string)).toEqual({ scratchpad_item: { content: "Check the forum routes" } })
  })

  it("moves queued attachments to scratchpad", async () => {
    const attachment = { id: 42, name: "queue.png", mime_type: "image/png", size: 6, url: "/attachments/42" }
    const afterCreate = chatPayload({
      queued_messages: [
        {
          id: 14,
          text: "",
          attachments: [attachment],
          created_at: null,
          app_update_path: "/api/v1/app/chats/8/queued_messages/14",
          app_delete_path: "/api/v1/app/chats/8/queued_messages/14"
        }
      ],
      scratchpad_items: [
        {
          id: 5,
          content: "",
          text: "",
          attachments: [attachment],
          app_update_path: "/api/v1/app/chats/8/scratchpad_items/5",
          app_delete_path: "/api/v1/app/chats/8/scratchpad_items/5"
        }
      ]
    })
    const afterDelete = chatPayload({ scratchpad_items: afterCreate.scratchpad_items, queued_messages: [] })

    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (String(input) === "/api/v1/app/chats/8/scratchpad_items" && (init as RequestInit)?.method === "POST") {
        return Promise.resolve(jsonResponse(afterCreate))
      }
      if (String(input) === "/api/v1/app/chats/8/queued_messages/14" && (init as RequestInit)?.method === "DELETE") {
        return Promise.resolve(jsonResponse(afterDelete))
      }
      return Promise.resolve(
        jsonResponse(
          chatPayload({
            queued_messages: [
              {
                id: 14,
                text: "",
                attachments: [attachment],
                created_at: null,
                app_update_path: "/api/v1/app/chats/8/queued_messages/14",
                app_delete_path: "/api/v1/app/chats/8/queued_messages/14"
              }
            ]
          })
        )
      )
    })

    renderRoute()

    await screen.findByText("Attachment-only draft")
    expect(screen.getByText("1 image")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Stash" }))

    await waitFor(() => {
      expect(
        fetchMock.mock.calls.filter(
          (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/scratchpad_items" && (call[1] as RequestInit)?.method === "POST"
        )
      ).toHaveLength(1)
    })
    const stashCalls = fetchMock.mock.calls.filter(
      (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/scratchpad_items" && (call[1] as RequestInit)?.method === "POST"
    )
    expect(JSON.parse((stashCalls[0][1] as RequestInit).body as string)).toEqual({
      scratchpad_item: { content: "", attachments: [{ id: 42 }] }
    })
  })
})

describe("scratchpad panel via + menu", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("shows a Scratch pad button inside the + attachment popover", async () => {
    mockChatRouteFetch(chatPayload({ scratchpad_items: [] }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Add attachment" }))

    const dialog = screen.getByRole("dialog", { name: "Add attachment" })
    expect(within(dialog).getByRole("button", { name: /scratch pad/i })).toBeInTheDocument()
  })

  it("opens the scratchpad panel when clicking Scratch pad in the + menu even with no items", async () => {
    mockChatRouteFetch(chatPayload({ scratchpad_items: [] }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.queryByRole("button", { name: "Close scratch pad" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Add attachment" }))
    fireEvent.click(within(screen.getByRole("dialog", { name: "Add attachment" })).getByRole("button", { name: /scratch pad/i }))

    expect(screen.queryByRole("dialog", { name: "Add attachment" })).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Close scratch pad" })).toBeInTheDocument()
  })

  it("closes the scratchpad panel when clicking the dismiss button", async () => {
    mockChatRouteFetch(chatPayload({ scratchpad_items: [] }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Add attachment" }))
    fireEvent.click(within(screen.getByRole("dialog", { name: "Add attachment" })).getByRole("button", { name: /scratch pad/i }))

    expect(screen.getByRole("button", { name: "Close scratch pad" })).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Close scratch pad" }))

    expect(screen.queryByRole("button", { name: "Close scratch pad" })).not.toBeInTheDocument()
  })

  it("toggles the scratchpad panel closed on second + menu click when open", async () => {
    mockChatRouteFetch(chatPayload({ scratchpad_items: [] }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")

    fireEvent.click(screen.getByRole("button", { name: "Add attachment" }))
    fireEvent.click(within(screen.getByRole("dialog", { name: "Add attachment" })).getByRole("button", { name: /scratch pad/i }))
    expect(screen.getByRole("button", { name: "Close scratch pad" })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Add attachment" }))
    fireEvent.click(within(screen.getByRole("dialog", { name: "Add attachment" })).getByRole("button", { name: /scratch pad/i }))
    expect(screen.queryByRole("button", { name: "Close scratch pad" })).not.toBeInTheDocument()
  })
})

describe("scratchpad panel via + menu", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("shows a Scratch pad button inside the + attachment popover", async () => {
    mockChatRouteFetch(chatPayload({ scratchpad_items: [] }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Add attachment" }))

    const dialog = screen.getByRole("dialog", { name: "Add attachment" })
    expect(within(dialog).getByRole("button", { name: /scratch pad/i })).toBeInTheDocument()
  })

  it("opens the scratchpad panel when clicking Scratch pad in the + menu even with no items", async () => {
    mockChatRouteFetch(chatPayload({ scratchpad_items: [] }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.queryByRole("button", { name: "Close scratch pad" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Add attachment" }))
    fireEvent.click(within(screen.getByRole("dialog", { name: "Add attachment" })).getByRole("button", { name: /scratch pad/i }))

    expect(screen.queryByRole("dialog", { name: "Add attachment" })).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Close scratch pad" })).toBeInTheDocument()
  })

  it("closes the scratchpad panel when clicking the dismiss button", async () => {
    mockChatRouteFetch(chatPayload({ scratchpad_items: [] }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Add attachment" }))
    fireEvent.click(within(screen.getByRole("dialog", { name: "Add attachment" })).getByRole("button", { name: /scratch pad/i }))

    expect(screen.getByRole("button", { name: "Close scratch pad" })).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Close scratch pad" }))

    expect(screen.queryByRole("button", { name: "Close scratch pad" })).not.toBeInTheDocument()
  })

  it("toggles the scratchpad panel closed on second + menu click when open", async () => {
    mockChatRouteFetch(chatPayload({ scratchpad_items: [] }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")

    fireEvent.click(screen.getByRole("button", { name: "Add attachment" }))
    fireEvent.click(within(screen.getByRole("dialog", { name: "Add attachment" })).getByRole("button", { name: /scratch pad/i }))
    expect(screen.getByRole("button", { name: "Close scratch pad" })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Add attachment" }))
    fireEvent.click(within(screen.getByRole("dialog", { name: "Add attachment" })).getByRole("button", { name: /scratch pad/i }))
    expect(screen.queryByRole("button", { name: "Close scratch pad" })).not.toBeInTheDocument()
  })
})

describe("AgentQuestions markdown rendering", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("renders bold markdown in question text as a <strong> element", async () => {
    mockChatRouteFetch(
      chatPayload({
        agent_questions: [
          {
            id: 1,
            questions: [{ question: "Should we use **fiber** or threads?", options: null, multiple: false }],
            asked_at: "2026-07-18T12:00:00Z",
            app_answer_path: "/api/v1/app/chats/8/agent_questions/1/answer"
          }
        ]
      })
    )

    renderRoute()

    const questions = await screen.findByRole("region", { name: "Agent questions" })
    const strong = within(questions).getByRole("strong")
    expect(strong).toHaveTextContent("fiber")
    expect(screen.queryByText(/\*\*fiber\*\*/)).not.toBeInTheDocument()
  })
})

describe("AgentQuestions wizard", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  const ANSWER_PATH = "/api/v1/app/chats/8/agent_questions/1/answer"

  function mockAgentQuestionsRouteFetch(agentQuestions: Array<Record<string, unknown>>) {
    const answerCalls: Array<{ path: string; body: { answers?: unknown[] } }> = []
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === ANSWER_PATH && init?.method === "POST") {
        answerCalls.push({ path, body: JSON.parse(String(init.body || "{}")) })
        return Promise.resolve(jsonResponse(chatPayload({ agent_questions: [] }, { message: "Answer submitted." })))
      }

      return Promise.resolve(jsonResponse(chatPayload({ agent_questions: agentQuestions })))
    })
    return { fetchMock, answerCalls }
  }

  it("advances a single-select step immediately, lets Back change it, and submits the summary atomically", async () => {
    const { answerCalls } = mockAgentQuestionsRouteFetch([
      {
        id: 1,
        questions: [
          { question: "Which path?", options: ["Fast", "Careful"], multiple: false },
          { question: "Any notes?", options: null, multiple: false }
        ],
        asked_at: "2026-07-18T12:00:00Z",
        app_answer_path: ANSWER_PATH
      }
    ])

    renderRoute()

    await screen.findByText("Which path?")
    expect(screen.queryByRole("button", { name: "Back" })).not.toBeInTheDocument()
    // The generalized Stepper renders a "Question X of N" progress indicator up front.
    expect(screen.getByText("Question 1")).toBeInTheDocument()
    expect(screen.getByText("Question 2")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Fast" }))

    // Single-select commits and advances without a separate POST.
    await screen.findByText("Any notes?")
    expect(screen.queryByText("Which path?")).not.toBeInTheDocument()
    expect(answerCalls).toHaveLength(0)

    fireEvent.click(screen.getByRole("button", { name: "Back" }))
    await screen.findByText("Which path?")

    // Re-answering the first step overwrites the earlier draft.
    fireEvent.click(screen.getByRole("button", { name: "Careful" }))
    await screen.findByText("Any notes?")

    fireEvent.change(screen.getByLabelText("Custom answer"), { target: { value: "None." } })
    fireEvent.click(screen.getByRole("button", { name: "Submit" }))

    await screen.findByText("Review your answers")
    expect(screen.getByText("Careful")).toBeInTheDocument()
    expect(screen.getByText("None.")).toBeInTheDocument()
    expect(answerCalls).toHaveLength(0)

    fireEvent.click(screen.getByRole("button", { name: "Submit all answers" }))

    await waitFor(() => expect(answerCalls).toHaveLength(1))
    expect(answerCalls[0].body.answers).toEqual(["Careful", "None."])
    await screen.findByText("Answer submitted.")
    expect(screen.queryByRole("region", { name: "Agent questions" })).not.toBeInTheDocument()
  })

  it("requires an explicit Submit for multi-select and preserves the checked state across Back", async () => {
    mockAgentQuestionsRouteFetch([
      {
        id: 1,
        questions: [
          { question: "Which tools?", options: ["Fiber", "Threads", "Locks"], multiple: true },
          { question: "Any notes?", options: null, multiple: false }
        ],
        asked_at: "2026-07-18T12:00:00Z",
        app_answer_path: ANSWER_PATH
      }
    ])

    renderRoute()

    await screen.findByText("Which tools?")
    expect(screen.getByRole("button", { name: "Submit" })).toBeDisabled()

    fireEvent.click(screen.getByRole("checkbox", { name: "Toggle Fiber" }))
    fireEvent.click(screen.getByRole("checkbox", { name: "Toggle Threads" }))
    expect(screen.getByRole("button", { name: "Submit" })).toBeEnabled()

    // Checking boxes alone must not advance the wizard.
    expect(screen.getByText("Which tools?")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Submit" }))
    await screen.findByText("Any notes?")

    fireEvent.click(screen.getByRole("button", { name: "Back" }))
    await screen.findByText("Which tools?")

    expect(screen.getByRole("checkbox", { name: "Toggle Fiber" })).toBeChecked()
    expect(screen.getByRole("checkbox", { name: "Toggle Threads" })).toBeChecked()
    expect(screen.getByRole("checkbox", { name: "Toggle Locks" })).not.toBeChecked()
  })

  it("renders no wizard chrome for a single question and posts immediately", async () => {
    const { answerCalls } = mockAgentQuestionsRouteFetch([
      {
        id: 1,
        questions: [{ question: "Which path?", options: ["Fast", "Careful"], multiple: false }],
        asked_at: "2026-07-18T12:00:00Z",
        app_answer_path: ANSWER_PATH
      }
    ])

    renderRoute()

    await screen.findByText("Which path?")
    expect(screen.queryByRole("button", { name: "Back" })).not.toBeInTheDocument()
    expect(screen.queryByText("Review your answers")).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Fast" }))

    await waitFor(() => expect(answerCalls).toHaveLength(1))
    expect(answerCalls[0].body.answers).toEqual(["Fast"])
  })

  it("records the decline literal for a free-text step", async () => {
    const { answerCalls } = mockAgentQuestionsRouteFetch([
      {
        id: 1,
        questions: [{ question: "Anything else?", options: null, multiple: false }],
        asked_at: "2026-07-18T12:00:00Z",
        app_answer_path: ANSWER_PATH
      }
    ])

    renderRoute()

    await screen.findByText("Anything else?")
    fireEvent.click(screen.getByRole("button", { name: "Decline to answer" }))

    await waitFor(() => expect(answerCalls).toHaveLength(1))
    expect(answerCalls[0].body.answers).toEqual(["I decline to answer."])
  })

  it("records the decline literal as an array for a multi-select step", async () => {
    const { answerCalls } = mockAgentQuestionsRouteFetch([
      {
        id: 1,
        questions: [{ question: "Which tools?", options: ["Fiber", "Threads"], multiple: true }],
        asked_at: "2026-07-18T12:00:00Z",
        app_answer_path: ANSWER_PATH
      }
    ])

    renderRoute()

    await screen.findByText("Which tools?")
    fireEvent.click(screen.getByRole("button", { name: "Decline to answer" }))

    await waitFor(() => expect(answerCalls).toHaveLength(1))
    expect(answerCalls[0].body.answers).toEqual([["I decline to answer."]])
  })
})

describe("group chat participants and composer hint", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  function groupParticipants() {
    return [
      { id: 1, name: "Marcus Cato", avatar_url: null, role: "owner" },
      { id: 2, name: "Livia Drusilla", avatar_url: null, role: "member" }
    ]
  }

  it("shows the @syrus mention hint in the composer for a group chat with 2+ participants", async () => {
    mockChatRouteFetch(chatPayload({ chat: { conversation_kind: "group", participants: groupParticipants() } }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.getByTestId("group-mention-hint")).toBeInTheDocument()
  })

  it("does not show the mention hint in a direct chat", async () => {
    mockChatRouteFetch(chatPayload())
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.queryByTestId("group-mention-hint")).not.toBeInTheDocument()
  })

  it("does not show the mention hint once the group is down to one participant", async () => {
    mockChatRouteFetch(
      chatPayload({
        chat: { conversation_kind: "group", participants: [{ id: 1, name: "Marcus Cato", avatar_url: null, role: "owner" }] }
      })
    )
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.queryByTestId("group-mention-hint")).not.toBeInTheDocument()
  })

  it("renders the participant list in the chat header for a group chat", async () => {
    mockChatRouteFetch(chatPayload({ chat: { current_user_id: 1, conversation_kind: "group", participants: groupParticipants() } }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.getByText("Marcus Cato")).toBeInTheDocument()
    expect(screen.getByText("Livia Drusilla")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Leave chat" })).not.toBeInTheDocument()
  })

  it("adds a participant through the invite picker", async () => {
    const payload = chatPayload({ chat: { conversation_kind: "group", participants: groupParticipants() } })
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/bootstrap") {
        return Promise.resolve(jsonResponse({ current_user: { id: 1, display_name: "Marcus Cato" } }))
      }
      if (path.startsWith("/api/v1/app/users/invitable")) {
        return Promise.resolve(jsonResponse({ v: 1, users: [{ id: 3, name: "Cicero", avatar_url: null }] }))
      }
      if (path === "/api/v1/app/chats/8/participants" && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse(
            {
              participants: [...groupParticipants(), { id: 3, name: "Cicero", avatar_url: null, role: "member" }]
            },
            201
          )
        )
      }

      return Promise.resolve(jsonResponse(payload))
    })

    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: /Add participant/i }))

    const option = await screen.findByRole("option", { name: /Cicero/i })
    fireEvent.click(option)
    fireEvent.click(screen.getByRole("button", { name: "Add" }))

    await waitFor(() => {
      expect(fetchMock.mock.calls.some((call) => String(call[0]) === "/api/v1/app/chats/8/participants" && (call[1] as RequestInit)?.method === "POST")).toBe(
        true
      )
    })
    await waitFor(() => {
      expect(screen.queryByRole("dialog", { name: "Add participant" })).not.toBeInTheDocument()
    })
    expect(screen.getAllByText("Cicero").length).toBeGreaterThan(0)
  })

  it("removes another participant from the group", async () => {
    const payload = chatPayload({ chat: { current_user_id: 1, conversation_kind: "group", participants: groupParticipants() } })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/bootstrap") {
        return Promise.resolve(jsonResponse({ current_user: { id: 1, display_name: "Marcus Cato" } }))
      }
      if (path === "/api/v1/app/chats/8/participants/2" && init?.method === "DELETE") {
        return Promise.resolve(jsonResponse({ participants: [groupParticipants()[0]] }))
      }

      return Promise.resolve(jsonResponse(payload))
    })

    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Remove Livia Drusilla" }))

    await waitFor(() => {
      expect(screen.queryByText("Livia Drusilla")).not.toBeInTheDocument()
    })
  })

  it("leaves the group chat when the current user removes themselves, navigating away", async () => {
    const payload = chatPayload({ chat: { current_user_id: 2, conversation_kind: "group", participants: groupParticipants() } })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/bootstrap") {
        return Promise.resolve(jsonResponse({ current_user: { id: 1, display_name: "Marcus Cato" } }))
      }
      if (path === "/api/v1/app/chats/8/participants/2" && init?.method === "DELETE") {
        return Promise.resolve(jsonResponse({ participants: [groupParticipants()[0]] }))
      }

      return Promise.resolve(jsonResponse(payload))
    })

    renderRouteWithLocation()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(await screen.findByRole("button", { name: "Leave chat" }))

    await waitFor(() => {
      expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/dashboard/jobs")
    })
  })

  it("leaves the group chat when another participant removes the current user", async () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    mockChatRouteFetch(
      chatPayload({
        chat: { current_user_id: 1, conversation_kind: "group", participants: groupParticipants() }
      })
    )
    renderRouteWithLocation(queryClient)

    await screen.findByPlaceholderText("Ask about this repository...")
    act(() => {
      applyAppEvent(queryClient, {
        type: "updated",
        resource: "chat",
        id: 8,
        changed: ["participants"],
        payload: {
          action: "update_participants",
          conversation_kind: "group",
          participants: [groupParticipants()[1]]
        }
      })
    })

    await waitFor(() => {
      expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/dashboard/jobs")
    })
  })
})

describe("shared chat recipient view", () => {
  it("marks the desktop chat as read-only without issuing mark_read", async () => {
    mockDesktopViewport()
    const fetchMock = mockChatRouteFetch(chatPayload({ chat: { read_only: true } }))

    renderRoute()

    expect(await screen.findByText("Read-only")).toBeInTheDocument()
    expect(screen.getByText("This live chat was shared with you. You can read new messages but cannot post.")).toBeInTheDocument()
    expect(screen.queryByPlaceholderText("Ask about this repository...")).not.toBeInTheDocument()
    expect(fetchMock.mock.calls.some(([input, init]) => String(input).endsWith("/mark_read") && init?.method === "PATCH")).toBe(false)
  })

  it("keeps the shared chat title and read-only context visible on mobile", async () => {
    mockMobileViewport()
    mockChatRouteFetch(chatPayload({ chat: { read_only: true, title: "Shared release plan" } }))

    renderRoute()

    expect(await screen.findByText("Shared release plan")).toBeInTheDocument()
    expect(screen.getByText("Read-only")).toBeInTheDocument()
  })
})

describe("chat agent roster", () => {
  beforeEach(() => {
    window.localStorage.clear()
  })

  const agentRoster = [
    {
      id: 7,
      name: "Maya",
      handle: "maya",
      accent_hex: "#b6492e",
      avatar_key: null,
      avatar_url: null,
      removable: true,
      after_reply: "wake" as const
    }
  ]

  it("shows a removable roster affordance on mobile", async () => {
    mockMobileViewport()
    const payload = chatPayload({}, { agent_roster: agentRoster })
    const requests: Array<{ path: string; method?: string }> = []
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      requests.push({ path, method: init?.method })
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") return Promise.resolve(new Response(null, { status: 204 }))
      if (path === "/api/v1/app/chats/8/agents/7" && init?.method === "DELETE") return Promise.resolve(new Response(null, { status: 204 }))
      return Promise.resolve(jsonResponse(payload))
    })

    renderRoute()

    const roster = await screen.findByTestId("mobile-chat-agent-roster")
    expect(roster).toHaveClass("mt-[var(--mobile-chrome-visible-top-inset,0px)]")
    expect(within(roster).getByText("Agents in this chat")).toBeInTheDocument()
    const author = within(roster).getByTitle("Maya (@maya)")
    expect(author).toHaveClass("min-w-[4rem]", "max-w-[10rem]", "shrink-0", "truncate")
    expect(author).toHaveTextContent("Maya @maya")
    fireEvent.click(within(roster).getByRole("button", { name: "Remove Maya from chat" }))

    await waitFor(() => expect(screen.queryByTestId("mobile-chat-agent-roster")).not.toBeInTheDocument())
    expect(requests).toContainEqual({ path: "/api/v1/app/chats/8/agents/7", method: "DELETE" })
  })

  it("updates the roster after-reply policy", async () => {
    mockDesktopViewport()
    const payload = chatPayload({}, { agent_roster: agentRoster })
    const requests: Array<{ path: string; method?: string; body?: string }> = []
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      requests.push({ path, method: init?.method, body: init?.body?.toString() })
      if (path === "/api/v1/app/chats/8/agents/7" && init?.method === "PATCH") {
        return Promise.resolve(jsonResponse({ agent: { ...agentRoster[0], after_reply: "quiet" } }))
      }
      return Promise.resolve(jsonResponse(payload))
    })

    renderRoute()

    fireEvent.change(await screen.findByRole("combobox", { name: "After Maya replies" }), { target: { value: "quiet" } })
    await waitFor(() =>
      expect(requests).toContainEqual({
        path: "/api/v1/app/chats/8/agents/7",
        method: "PATCH",
        body: jsonRequestBody({ after_reply: "quiet" })
      })
    )
  })
})

describe("open chat read tracking", () => {
  it("marks the chat read again after its last message changes", async () => {
    const focus = vi.spyOn(document, "hasFocus").mockReturnValue(true)
    const payload = chatPayload({ chat: { last_message_at: "2026-11-06T10:00:00Z" } })
    const markReadRequests: string[] = []
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path.endsWith("/mark_read") && init?.method === "PATCH") {
        markReadRequests.push(path)
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      return Promise.resolve(jsonResponse(payload))
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })

    renderRoute("/app-shell/chats/8", queryClient)

    await screen.findByText("Discuss aqueducts.")
    await waitFor(() => expect(markReadRequests).not.toHaveLength(0))
    const initialReads = markReadRequests.length
    act(() => {
      queryClient.setQueryData<ChatPayload>(chatQueryKey("8", ""), (current) =>
        current ? { ...current, chat: { ...current.chat, last_message_at: "2026-11-06T10:01:00Z" } } : current
      )
    })

    await waitFor(() => expect(markReadRequests.length).toBeGreaterThan(initialReads))
    focus.mockRestore()
  })

  it("refetches and retries when marking the open chat read fails", async () => {
    const focus = vi.spyOn(document, "hasFocus").mockReturnValue(true)
    const payload = chatPayload({ chat: { last_message_at: "2026-11-06T10:00:00Z" } })
    let markReadRequests = 0
    let refetchedAfterFailure = false
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path.endsWith("/mark_read") && init?.method === "PATCH") {
        markReadRequests += 1
        return Promise.resolve(new Response(null, { status: markReadRequests === 1 ? 503 : 204 }))
      }
      if (markReadRequests > 0 && path === "/api/v1/app/chats/8") refetchedAfterFailure = true
      return Promise.resolve(jsonResponse(payload))
    })

    renderRoute()

    await screen.findByText("Discuss aqueducts.")
    await waitFor(() => {
      expect(refetchedAfterFailure).toBe(true)
      expect(markReadRequests).toBeGreaterThan(1)
    })
    focus.mockRestore()
  })
})

function renderRoute(initialEntry = "/app-shell/chats/8", queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })) {
  render(
    <QueryClientProvider client={queryClient}>
      <MemoryRouter initialEntries={[initialEntry]}>
        <Routes>
          <Route element={<ChatRoute />} path="/app-shell/chats/:id" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function renderRouteWithMobileChromeContext(overrides: Partial<MobileChatHeaderControls> = {}) {
  const controls: MobileChatHeaderControls = {
    autoHideEnabled: false,
    hidden: false,
    hideHeader: vi.fn(),
    offset: 0,
    reportScrollDelta: vi.fn(),
    revealHeader: vi.fn(),
    setContentHeight: vi.fn(),
    topInset: 0,
    visibleTopInset: 0,
    ...overrides
  }

  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MobileChatHeaderContext.Provider value={controls}>
        <MemoryRouter initialEntries={["/app-shell/chats/8"]}>
          <Routes>
            <Route element={<ChatRoute />} path="/app-shell/chats/:id" />
          </Routes>
        </MemoryRouter>
      </MobileChatHeaderContext.Provider>
    </QueryClientProvider>
  )
}

function renderRouteWithAwayLink() {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={["/app-shell/chats/8"]}>
        <Routes>
          <Route element={<ChatRouteWithAwayLink />} path="/app-shell/chats/:id" />
          <Route element={<AwayPage />} path="/app-shell/away" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function renderRouteWithChatSwitch() {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={["/app-shell/chats/8"]}>
        <Routes>
          <Route element={<ChatRouteWithChatSwitch />} path="/app-shell/chats/:id" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function ChatRouteWithAwayLink() {
  return (
    <>
      <Link to="/app-shell/away">Go away</Link>
      <ChatRoute />
    </>
  )
}

function ChatRouteWithChatSwitch() {
  return (
    <>
      <Link to="/app-shell/chats/9">Open canal chat</Link>
      <ChatRoute />
    </>
  )
}

function AwayPage() {
  return (
    <>
      <div>Away page</div>
      <Link to="/app-shell/chats/8">Go back</Link>
    </>
  )
}

// Unlike mockDesktopViewport/mockMobileViewport (a fixed snapshot), this
// keeps the registered matchMedia change listener so a test can flip the
// breakpoint mid-session the way a real window resize would.
function mockDynamicViewport(initialDesktop: boolean) {
  let matches = initialDesktop
  const listeners = new Set<(event: { matches: boolean }) => void>()
  const mediaQueryList = {
    get matches() {
      return matches
    },
    media: "(min-width: 1024px)",
    onchange: null,
    addEventListener: (_event: string, listener: (event: { matches: boolean }) => void) => {
      listeners.add(listener)
    },
    removeEventListener: (_event: string, listener: (event: { matches: boolean }) => void) => {
      listeners.delete(listener)
    },
    addListener: (listener: (event: { matches: boolean }) => void) => listeners.add(listener),
    removeListener: (listener: (event: { matches: boolean }) => void) => listeners.delete(listener),
    dispatchEvent: vi.fn()
  }

  Object.defineProperty(window, "matchMedia", {
    configurable: true,
    writable: true,
    value: vi.fn(() => mediaQueryList)
  })

  return {
    setDesktop(next: boolean) {
      matches = next
      listeners.forEach((listener) => listener({ matches: next }))
    }
  }
}

function renderRouteWithLocation(queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })) {
  render(
    <QueryClientProvider client={queryClient}>
      <MemoryRouter initialEntries={["/app-shell/chats/8"]}>
        <LocationProbe />
        <Routes>
          <Route element={<ChatRoute />} path="/app-shell/chats/:id" />
          <Route element={<div />} path="/app-shell/jobs" />
          <Route element={<div />} path="/app-shell/jobs/:id" />
          <Route element={<div />} path="/app-shell/epics/:id" />
          <Route element={<div />} path="/app-shell/dashboard/jobs" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function LocationProbe() {
  const location = useLocation()
  return (
    <div data-testid="location">
      {location.pathname}
      {location.search}
    </div>
  )
}

async function submitSlashCommand(command: string) {
  const textarea = await screen.findByPlaceholderText("Ask about this repository...")
  fireEvent.change(textarea, { target: { value: command } })
  fireEvent.click(screen.getByRole("button", { name: "Send message" }))
}

function mockChatRouteFetch(payload = chatPayload()) {
  return mockFetchWithUploads((input, init) => {
    const path = String(input)
    if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
      return Promise.resolve(new Response(null, { status: 204 }))
    }
    if (path === "/api/v1/app/chats/8/scheduled_messages" && init?.method === "POST") {
      const body = JSON.parse(String(init.body || "{}")).scheduled_message || {}
      return Promise.resolve(
        jsonResponse(
          {
            id: 1,
            body: body.body || "",
            fire_at: body.fire_at || new Date().toISOString(),
            message: "Message scheduled."
          },
          201
        )
      )
    }
    if (/^\/api\/v1\/app\/jobs\/\d+$/.test(path) && (!init?.method || init.method === "GET")) {
      return Promise.resolve(jsonResponse({ job: { entity_revision: 31 } }))
    }

    return Promise.resolve(jsonResponse(payload))
  })
}

function mockDictationFetch(payload = chatPayload(), options: { batchText?: string; batchError?: boolean } = {}) {
  vi.stubGlobal("XMLHttpRequest", fakeDictationXMLHttpRequestClass(options.batchText || "backend batch transcript", options.batchError))
  return vi.spyOn(window, "fetch").mockImplementation((input, init) => {
    const path = String(input)
    if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
      return Promise.resolve(new Response(null, { status: 204 }))
    }
    if (path === "/api/v1/app/chats/8/speech_to_text/stream" && init?.method === "POST") {
      return Promise.resolve(
        jsonResponse({
          stream: {
            transport: "action_cable",
            channel: "ChatDictationChannel",
            chat_session_id: 8,
            events: ["started", "ack", "transcript_delta", "done", "cancelled", "error"],
            fallback: {
              mode: "backend_batch",
              buffered_audio_required: true,
              endpoint: "/api/v1/app/chats/8/speech_to_text"
            }
          }
        })
      )
    }
    if (path === "/api/v1/app/chats/8/speech_to_text" && init?.method === "POST") {
      return Promise.resolve(
        jsonResponse({
          transcript: {
            text: options.batchText || "backend batch transcript",
            source: "backend_batch",
            confidence: null
          }
        })
      )
    }
    if (path === "/api/v1/app/chats/8/message" && init?.method === "POST") {
      return Promise.resolve(jsonResponse(payload))
    }

    return Promise.resolve(jsonResponse(payload))
  })
}

class FakeDictationXMLHttpRequest {
  method = ""
  url = ""
  responseType = ""
  response: unknown = null
  status = 0
  headers: Record<string, string> = {}
  body: XMLHttpRequestBodyInit | null = null
  onload: (() => void) | null = null
  onerror: (() => void) | null = null
  onabort: (() => void) | null = null

  constructor(
    private readonly transcriptText: string,
    private readonly batchError = false
  ) {}

  open(method: string, url: string) {
    this.method = method
    this.url = url
  }

  setRequestHeader(name: string, value: string) {
    this.headers[name] = value
  }

  send(body: XMLHttpRequestBodyInit | null) {
    this.body = body
    this.status = this.batchError ? 502 : 200
    this.response = this.batchError
      ? { error: { code: "speech_to_text_transcription_failed", message: "model unavailable" } }
      : {
          transcript: {
            text: this.transcriptText,
            source: "backend_batch",
            confidence: null
          }
        }
    window.setTimeout(() => this.onload?.(), 0)
  }

  abort() {
    this.onabort?.()
  }
}

function fakeDictationXMLHttpRequestClass(transcriptText: string, batchError = false) {
  return class extends FakeDictationXMLHttpRequest {
    constructor() {
      super(transcriptText, batchError)
      dictationBatchRequests.push(this)
    }
  }
}

function chatPayloadWithDictation(options: { streaming?: boolean; batch?: boolean; browser?: boolean }) {
  const payload = chatPayload({}, { speech_to_text: speechCapability(options) })
  return {
    ...payload,
    paths: {
      ...payload.paths,
      ...speechPaths()
    }
  }
}

function speechCapability(options: { streaming?: boolean; batch?: boolean; browser?: boolean }) {
  return {
    enabled: Boolean(options.streaming || options.batch || options.browser),
    modes: {
      backend_streaming: { available: Boolean(options.streaming) },
      backend_batch: { available: Boolean(options.batch) },
      browser: { available: Boolean(options.browser) }
    }
  }
}

function speechPaths() {
  return {
    app_speech_to_text_batch_path: "/api/v1/app/chats/8/speech_to_text",
    app_speech_to_text_stream_path: "/api/v1/app/chats/8/speech_to_text/stream"
  }
}

function mockAudioPermission(result: Promise<MediaStream> | (() => Promise<MediaStream>) = () => Promise.resolve(fakeMediaStream())) {
  Object.defineProperty(navigator, "mediaDevices", {
    configurable: true,
    value: {
      getUserMedia: vi.fn(() => (typeof result === "function" ? result() : result))
    }
  })
}

function fakeMediaStream() {
  return {
    getTracks: () => [{ stop: vi.fn() }]
  } as unknown as MediaStream
}

function installMediaRecorderMock() {
  class FakeMediaRecorder {
    static isTypeSupported() {
      return true
    }

    state: "inactive" | "recording" = "inactive"
    ondataavailable: ((event: BlobEvent) => void) | null = null
    onstop: (() => void) | null = null

    constructor(_stream: MediaStream, _options?: MediaRecorderOptions) {}

    start() {
      this.state = "recording"
    }

    stop() {
      this.state = "inactive"
      this.ondataavailable?.({ data: new Blob(["a".repeat(512)], { type: "audio/webm" }) } as BlobEvent)
      this.onstop?.()
    }
  }

  vi.stubGlobal("MediaRecorder", FakeMediaRecorder)
}

function installSpeechRecognitionMock() {
  const holder: { lastInstance: SpeechRecognitionMock | null } = { lastInstance: null }

  class SpeechRecognitionMock {
    continuous = false
    interimResults = false
    onresult: ((event: { resultIndex: number; results: Array<{ isFinal: boolean; 0: { transcript: string } }> }) => void) | null = null
    onerror: ((event: { error?: string }) => void) | null = null
    onend: (() => void) | null = null
    start = vi.fn()
    stop = vi.fn(() => this.onend?.())

    constructor() {
      holder.lastInstance = this
    }
  }

  vi.stubGlobal("SpeechRecognition", SpeechRecognitionMock)
  return holder
}

let restoreClipboardMock: (() => void) | null = null

function mockClipboardWrite() {
  const originalClipboard = Object.getOwnPropertyDescriptor(navigator, "clipboard")
  const writeText = vi.fn().mockResolvedValue(undefined)

  Object.defineProperty(navigator, "clipboard", {
    configurable: true,
    value: { writeText }
  })

  restoreClipboardMock = () => {
    if (originalClipboard) {
      Object.defineProperty(navigator, "clipboard", originalClipboard)
    } else {
      Reflect.deleteProperty(navigator, "clipboard")
    }
  }

  return writeText
}

function mockChatPayload(payload: unknown) {
  vi.spyOn(window, "fetch").mockImplementation((input, init) => {
    const path = String(input)
    if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
      return Promise.resolve(new Response(null, { status: 204 }))
    }
    return Promise.resolve(jsonResponse(payload))
  })
}

function attachedCodingJob(overrides: Record<string, unknown> = {}) {
  return {
    id: 42,
    slug: "JOB-42",
    title: "Repair aqueduct flow",
    state: "coding",
    branch_name: "syrus/job-42",
    checkout_branch: "syrus/job-42",
    checkout_uncommitted: false,
    can_submit: true,
    can_cancel: true,
    app_path: "/jobs/42",
    ...overrides
  }
}

// Evaluates a `(min-width: Npx)` / `(max-width: Npx)` query against a
// simulated viewport width, the way a real browser's matchMedia would.
// Chat.tsx registers matchMedia listeners at more than one breakpoint (the
// app-wide 1024px used by ChatView's header and ChatWorkspace's own wider
// CHAT_WORKSPACE_SPLIT_MIN_WIDTH split), so a mock keyed to one literal
// breakpoint string silently stops covering the other.
function mockViewportWidth(width: number) {
  Object.defineProperty(window, "matchMedia", {
    configurable: true,
    writable: true,
    value: vi.fn((query: string) => ({
      matches: matchesViewportWidth(query, width),
      media: query,
      onchange: null,
      addEventListener: vi.fn(),
      removeEventListener: vi.fn(),
      addListener: vi.fn(),
      removeListener: vi.fn(),
      dispatchEvent: vi.fn()
    }))
  })
}

function matchesViewportWidth(query: string, width: number) {
  const minMatch = query.match(/min-width:\s*(\d+)px/)
  if (minMatch) return width >= Number(minMatch[1])

  const maxMatch = query.match(/max-width:\s*(\d+)px/)
  if (maxMatch) return width <= Number(maxMatch[1])

  return false
}

function mockDesktopViewport() {
  mockViewportWidth(1920)
}

function mockMobileViewport() {
  mockViewportWidth(375)
}

function messageWithProposal(id: number, chatProposal: Record<string, unknown>) {
  return {
    type: "message",
    id,
    role: "assistant",
    tool_name: null,
    content: { text: `Discuss proposal ${id}.` },
    text: `Discuss proposal ${id}.`,
    bookmarkable: true,
    proposal: chatProposal
  }
}

function chatMessage(id: number, role: "assistant" | "user" | "system", text: string, createdAt: Date) {
  return {
    type: "message",
    id,
    role,
    tool_name: null,
    content: { text },
    text,
    bookmarkable: true,
    created_at: createdAt.toISOString()
  }
}

function localDateAt(hour: number, minute: number, dayOffset = 0) {
  const date = new Date()
  date.setDate(date.getDate() + dayOffset)
  date.setHours(hour, minute, 0, 0)
  return date
}

function shortTime(date: Date) {
  return date.toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" })
}

function dayLabel(date: Date) {
  const today = new Date()
  const todayStart = new Date(today.getFullYear(), today.getMonth(), today.getDate())
  const dateStart = new Date(date.getFullYear(), date.getMonth(), date.getDate())
  const dayDelta = Math.round((todayStart.getTime() - dateStart.getTime()) / (24 * 60 * 60 * 1000))

  if (dayDelta === 0) return "Today"
  if (dayDelta === 1) return "Yesterday"

  return date.toLocaleDateString(undefined, { weekday: "long", month: "long", day: "numeric" })
}

function developerUser() {
  return {
    id: 1,
    email_address: "dev@example.com",
    name: "Developer",
    first_name: null,
    last_name: null,
    display_name: "Developer",
    admin: false,
    role: "developer",
    scheduling_paused: false,
    landing_paused: false,
    agent_provider: "claude",
    chat_provider: "claude",
    agent_max_turns: 200,
    theme: "light",
    locale: "en"
  }
}

function proposal(overrides: Record<string, unknown> = {}) {
  return {
    id: 1,
    kind: "job",
    kind_label: "Job",
    state: "proposed",
    state_label: "Pending",
    title: "Survey aqueduct route",
    slug: "JOB-DRAFT-1",
    body: "Inspect the aqueduct route.",
    proposed: true,
    resolved: false,
    epic_bundle: false,
    scoped_repository_slug: null,
    dependency_slugs: [],
    dependencies: [],
    has_dependencies: false,
    target_epic_id: null,
    target_epic_label: null,
    app_update_path: "/api/v1/app/chats/8/proposals/1",
    app_confirm_path: "/api/v1/app/chats/8/proposals/1/confirm",
    app_reject_path: "/api/v1/app/chats/8/proposals/1/reject",
    materialized_label: null,
    materialized_path: null,
    materialized: null,
    ...overrides
  }
}

function chatGoal(overrides: Record<string, unknown> = {}) {
  return {
    id: 55,
    chat_session_id: 8,
    user_id: 1,
    repository_id: 3,
    prompt: "Keep filing aqueduct cleanup work",
    completion_condition: "All risky segments have Jobs",
    mode_snapshot: { mode: "planning" },
    status: "active",
    approval_policy: "manual",
    auto_file_proposals: false,
    auto_submit_jobs: false,
    iteration_count: 2,
    terminal_at: null,
    terminal_reason: null,
    terminal_details: null,
    created_at: "2026-08-29T12:00:00Z",
    updated_at: "2026-08-29T12:30:00Z",
    ...overrides
  }
}

function chatPayload(
  overrides: {
    chat?: Record<string, unknown>
    messages?: Array<Record<string, unknown>>
    bookmarks?: Array<Record<string, unknown>>
    scratchpad_items?: Array<Record<string, unknown>>
    queued_messages?: Array<Record<string, unknown>>
    agent_questions?: Array<Record<string, unknown>>
  } = {},
  rootOverrides: Record<string, unknown> = {}
) {
  return {
    chat: {
      id: 8,
      title: "Aqueduct planning",
      title_pending: false,
      pinned: false,
      pinned_context: null,
      chat_path: "/chats/8",
      repository: { id: 3, slug: "acme/widgets", repository_path: "/repositories/3" },
      stop_requested_at: null,
      cumulative_input_tokens: 12400,
      cumulative_output_tokens: 3200,
      cumulative_cost_usd: 0.0123,
      confirmed_proposal_count: 0,
      ...overrides.chat
    },
    chat_available: true,
    chat_provider_display_name: "Claude",
    turn_in_flight: false,
    agent_busy: false,
    switching_provider: false,
    has_more_older: false,
    pending_proposal_count: undefined,
    active_goal: null,
    attached_coding_job: null,
    messages: overrides.messages || [
      {
        type: "message",
        id: 9,
        role: "assistant",
        tool_name: null,
        content: { text: "Discuss aqueducts." },
        text: "Discuss aqueducts.",
        bookmarkable: true
      }
    ],
    bookmarks: overrides.bookmarks || [],
    recent_chats: [],
    pending_actions: [],
    agent_questions: overrides.agent_questions || [],
    queued_messages: overrides.queued_messages || [],
    scratchpad_items: overrides.scratchpad_items || [],
    documents_in_scope: [],
    preview_panels: [],
    workspace_tabs: [{ id: "whiteboard.canvas", label: "Whiteboard", label_key: "whiteboard:tab_whiteboard", component: "whiteboard/WhiteboardTab", order: 0 }],
    coding_mode_enabled: false,
    local_mode_enabled: false,
    local_tunnel_connected: false,
    speech_to_text: {
      enabled: false,
      modes: {
        backend_streaming: { available: false },
        backend_batch: { available: false },
        browser: { available: false }
      }
    },
    whiteboard: {
      version: 1,
      elements: [],
      appState: {},
      files: {}
    },
    paths: {
      credentials_path: "/credentials",
      repositories_path: "/repositories",
      app_messages_path: "/api/v1/app/chats/8/messages",
      app_message_path: "/api/v1/app/chats/8/message",
      app_rename_path: "/api/v1/app/chats/8/rename",
      app_clear_path: "/api/v1/app/chats/8/messages",
      app_branch_path: "/api/v1/app/chats/8/branch",
      app_enqueue_message_path: "/api/v1/app/chats/8/queued_messages",
      app_scheduled_messages_path: "/api/v1/app/chats/8/scheduled_messages",
      app_stop_path: "/api/v1/app/chats/8/stop",
      app_create_coding_handoff_path: "/api/v1/app/chats/8/coding_handoff",
      app_cancel_coding_checkout_path: "/api/v1/app/chats/8/coding_checkout",
      app_bookmarks_path: "/api/v1/app/chats/8/bookmarks",
      app_bookmarks_index_path: "/api/v1/app/chats/8/bookmarks",
      app_whiteboard_path: "/api/v1/app/chats/8/whiteboard",
      app_scratchpad_reorder_path: "/api/v1/app/chats/8/scratchpad_items/reorder"
    },
    ...rootOverrides
  }
}

describe("attached coding Job strip", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("renders the attached Job as a copyable slug without state or checkout branch clutter", async () => {
    const clipboard = mockClipboardWrite()
    mockChatRouteFetch(
      chatPayload(
        { chat: { mode: "coding" } },
        {
          coding_mode_enabled: true,
          attached_coding_job: attachedCodingJob()
        }
      )
    )
    renderRoute()

    const strip = await screen.findByTestId("attached-coding-job-strip")

    expect(within(strip).getByText("Attached Job")).toBeInTheDocument()
    fireEvent.click(within(strip).getByRole("button", { name: "Copy JOB-42 to clipboard" }))
    await waitFor(() => expect(clipboard).toHaveBeenCalledWith("JOB-42"))
    expect(within(strip).getByText("Repair aqueduct flow")).toBeInTheDocument()
    expect(within(strip).queryByText("coding")).not.toBeInTheDocument()
    expect(within(strip).queryByText("syrus/job-42")).not.toBeInTheDocument()
    expect(within(strip).getByRole("button", { name: "Submit" })).toBeEnabled()
    expect(within(strip).getByRole("button", { name: "Detach" })).toBeEnabled()
  })

  it("disables Submit and shows dirty checkout state while uncommitted work exists", async () => {
    mockChatRouteFetch(
      chatPayload(
        { chat: { mode: "coding" } },
        {
          coding_mode_enabled: true,
          attached_coding_job: attachedCodingJob({
            checkout_uncommitted: true,
            can_submit: false
          })
        }
      )
    )
    renderRoute()

    const strip = await screen.findByTestId("attached-coding-job-strip")

    expect(within(strip).getByText("uncommitted changes")).toBeInTheDocument()
    expect(within(strip).getByRole("button", { name: "Submit" })).toBeDisabled()
    expect(within(strip).getByRole("button", { name: "Detach" })).toBeEnabled()
  })

  it("creates a confirmed-semantics handoff pending action through the status action", async () => {
    const updatedPayload = chatPayload(
      { chat: { mode: "coding" } },
      {
        coding_mode_enabled: true,
        attached_coding_job: attachedCodingJob(),
        pending_actions: [
          {
            id: 77,
            label: "Hand off JOB-42",
            detail: null,
            state: "pending",
            action: "complete_implement_step",
            action_type: null,
            app_confirm_path: "/api/v1/app/chats/8/pending_actions/77/confirm",
            app_reject_path: "/api/v1/app/chats/8/pending_actions/77/reject",
            app_cancel_path: "/api/v1/app/chats/8/pending_actions/77"
          }
        ]
      }
    )
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") return Promise.resolve(new Response(null, { status: 204 }))
      if (path === "/api/v1/app/chats/8/coding_handoff" && init?.method === "POST") return Promise.resolve(jsonResponse(updatedPayload))
      return Promise.resolve(
        jsonResponse(
          chatPayload(
            { chat: { mode: "coding" } },
            {
              coding_mode_enabled: true,
              attached_coding_job: attachedCodingJob()
            }
          )
        )
      )
    })

    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Submit" }))

    await waitFor(() => {
      expect(
        fetchMock.mock.calls.some((call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/coding_handoff" && (call[1] as RequestInit)?.method === "POST")
      ).toBe(true)
    })
    await screen.findByText("Implementation handoff is pending confirmation.")
  })

  it("updates when the attached Job payload is cleared live", async () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    mockChatRouteFetch(
      chatPayload(
        { chat: { mode: "coding" } },
        {
          coding_mode_enabled: true,
          attached_coding_job: attachedCodingJob({ state: "coding", checkout_uncommitted: false })
        }
      )
    )

    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={["/app-shell/chats/8"]}>
          <Routes>
            <Route element={<ChatRoute />} path="/app-shell/chats/:id" />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    )

    const strip = await screen.findByTestId("attached-coding-job-strip")
    expect(within(strip).getByRole("button", { name: "Copy JOB-42 to clipboard" })).toBeInTheDocument()

    act(() => {
      queryClient.setQueryData(
        chatQueryKey("8", ""),
        chatPayload(
          { chat: { mode: "coding" } },
          {
            coding_mode_enabled: true,
            attached_coding_job: null
          }
        )
      )
    })

    await waitFor(() => {
      expect(screen.queryByTestId("attached-coding-job-strip")).not.toBeInTheDocument()
    })
  })

  it("removes the attached Job strip and stale handoff action after detach returns a cleaned chat payload", async () => {
    const staleHandoffAction = {
      id: 77,
      label: "Hand off JOB-42",
      detail: null,
      state: "pending",
      action: "complete_implement_step",
      action_type: null,
      app_confirm_path: "/api/v1/app/chats/8/pending_actions/77/confirm",
      app_reject_path: "/api/v1/app/chats/8/pending_actions/77/reject",
      app_cancel_path: "/api/v1/app/chats/8/pending_actions/77"
    }
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") return Promise.resolve(new Response(null, { status: 204 }))
      if (path === "/api/v1/app/chats/8/coding_checkout" && init?.method === "DELETE") {
        return Promise.resolve(
          jsonResponse(
            chatPayload(
              { chat: { mode: "coding" } },
              {
                coding_mode_enabled: true,
                attached_coding_job: null,
                pending_actions: []
              }
            )
          )
        )
      }
      return Promise.resolve(
        jsonResponse(
          chatPayload(
            { chat: { mode: "coding" } },
            {
              coding_mode_enabled: true,
              attached_coding_job: attachedCodingJob(),
              pending_actions: [staleHandoffAction]
            }
          )
        )
      )
    })

    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Detach" }))

    await waitFor(() => {
      expect(screen.queryByTestId("attached-coding-job-strip")).not.toBeInTheDocument()
    })
    expect(screen.queryByText("Hand off JOB-42")).not.toBeInTheDocument()
    expect(
      fetchMock.mock.calls.some((call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/coding_checkout" && (call[1] as RequestInit)?.method === "DELETE")
    ).toBe(true)
  })
})

describe("active goal strip", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("renders the active goal status, prompt, completion condition, and policy", async () => {
    mockChatRouteFetch(chatPayload({}, { active_goal: chatGoal() }))
    renderRoute()

    const strip = await screen.findByTestId("active-goal-strip")
    const goalText = within(strip).getByTestId("active-goal-text")
    const expandButton = within(strip).getByRole("button", { name: "Expand goal" })

    expect(within(strip).getByText("Active")).toBeInTheDocument()
    expect(within(strip).getByText("Keep filing aqueduct cleanup work")).toBeInTheDocument()
    expect(within(strip).getByText("Done when: All risky segments have Jobs")).toBeInTheDocument()
    expect(within(strip).getByText("Draft proposals only")).toBeInTheDocument()
    expect(goalText).toHaveClass("line-clamp-1", "overflow-hidden")
    expect(expandButton).toHaveAttribute("aria-expanded", "false")
  })

  it("expands the goal text without taking more than a quarter of the viewport", async () => {
    mockChatRouteFetch(
      chatPayload(
        {},
        {
          active_goal: chatGoal({
            prompt: "Keep filing aqueduct cleanup work across every remaining frontend surface that still has direct color classes.",
            completion_condition: "All risky segments have Jobs and the audit is scrollable on mobile."
          })
        }
      )
    )
    renderRoute()

    const strip = await screen.findByTestId("active-goal-strip")
    const goalText = within(strip).getByTestId("active-goal-text")
    const expandButton = within(strip).getByRole("button", { name: "Expand goal" })

    fireEvent.click(expandButton)

    expect(within(strip).getByRole("button", { name: "Collapse goal" })).toHaveAttribute("aria-expanded", "true")
    expect(goalText).toHaveClass("max-h-[25vh]", "overflow-y-auto")
    expect(goalText).not.toHaveClass("line-clamp-1")
  })

  it("pauses, resumes, and stops from visible controls", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") return Promise.resolve(new Response(null, { status: 204 }))
      if (path === "/api/v1/app/chats/8/goal/pause" && init?.method === "POST")
        return Promise.resolve(jsonResponse(chatPayload({}, { active_goal: chatGoal({ status: "paused" }), message: "Goal paused." })))
      if (path === "/api/v1/app/chats/8/goal/resume" && init?.method === "POST")
        return Promise.resolve(jsonResponse(chatPayload({}, { active_goal: chatGoal({ status: "active" }), message: "Goal resumed." })))
      if (path === "/api/v1/app/chats/8/goal/stop" && init?.method === "POST")
        return Promise.resolve(
          jsonResponse(chatPayload({}, { active_goal: chatGoal({ status: "cancelled", terminal_reason: "operator_stopped" }), message: "Goal stopped." }))
        )
      return Promise.resolve(jsonResponse(chatPayload({}, { active_goal: chatGoal() })))
    })

    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Pause goal" }))
    await screen.findByRole("button", { name: "Resume goal" })
    fireEvent.click(screen.getByRole("button", { name: "Resume goal" }))
    await screen.findByRole("button", { name: "Pause goal" })
    fireEvent.click(screen.getByRole("button", { name: "Stop goal" }))

    await waitFor(() => {
      expect(fetchMock.mock.calls.some((call) => String(call[0]) === "/api/v1/app/chats/8/goal/pause" && (call[1] as RequestInit)?.method === "POST")).toBe(
        true
      )
      expect(fetchMock.mock.calls.some((call) => String(call[0]) === "/api/v1/app/chats/8/goal/resume" && (call[1] as RequestInit)?.method === "POST")).toBe(
        true
      )
      expect(fetchMock.mock.calls.some((call) => String(call[0]) === "/api/v1/app/chats/8/goal/stop" && (call[1] as RequestInit)?.method === "POST")).toBe(true)
    })
    expect(await screen.findByText("Stopped")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Edit goal" })).toBeDisabled()
  })

  it("updates prompt, completion condition, and planning automation from the edit modal", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") return Promise.resolve(new Response(null, { status: 204 }))
      if (path === "/api/v1/app/chats/8/goal" && init?.method === "PATCH")
        return Promise.resolve(
          jsonResponse(
            chatPayload(
              {},
              {
                active_goal: chatGoal({ prompt: "New objective", completion_condition: "No gaps remain", approval_policy: "auto", auto_file_proposals: true }),
                message: "Goal updated."
              }
            )
          )
        )
      return Promise.resolve(jsonResponse(chatPayload({}, { active_goal: chatGoal() })))
    })

    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Edit goal" }))
    fireEvent.change(screen.getByLabelText("Goal prompt"), { target: { value: "New objective" } })
    fireEvent.change(screen.getByLabelText("Completion condition"), { target: { value: "No gaps remain" } })
    fireEvent.click(screen.getByLabelText("Continue automatically when the policy below allows it."))
    fireEvent.click(screen.getByLabelText("Auto-file proposed Jobs and Epics when allowed."))
    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    await waitFor(() => {
      const goalPatch = fetchMock.mock.calls.find((call) => String(call[0]) === "/api/v1/app/chats/8/goal" && (call[1] as RequestInit)?.method === "PATCH")
      expect(goalPatch).toBeTruthy()
      expect(JSON.parse((goalPatch?.[1] as RequestInit).body as string)).toMatchObject({
        goal: {
          prompt: "New objective",
          completion_condition: "No gaps remain",
          approval_policy: "auto",
          auto_file_proposals: true,
          auto_submit_jobs: false
        }
      })
    })
  })

  it("labels coding mode handoff automation explicitly in the edit modal", async () => {
    mockChatRouteFetch(chatPayload({ chat: { mode: "coding" } }, { active_goal: chatGoal({ mode_snapshot: { mode: "coding" }, auto_submit_jobs: false }) }))
    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Edit goal" }))

    expect(screen.getByText("Coding automation")).toBeInTheDocument()
    expect(screen.getByLabelText("Draft generated Jobs and handoffs for review.")).toBeChecked()
    expect(screen.getByLabelText("Auto-submit generated Jobs and handoffs when allowed.")).toBeInTheDocument()
  })

  it("disables visible controls and modal fields while the agent is active", async () => {
    mockChatRouteFetch(chatPayload({}, { active_goal: chatGoal(), agent_busy: true }))
    renderRoute()

    expect(await screen.findByRole("button", { name: "Pause goal" })).toBeDisabled()
    expect(screen.getByRole("button", { name: "Stop goal" })).toBeDisabled()
    fireEvent.click(screen.getByRole("button", { name: "Edit goal" }))

    expect(screen.queryByRole("dialog", { name: "Edit goal" })).not.toBeInTheDocument()
  })

  it("shows goal provenance on proposal cards with materialized Job chips", async () => {
    mockChatRouteFetch(
      chatPayload({
        messages: [
          messageWithProposal(
            10,
            proposal({
              state: "confirmed",
              state_label: "Confirmed",
              proposed: false,
              resolved: true,
              goal_provenance: {
                chat_goal_id: 55,
                prompt_snapshot: { prompt: "Trace proposal work" }
              },
              materialized_label: "JOB-123",
              materialized_path: "/jobs/123",
              materialized: { kind: "job", job_id: 123, job_title: "Survey aqueduct route", job_state: "open" }
            })
          )
        ]
      })
    )
    renderRoute()

    expect(await screen.findByText("Goal #55")).toBeInTheDocument()
    expect(screen.getByText("JOB-123")).toBeInTheDocument()
  })
})

describe("chat mode selector in toolbar", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("does not render the mode selector when only planning mode is available", async () => {
    mockChatRouteFetch(chatPayload())
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.queryByRole("button", { name: "Change mode" })).not.toBeInTheDocument()
  })

  it("renders the mode selector when coding mode is available", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      return Promise.resolve(jsonResponse({ ...chatPayload(), coding_mode_enabled: true }))
    })
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.getByRole("button", { name: "Change mode" })).toBeInTheDocument()
  })

  it("renders the mode selector when local mode is available", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      return Promise.resolve(jsonResponse({ ...chatPayload(), local_mode_enabled: true }))
    })
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.getByRole("button", { name: "Change mode" })).toBeInTheDocument()
  })

  it("shows Planning label in the selector when no mode is set", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      return Promise.resolve(jsonResponse({ ...chatPayload(), coding_mode_enabled: true }))
    })
    renderRoute()

    const button = await screen.findByRole("button", { name: "Change mode" })
    expect(button).toHaveTextContent("Planning")
  })

  it("shows the current mode label when a non-default mode is set", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      return Promise.resolve(jsonResponse({ ...chatPayload({ chat: { mode: "coding" } }), coding_mode_enabled: true }))
    })
    renderRoute()

    const button = await screen.findByRole("button", { name: "Change mode" })
    expect(button).toHaveTextContent("Coding")
  })

  it("opens a listbox with available mode options on click", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      return Promise.resolve(jsonResponse({ ...chatPayload(), coding_mode_enabled: true }))
    })
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Change mode" }))

    const listbox = screen.getByRole("listbox")
    expect(within(listbox).getByRole("option", { name: "Planning" })).toBeInTheDocument()
    expect(within(listbox).getByRole("option", { name: "Coding" })).toBeInTheDocument()
  })

  it("calls PATCH /api/v1/app/chats/8 with the selected mode and closes the dropdown", async () => {
    const updatedPayload = { ...chatPayload({ chat: { mode: "coding" } }), coding_mode_enabled: true }
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(jsonResponse(updatedPayload))
      }
      return Promise.resolve(jsonResponse({ ...chatPayload(), coding_mode_enabled: true }))
    })

    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Change mode" }))
    fireEvent.click(within(screen.getByRole("listbox")).getByRole("option", { name: "Coding" }))

    await waitFor(() => {
      expect(chatUpdates(fetchMock.mock.calls, "mode")).toMatchObject([{ mode: "coding" }])
    })

    expect(screen.queryByRole("listbox")).not.toBeInTheDocument()
  })
})

describe("chat provider selector in toolbar", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  function providerOptions() {
    return [
      { value: "claude", label: "Claude", configured: true, effective_provider: "claude", effective_label: "Claude" },
      { value: "codex", label: "Codex", configured: true, effective_provider: "codex", effective_label: "Codex" }
    ]
  }

  function landingPayload(chatOverrides: Record<string, unknown> = {}) {
    const base = chatPayload({
      messages: [],
      chat: { chat_provider: "claude", chat_provider_options: providerOptions(), ...chatOverrides }
    })
    return { ...base, paths: { ...base.paths, app_switch_provider_path: "/api/v1/app/chats/8/switch_provider" } }
  }

  it("does not render the provider selector when only one chat provider is configured", async () => {
    mockChatRouteFetch(
      landingPayload({
        chat_provider_options: [
          { value: "claude", label: "Claude", configured: true, effective_provider: "claude", effective_label: "Claude" },
          { value: "codex", label: "Codex", configured: false, effective_provider: "codex", effective_label: "Codex" }
        ]
      })
    )
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.queryByRole("button", { name: "Change provider" })).not.toBeInTheDocument()
  })

  it("does not render the provider selector once the chat has messages", async () => {
    const base = chatPayload({ chat: { chat_provider: "claude", chat_provider_options: providerOptions() } })
    const payload = { ...base, paths: { ...base.paths, app_switch_provider_path: "/api/v1/app/chats/8/switch_provider" } }
    mockChatRouteFetch(payload)
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.queryByRole("button", { name: "Change provider" })).not.toBeInTheDocument()
  })

  it("renders the provider selector on an unstarted chat, showing the current provider's label", async () => {
    mockChatRouteFetch(landingPayload())
    renderRoute()

    const button = await screen.findByRole("button", { name: "Change provider" })
    expect(button).toHaveTextContent("Claude")
    expect(button.className).toContain("!border-transparent")
    expect(button.className).toContain("!bg-transparent")
    expect(button.className).toContain("hover:!border-border")
    expect(button.className).toContain("focus-visible:!border-brand")
    expect(button.className).toContain("data-[open=true]:!border-border")
    expect(button).toHaveAttribute("data-open", "false")
  })

  it("opens a listbox with only the configured provider options on click", async () => {
    mockChatRouteFetch(landingPayload())
    renderRoute()

    const button = await screen.findByRole("button", { name: "Change provider" })
    fireEvent.click(button)

    const listbox = screen.getByRole("listbox")
    expect(button).toHaveAttribute("data-open", "true")
    expect(listbox).toHaveClass("border-gray-200")
    expect(within(listbox).getByRole("option", { name: "Claude" })).toBeInTheDocument()
    expect(within(listbox).getByRole("option", { name: "Codex" })).toBeInTheDocument()
  })

  it("selects a provider locally and closes the dropdown without calling the async switch endpoint", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      return Promise.resolve(jsonResponse(landingPayload()))
    })

    renderRoute()

    const button = await screen.findByRole("button", { name: "Change provider" })
    fireEvent.click(button)
    fireEvent.click(within(screen.getByRole("listbox")).getByRole("option", { name: "Codex" }))

    await waitFor(() => expect(button).toHaveTextContent("Codex"))
    expect(screen.queryByRole("listbox")).not.toBeInTheDocument()
    expect(fetchMock).not.toHaveBeenCalledWith("/api/v1/app/chats/8/switch_provider", expect.objectContaining({ method: "POST" }))
  })

  it("includes the locally selected provider when immediately sending the first message", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/message" && (init as RequestInit)?.method === "POST") {
        return Promise.resolve(
          jsonResponse(
            chatPayload({
              chat: { chat_provider: "codex", effective_chat_provider: "codex" },
              messages: [
                { type: "message", id: 10, role: "user", tool_name: null, content: { text: "Start with Codex" }, text: "Start with Codex", bookmarkable: true }
              ]
            })
          )
        )
      }
      return Promise.resolve(jsonResponse(landingPayload()))
    })

    renderRoute()

    const providerButton = await screen.findByRole("button", { name: "Change provider" })
    fireEvent.click(providerButton)
    fireEvent.click(within(screen.getByRole("listbox")).getByRole("option", { name: "Codex" }))

    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.change(textarea, { target: { value: "Start with Codex" } })
    fireEvent.click(screen.getByRole("button", { name: "Send message" }))

    await waitFor(() => {
      const messageCalls = fetchMock.mock.calls.filter(
        (call: unknown[]) => String(call[0]) === "/api/v1/app/chats/8/message" && (call[1] as RequestInit)?.method === "POST"
      )
      expect(messageCalls).toHaveLength(1)
      expect(JSON.parse((messageCalls[0][1] as RequestInit).body as string)).toMatchObject({
        chat_provider: "codex",
        chat_message: { text: "Start with Codex" }
      })
    })
    expect(fetchMock).not.toHaveBeenCalledWith("/api/v1/app/chats/8/switch_provider", expect.objectContaining({ method: "POST" }))
  })
})

describe("new chat repository selector in composer", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockMobileViewport()
  })

  const repositories = [
    { id: 3, slug: "acme/widgets", repository_path: "/repositories/3" },
    { id: 4, slug: "acme/api", repository_path: "/repositories/4" }
  ]

  function landingPayload(repository: { id: number; slug: string; repository_path?: string } | null = repositories[0]) {
    return chatPayload({
      messages: [],
      chat: {
        repository,
        chat_provider: "claude",
        chat_provider_options: [{ value: "claude", label: "Claude", configured: true, effective_provider: "claude", effective_label: "Claude" }]
      }
    })
  }

  it("renders on the blank composer and can clear the attached repository with the x button", async () => {
    const clearedPayload = landingPayload(null)
    let currentPayload = landingPayload()
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") return Promise.resolve(new Response(null, { status: 204 }))
      if (path === "/api/v1/app/chats/new") return Promise.resolve(jsonResponse({ default_repository_id: 3, repositories }))
      if (path === "/api/v1/app/chats/8" && (init as RequestInit)?.method === "PATCH") {
        currentPayload = clearedPayload
        return Promise.resolve(jsonResponse(clearedPayload))
      }
      return Promise.resolve(jsonResponse(currentPayload))
    })

    renderRoute()

    const selector = await screen.findByRole("button", { name: "Repository for new chat" })
    expect(selector).toHaveTextContent("acme/widgets")
    const textarea = await screen.findByPlaceholderText("Ask about this repository...")
    expect(Boolean(selector.compareDocumentPosition(textarea) & Node.DOCUMENT_POSITION_FOLLOWING)).toBe(true)

    fireEvent.click(screen.getByRole("button", { name: "Remove repository from new chat" }))

    await waitFor(() => {
      expect(chatUpdates(fetchMock.mock.calls, "repository_id")).toMatchObject([{ repository_id: "" }])
    })
    expect(await screen.findByRole("button", { name: "Repository for new chat" })).toHaveTextContent("No repository")
  })

  it("offers all accessible repositories plus no repository on the blank composer", async () => {
    const switchedPayload = landingPayload(repositories[1])
    let currentPayload = landingPayload()
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") return Promise.resolve(new Response(null, { status: 204 }))
      if (path === "/api/v1/app/chats/new") return Promise.resolve(jsonResponse({ default_repository_id: 3, repositories }))
      if (path === "/api/v1/app/chats/8" && (init as RequestInit)?.method === "PATCH") {
        currentPayload = switchedPayload
        return Promise.resolve(jsonResponse(switchedPayload))
      }
      return Promise.resolve(jsonResponse(currentPayload))
    })

    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Repository for new chat" }))

    const listbox = screen.getByRole("listbox")
    expect(within(listbox).getByRole("option", { name: "No repository" })).toBeInTheDocument()
    expect(within(listbox).getByRole("option", { name: "acme/widgets" })).toBeInTheDocument()
    fireEvent.click(within(listbox).getByRole("option", { name: "acme/api" }))

    await waitFor(() => {
      expect(chatUpdates(fetchMock.mock.calls, "repository_id")).toMatchObject([{ repository_id: "4" }])
    })
    expect(await screen.findByRole("button", { name: "Repository for new chat" })).toHaveTextContent("acme/api")
  })

  it("does not render once the chat has messages", async () => {
    mockChatRouteFetch(chatPayload())
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.queryByRole("button", { name: "Repository for new chat" })).not.toBeInTheDocument()
  })
})

describe("LocalDaemonBanner", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  function mockLocalChatFetch(options: { daemonSessionStatus?: number; daemonSessionBody?: unknown } = {}) {
    let createCalls = 0
    const spy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/local_daemon_session" && init?.method === "POST") {
        createCalls += 1
        return Promise.resolve(
          jsonResponse(
            options.daemonSessionBody ?? {
              daemon_session: {
                id: 1,
                chat_session_id: 8,
                connected: false,
                daemon_repo: null,
                daemon_branch: null,
                last_heartbeat_at: null,
                auth_token: "secret-token"
              }
            },
            options.daemonSessionStatus ?? 201
          )
        )
      }
      return Promise.resolve(jsonResponse({ ...chatPayload({ chat: { mode: "local" } }), local_mode_enabled: true }))
    })
    return { spy, createCalls: () => createCalls }
  }

  it("creates a pairing session and renders the interpolated command", async () => {
    mockLocalChatFetch()
    renderRoute()

    await screen.findByText("syrus local --chat 8 --token secret-token")
  })

  it("hides the pairing command on mobile and directs the user to connect from their computer", async () => {
    mockMobileViewport()
    const { createCalls } = mockLocalChatFetch()
    renderRoute()

    await screen.findByText("Open this chat on your computer and connect the daemon from your repository.")
    expect(screen.queryByText(/syrus local/)).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Copy command" })).not.toBeInTheDocument()
    expect(createCalls()).toBe(0)
  })

  it("only requests a pairing session once", async () => {
    const { createCalls } = mockLocalChatFetch()
    renderRoute()

    await screen.findByText("syrus local --chat 8 --token secret-token")
    expect(createCalls()).toBe(1)
  })

  it("shows an error message when the pairing session request fails", async () => {
    mockLocalChatFetch({
      daemonSessionStatus: 404,
      daemonSessionBody: { error: { code: "not_found", message: "Local Mode is not enabled." } }
    })
    renderRoute()

    await screen.findByText("Could not prepare a pairing command. Try reloading the page.")
  })

  it("shows a fresh pairing command when the daemon is disconnected", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/local_daemon_session" && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse(
            {
              daemon_session: {
                id: 1,
                chat_session_id: 8,
                connected: false,
                daemon_repo: null,
                daemon_branch: null,
                last_heartbeat_at: null,
                auth_token: "reconnect-token"
              }
            },
            201
          )
        )
      }
      return Promise.resolve(
        jsonResponse({
          ...chatPayload({ chat: { mode: "local", local_daemon_state: "disconnected" } }),
          local_mode_enabled: true
        })
      )
    })
    renderRoute()

    await screen.findByText("Local daemon disconnected — waiting to reconnect.")
    expect(await screen.findByText("syrus local --chat 8 --token reconnect-token")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Copy command" })).toBeInTheDocument()
  })

  it("hides the reconnect command on mobile and directs the user to reconnect from their computer", async () => {
    mockMobileViewport()
    let createCalls = 0
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8/local_daemon_session" && init?.method === "POST") {
        createCalls += 1
        return Promise.resolve(
          jsonResponse(
            {
              daemon_session: {
                id: 1,
                chat_session_id: 8,
                connected: false,
                daemon_repo: null,
                daemon_branch: null,
                last_heartbeat_at: null,
                auth_token: "reconnect-token"
              }
            },
            201
          )
        )
      }
      return Promise.resolve(
        jsonResponse({
          ...chatPayload({ chat: { mode: "local", local_daemon_state: "disconnected" } }),
          local_mode_enabled: true
        })
      )
    })
    renderRoute()

    await screen.findByText("Local daemon disconnected — waiting to reconnect.")
    expect(screen.getByText("Open this chat on your computer and reconnect the daemon from your repository.")).toBeInTheDocument()
    expect(screen.queryByText(/syrus local/)).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Copy command" })).not.toBeInTheDocument()
    expect(createCalls).toBe(0)
  })

  it("does not render a banner once the daemon is connected", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      return Promise.resolve(
        jsonResponse({
          ...chatPayload({ chat: { mode: "local", local_daemon_state: "connected" } }),
          local_mode_enabled: true
        })
      )
    })
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.queryByText(/syrus local/)).not.toBeInTheDocument()
  })
})

describe("chat model selector in toolbar", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("does not render the model selector when available_chat_models is absent", async () => {
    mockChatRouteFetch(chatPayload())
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.queryByRole("button", { name: "Chat model" })).not.toBeInTheDocument()
  })

  it("does not render the model selector when available_chat_models is empty", async () => {
    mockChatRouteFetch(chatPayload({ chat: { available_chat_models: [] } }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.queryByRole("button", { name: "Chat model" })).not.toBeInTheDocument()
  })

  it("renders the model selector when available_chat_models is non-empty", async () => {
    mockChatRouteFetch(chatPayload({ chat: { available_chat_models: [{ value: "claude-opus-4-7", label: "Opus 4.7" }] } }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.getByRole("button", { name: "Chat model" })).toBeInTheDocument()
  })

  it("shows Default label when no model is selected", async () => {
    mockChatRouteFetch(chatPayload({ chat: { available_chat_models: [{ value: "claude-opus-4-7", label: "Opus 4.7" }], chat_model: null } }))
    renderRoute()

    const button = await screen.findByRole("button", { name: "Chat model" })
    expect(button).toHaveTextContent("Default")
  })

  it("shows the current model label when a model is selected", async () => {
    mockChatRouteFetch(chatPayload({ chat: { available_chat_models: [{ value: "claude-opus-4-7", label: "Opus 4.7" }], chat_model: "claude-opus-4-7" } }))
    renderRoute()

    const button = await screen.findByRole("button", { name: "Chat model" })
    expect(button).toHaveTextContent("Opus 4.7")
  })

  it("opens a listbox with model options on click", async () => {
    mockChatRouteFetch(chatPayload({ chat: { available_chat_models: [{ value: "claude-opus-4-7", label: "Opus 4.7" }] } }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Chat model" }))

    const listbox = screen.getByRole("listbox")
    expect(within(listbox).getByRole("option", { name: "Default" })).toBeInTheDocument()
    expect(within(listbox).getByRole("option", { name: "Opus 4.7" })).toBeInTheDocument()
  })

  it("calls PATCH with the selected model and closes the dropdown", async () => {
    const models = [{ value: "claude-opus-4-7", label: "Opus 4.7" }]
    const updatedPayload = chatPayload({ chat: { available_chat_models: models, chat_model: "claude-opus-4-7" } })
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(jsonResponse(updatedPayload))
      }
      return Promise.resolve(jsonResponse(chatPayload({ chat: { available_chat_models: models } })))
    })

    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Chat model" }))
    fireEvent.click(within(screen.getByRole("listbox")).getByRole("option", { name: "Opus 4.7" }))

    await waitFor(() => {
      expect(chatUpdates(fetchMock.mock.calls, "chat_model")).toMatchObject([{ chat_model: "claude-opus-4-7" }])
    })

    expect(screen.queryByRole("listbox")).not.toBeInTheDocument()
  })

  it("closes the dropdown on outside click", async () => {
    mockChatRouteFetch(chatPayload({ chat: { available_chat_models: [{ value: "claude-opus-4-7", label: "Opus 4.7" }] } }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Chat model" }))
    expect(screen.getByRole("listbox")).toBeInTheDocument()

    fireEvent.pointerDown(document.body)
    expect(screen.queryByRole("listbox")).not.toBeInTheDocument()
  })
})

describe("chat effort selector in toolbar", () => {
  beforeEach(() => {
    window.localStorage.clear()
    mockDesktopViewport()
  })

  it("does not render the effort selector when the provider is not claude", async () => {
    mockChatRouteFetch(chatPayload({ chat: { effective_chat_provider: "codex" } }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.queryByRole("button", { name: "Effort" })).not.toBeInTheDocument()
  })

  it("renders the effort selector when the provider is claude", async () => {
    mockChatRouteFetch(chatPayload({ chat: { effective_chat_provider: "claude" } }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    expect(screen.getByRole("button", { name: "Effort" })).toBeInTheDocument()
  })

  it("shows None label when no effort is set", async () => {
    mockChatRouteFetch(chatPayload({ chat: { effective_chat_provider: "claude", chat_effort: null } }))
    renderRoute()

    const button = await screen.findByRole("button", { name: "Effort" })
    expect(button).toHaveTextContent("None")
  })

  it("shows the current effort label when an effort is selected", async () => {
    mockChatRouteFetch(chatPayload({ chat: { effective_chat_provider: "claude", chat_effort: "high" } }))
    renderRoute()

    const button = await screen.findByRole("button", { name: "Effort" })
    expect(button).toHaveTextContent("High")
  })

  it("opens a listbox with effort options on click", async () => {
    mockChatRouteFetch(chatPayload({ chat: { effective_chat_provider: "claude" } }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Effort" }))

    const listbox = screen.getByRole("listbox")
    expect(within(listbox).getByRole("option", { name: "None" })).toBeInTheDocument()
    expect(within(listbox).getByRole("option", { name: "Medium" })).toBeInTheDocument()
    expect(within(listbox).getByRole("option", { name: "High" })).toBeInTheDocument()
  })

  it("calls PATCH with the selected effort and closes the dropdown", async () => {
    const updatedPayload = chatPayload({ chat: { effective_chat_provider: "claude", chat_effort: "medium" } })
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/8/mark_read" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(new Response(null, { status: 204 }))
      }
      if (path === "/api/v1/app/chats/8" && (init as RequestInit)?.method === "PATCH") {
        return Promise.resolve(jsonResponse(updatedPayload))
      }
      return Promise.resolve(jsonResponse(chatPayload({ chat: { effective_chat_provider: "claude" } })))
    })

    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Effort" }))
    fireEvent.click(within(screen.getByRole("listbox")).getByRole("option", { name: "Medium" }))

    await waitFor(() => {
      expect(chatUpdates(fetchMock.mock.calls, "chat_effort")).toMatchObject([{ chat_effort: "medium" }])
    })

    expect(screen.queryByRole("listbox")).not.toBeInTheDocument()
  })

  it("closes the dropdown on outside click", async () => {
    mockChatRouteFetch(chatPayload({ chat: { effective_chat_provider: "claude" } }))
    renderRoute()

    await screen.findByPlaceholderText("Ask about this repository...")
    fireEvent.click(screen.getByRole("button", { name: "Effort" }))
    expect(screen.getByRole("listbox")).toBeInTheDocument()

    fireEvent.pointerDown(document.body)
    expect(screen.queryByRole("listbox")).not.toBeInTheDocument()
  })

  it("keeps the effort selector in the same wrapping toolbar row as the mode and model selectors", async () => {
    mockChatRouteFetch(
      chatPayload(
        { chat: { effective_chat_provider: "claude", available_chat_models: [{ value: "claude-opus-4-7", label: "Opus 4.7" }] } },
        { coding_mode_enabled: true }
      )
    )
    renderRoute()

    const modeButton = await screen.findByRole("button", { name: "Change mode" })
    const modelButton = screen.getByRole("button", { name: "Chat model" })
    const effortButton = screen.getByRole("button", { name: "Effort" })

    // Regression guard: the effort selector used to live outside the toolbar's
    // wrapping flex row as a `justify-between` sibling, so once the row wrapped
    // to a second line on narrow viewports it centered against the row's full
    // (multi-line) height and floated away from the control it belonged next to.
    // All toolbar controls must share the same wrapping row so they wrap together.
    const modeRow = modeButton.closest('[class*="flex-wrap"]')
    const modelRow = modelButton.closest('[class*="flex-wrap"]')
    const effortRow = effortButton.closest('[class*="flex-wrap"]')

    expect(modeRow).not.toBeNull()
    expect(modelRow).toBe(modeRow)
    expect(effortRow).toBe(modeRow)
  })
})

describe("renderChatMessages tool_result content key", () => {
  it("keeps proposals in the message stream without injecting pending actions", async () => {
    const proposal = {
      id: 88,
      kind: "job",
      kind_label: "Job",
      state: "proposed",
      state_label: "Proposed",
      title: "Fix transcript cards",
      slug: "job-fix-transcript-cards",
      body: "Keep cards next to their producing calls.",
      proposed: true,
      resolved: false,
      epic_bundle: false,
      scoped_repository_slug: "tkadauke/syrus",
      dependency_slugs: [],
      depends_on_job_ids: [],
      depends_on_epic_ids: [],
      dependencies: [],
      has_dependencies: false,
      target_epic_id: null,
      target_epic_label: null,
      app_update_path: "/api/v1/app/chats/122/proposals/88",
      app_confirm_path: "/api/v1/app/chats/122/proposals/88/confirm",
      app_reject_path: "/api/v1/app/chats/122/proposals/88/reject",
      materialized_label: null,
      materialized_path: null,
      materialized: null,
      materialized_epic_state: null,
      materialized_epic_state_path: null,
      media_ids: []
    }

    const messages = [
      {
        type: "message" as const,
        id: 1,
        role: "user" as const,
        content: { text: "Please prepare these actions." },
        text: "Please prepare these actions.",
        bookmarkable: true
      },
      {
        type: "message" as const,
        id: 2,
        role: "assistant" as const,
        content: [{ type: "text", text: "I will draft the job first." }],
        text: "I will draft the job first.",
        bookmarkable: true
      },
      {
        type: "message" as const,
        id: 3,
        role: "tool_use" as const,
        tool_name: "syrus-chat-sidecar.propose_job",
        content: { type: "tool_use", id: "toolu_propose", name: "propose_job", input: { title: "Fix transcript cards" } },
        text: "",
        bookmarkable: false
      },
      {
        type: "message" as const,
        id: 4,
        role: "assistant" as const,
        content: [{ type: "text", text: "Job proposal proposed." }],
        text: "Job proposal proposed.",
        bookmarkable: true,
        proposal
      },
      {
        type: "message" as const,
        id: 5,
        role: "assistant" as const,
        content: [{ type: "text", text: "Now I will request the rebase." }],
        text: "Now I will request the rebase.",
        bookmarkable: true
      },
      {
        type: "message" as const,
        id: 6,
        role: "tool_use" as const,
        tool_name: "syrus-chat-sidecar.rebase_job",
        content: { type: "tool_use", id: "toolu_rebase", name: "rebase_job", input: { job_id: 2325 } },
        text: "",
        bookmarkable: false
      },
      {
        type: "message" as const,
        id: 7,
        role: "tool_result" as const,
        tool_name: "syrus-chat-sidecar.rebase_job",
        content: {
          type: "tool_result",
          tool_use_id: "toolu_rebase",
          content: '{"pending_action_id":114,"message":"Job rebase requires operator confirmation."}',
          is_error: false
        },
        text: "",
        bookmarkable: false
      }
    ]
    const pendingActions = [
      {
        id: 114,
        label: "Rebase JOB-825",
        detail: null,
        state: "pending" as const,
        action: "rebase_job",
        action_type: null,
        chat_message_id: 6,
        app_confirm_path: "/api/v1/app/chats/122/pending_actions/114/confirm",
        app_reject_path: "/api/v1/app/chats/122/pending_actions/114/reject",
        app_cancel_path: "/api/v1/app/chats/122/pending_actions/114"
      }
    ]

    const stream = renderChatMessages(messages)
    const proposalIndex = stream.findIndex((item) => item.type === "message" && item.proposal?.id === proposal.id)

    const toolIndex = stream.findIndex((item) => item.type === "tool_group" && item.calls.some((call) => call.message_id === 3))
    expect(toolIndex).toBeGreaterThanOrEqual(0)
    expect(proposalIndex).toBeGreaterThan(toolIndex)
    expect(stream.map((item) => item.type)).not.toContain("pending_action")

    mockChatRouteFetch(chatPayload({ messages }, { pending_actions: pendingActions }))
    renderRoute()
    const action = await screen.findByRole("heading", { name: pendingActions[0].label })
    const transcript = screen.getByTestId("chat-message-stream")
    expect(transcript).toHaveTextContent(proposal.title)
    expect(transcript).not.toContainElement(action)
  })

  it("does not append anchored or unanchored pending actions to the message stream", async () => {
    const messages = [
      {
        type: "message" as const,
        id: 1,
        role: "user" as const,
        content: { text: "Check this job" },
        text: "Check this job",
        bookmarkable: true
      },
      {
        type: "message" as const,
        id: 2,
        role: "tool_use" as const,
        tool_name: "syrus-chat-sidecar.check_job_mergeability",
        content: { type: "tool_use", id: "toolu_merge", name: "check_job_mergeability", input: { job_id: 2351 } },
        text: "",
        bookmarkable: false
      },
      {
        type: "message" as const,
        id: 3,
        role: "tool_result" as const,
        tool_name: "syrus-chat-sidecar.check_job_mergeability",
        content: {
          type: "tool_result",
          tool_use_id: "toolu_merge",
          content: [{ type: "text", text: '{"pending_action_id":201}' }],
          is_error: false
        },
        text: "",
        bookmarkable: false
      },
      {
        type: "message" as const,
        id: 4,
        role: "assistant" as const,
        content: [{ type: "text", text: "Done." }],
        text: "Done.",
        bookmarkable: true
      }
    ]
    const anchored = {
      id: 201,
      label: "Check mergeability for JOB-851",
      detail: null,
      state: "pending" as const,
      action: "check_job_mergeability",
      action_type: null,
      chat_message_id: 2,
      app_confirm_path: "/api/v1/app/chats/122/pending_actions/201/confirm",
      app_reject_path: "/api/v1/app/chats/122/pending_actions/201/reject",
      app_cancel_path: "/api/v1/app/chats/122/pending_actions/201"
    }
    const legacy = {
      ...anchored,
      id: 202,
      label: "Cancel JOB-852",
      action: "cancel_job",
      chat_message_id: null
    }

    const stream = renderChatMessages(messages)

    expect(stream.map((item) => item.type)).not.toContain("pending_action")

    mockChatRouteFetch(chatPayload({ messages }, { pending_actions: [anchored, legacy] }))
    renderRoute()
    const transcript = await screen.findByTestId("chat-message-stream")
    expect(transcript).toHaveTextContent("Done.")
    expect(transcript).not.toContainElement(await screen.findByRole("heading", { name: anchored.label }))
    fireEvent.click(screen.getByRole("button", { name: "Next pending action" }))
    expect(transcript).not.toContainElement(screen.getByRole("heading", { name: legacy.label }))
  })

  it("renders result_body from the canonical 'content' key, not the legacy 'result' key", () => {
    const messages = [
      {
        type: "message" as const,
        id: 1,
        role: "tool_use" as const,
        tool_name: "Read",
        content: { type: "tool_use", id: "tu_1", name: "Read", input: { file_path: "/foo.rb" } },
        text: "",
        bookmarkable: false
      },
      {
        type: "message" as const,
        id: 2,
        role: "tool_result" as const,
        tool_name: "Read",
        content: {
          type: "tool_result",
          tool_use_id: "tu_1",
          content: [{ type: "text", text: "file contents here" }],
          is_error: false
        },
        text: "",
        bookmarkable: false
      }
    ]

    const items = renderChatMessages(messages)
    expect(items).toHaveLength(1)
    const group = items[0]
    expect(group.type).toBe("tool_group")
    if (group.type === "tool_group") {
      expect(group.calls).toHaveLength(1)
      expect(group.calls[0].result_body).not.toBe("(empty)")
      expect(group.calls[0].result_body).toContain("file contents here")
    }
  })

  it("renders canonical object result_body as pretty JSON", () => {
    const messages = [
      {
        type: "message" as const,
        id: 3,
        role: "tool_use" as const,
        tool_name: "syrus-chat-sidecar.read_job",
        content: { type: "tool_use", id: "tu_2", name: "syrus-chat-sidecar.read_job", input: { job_id: 2654 } },
        text: "",
        bookmarkable: false
      },
      {
        type: "message" as const,
        id: 4,
        role: "tool_result" as const,
        tool_name: "syrus-chat-sidecar.read_job",
        content: {
          type: "tool_result",
          tool_use_id: "tu_2",
          content: { affected_job: "JOB-354", state: "open" },
          is_error: false
        },
        text: "",
        bookmarkable: false
      }
    ]

    const items = renderChatMessages(messages)
    expect(items).toHaveLength(1)
    const group = items[0]
    expect(group.type).toBe("tool_group")
    if (group.type === "tool_group") {
      expect(group.calls).toHaveLength(1)
      expect(group.calls[0].result_body).toContain('"affected_job": "JOB-354"')
      expect(group.calls[0].result_body).toContain('"state": "open"')
      expect(group.calls[0].result_body).not.toContain("[object Object]")
    }
  })

  it("also handles legacy 'result' key for backwards compatibility", () => {
    const messages = [
      {
        type: "message" as const,
        id: 5,
        role: "tool_use" as const,
        tool_name: "Bash",
        content: { type: "tool_use", id: "tu_2", name: "Bash", input: { command: "echo hi" } },
        text: "",
        bookmarkable: false
      },
      {
        type: "message" as const,
        id: 6,
        role: "tool_result" as const,
        tool_name: "Bash",
        content: {
          type: "tool_result",
          tool_use_id: "tu_2",
          result: "hi\n",
          is_error: false
        },
        text: "",
        bookmarkable: false
      }
    ]

    const items = renderChatMessages(messages)
    expect(items).toHaveLength(1)
    const group = items[0]
    expect(group.type).toBe("tool_group")
    if (group.type === "tool_group") {
      expect(group.calls[0].result_body).not.toBe("(empty)")
      expect(group.calls[0].result_body).toContain("hi")
    }
  })
})

describe("renderChatMessages provider usage-limit banner", () => {
  it("projects structured provider usage-limit content into a prominent warning system message", () => {
    const items = renderChatMessages([
      {
        type: "message" as const,
        id: 9,
        role: "system" as const,
        content: {
          text: "Syrus halted work for codex gpt-5.5: usage limit or quota exhausted.",
          provider_error: {
            kind: "provider_usage_limit",
            provider: "codex",
            model: "gpt-5.5",
            halted: true,
            detail: "Codex API error: weekly usage limit exhausted"
          }
        },
        text: "Syrus halted work for codex gpt-5.5: usage limit or quota exhausted.",
        bookmarkable: false
      }
    ])

    expect(items).toHaveLength(1)
    const item = items[0]
    expect(item.type).toBe("message")
    if (item.type === "message") {
      expect(item.system).toMatchObject({
        tone: "warning",
        label: "Usage limit",
        prominent: true,
        body: expect.stringContaining("Syrus halted work for codex gpt-5.5")
      })
      expect(item.system?.body).toContain("weekly usage limit exhausted")
    }
  })
})
