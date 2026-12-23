import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { SharedChatRoute } from "../Chat"
import { afterAll, beforeAll, beforeEach, describe, expect, it, vi } from "vitest"
import { ChatMessage } from "./MessageCards"
import { isSafeRelativeHtmlPath, panelHtmlLink, repositoryHtmlLink, stripHrefSuffix } from "./chatHtmlLinks"
import type { ChatPayload, ChatRenderItem } from "../../api/chats"
import { ApiError } from "../../api/client"
import {
  endPreviewViewerSession,
  fetchChatPreviewPanelAccessToken,
  fetchSharedChat,
  fetchPreviewPanelHistory,
  fetchSourceFileContent,
  openCodingHtmlPreview
} from "../../api/chats"

vi.mock("../../api/chats", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../../api/chats")>()
  return {
    ...actual,
    openCodingHtmlPreview: vi.fn(),
    fetchChatPreviewPanelAccessToken: vi.fn(),
    fetchPreviewPanelHistory: vi.fn(),
    endPreviewViewerSession: vi.fn(),
    fetchSourceFileContent: vi.fn(),
    fetchSharedChat: vi.fn()
  }
})

beforeAll(() => {
  Object.defineProperty(window, "navigation", { value: { addEventListener: () => {}, removeEventListener: () => {} }, configurable: true })
})
afterAll(() => {
  delete (window as unknown as { navigation?: unknown }).navigation
})

const WORKSPACE = "/syrus-home/.syrus/chat-workspaces/122/repositories/tkadauke/syrus"

describe("chat HTML link classification", () => {
  it("accepts only plainly relative HTML paths", () => {
    expect(isSafeRelativeHtmlPath("docs/index.html")).toBe(true)
    expect(isSafeRelativeHtmlPath("page.HTM")).toBe(true)
    for (const bad of ["../a.html", "a/../b.html", "/etc/a.html", "a\\b.html", "a//b.html", "a.js", "a.html\0", "./a.html", ""]) {
      expect(isSafeRelativeHtmlPath(bad), bad).toBe(false)
    }
  })

  it("ignores non-HTML repository links and strips query/fragment before classifying", () => {
    expect(repositoryHtmlLink({ path: "app/models/user.rb" })).toBeNull()
    expect(repositoryHtmlLink(null)).toBeNull()
    expect(repositoryHtmlLink({ path: "site/index.html" })).toEqual({ kind: "repository", path: "site/index.html" })
    expect(stripHrefSuffix("/a/index.html?x=1#top")).toBe("/a/index.html")
  })

  const origin = "https://syrus.test"
  const panels = [{ id: 31 }]

  it("recognizes this chat's panel files, pinned to a version", () => {
    expect(panelHtmlLink("/api/v1/app/chats/122/preview_panels/31/files/index.html?v=90", 122, panels, origin)).toEqual({
      kind: "panel",
      panelId: 31,
      versionId: 90,
      path: "index.html"
    })
    expect(panelHtmlLink(`${origin}/api/v1/app/preview_panels/31/files/pages/a.html`, 122, panels, origin)).toMatchObject({ panelId: 31, versionId: null })
  })

  it("still accepts the version_id spelling", () => {
    expect(panelHtmlLink("/api/v1/app/preview_panels/31/files/index.html?version_id=7", 122, panels, origin)).toMatchObject({ versionId: 7 })
  })

  it("rejects other chats, unattached panels, foreign origins, traversal and non-HTML files", () => {
    expect(panelHtmlLink("/api/v1/app/chats/999/preview_panels/31/files/index.html", 122, panels, origin)).toBeNull()
    expect(panelHtmlLink("/api/v1/app/chats/122/preview_panels/77/files/index.html", 122, panels, origin)).toBeNull()
    expect(panelHtmlLink("https://evil.test/api/v1/app/preview_panels/31/files/index.html", 122, panels, origin)).toBeNull()
    expect(panelHtmlLink("/api/v1/app/preview_panels/31/files/%2e%2e/index.html", 122, panels, origin)).toBeNull()
    expect(panelHtmlLink("/api/v1/app/preview_panels/31/files/app.js", 122, panels, origin)).toBeNull()
    expect(panelHtmlLink("/api/v1/app/preview_panels/31/files/index.html", 122, undefined, origin)).toBeNull()
  })
})

function payload(readOnly = false): ChatPayload {
  return {
    chat: { id: 122, current_user_id: 1, read_only: readOnly, title: "t", repository: { id: 2, slug: "tkadauke/syrus", repository_path: "/repositories/2" } },
    preview_panels: [
      {
        id: 31,
        app_token_path: "/api/v1/app/chats/122/preview_panels/31/token",
        app_file_base_path: "/api/v1/app/chats/122/preview_panels/31/files",
        current_version_id: 90,
        versions: []
      }
    ],
    paths: {
      app_source_file_path: "/api/v1/app/chats/122/source_file",
      app_source_file_raw_path: "/api/v1/app/chats/122/source_file/raw",
      app_coding_html_preview_path: "/api/v1/app/chats/122/coding_html_preview"
    }
  } as unknown as ChatPayload
}

function panelPayload(overrides: Record<string, unknown> = {}) {
  return {
    id: 31,
    title: "Mockup",
    file_count: 1,
    url: "http://preview-panel-31.lvh.me",
    visibility: "private" as const,
    app_visibility_path: "/api/v1/app/preview_panels/31",
    app_export_path: "/api/v1/app/preview_panels/31/export",
    app_file_base_path: "/api/v1/app/preview_panels/31/files",
    app_token_path: "/api/v1/app/preview_panels/31/token",
    current_version_id: 90,
    entry_path: "index.html",
    entry_content_type: "text/html",
    entry_viewer_kind: "html" as const,
    execution_modes: { static: "", interactive: "allow-scripts" },
    versions: [
      { id: 89, created_at: "", entry_path: "old.html", entry_content_type: "text/html", entry_viewer_kind: "html" as const },
      { id: 90, created_at: "", entry_path: "index.html", entry_content_type: "text/html", entry_viewer_kind: "html" as const }
    ],
    ...overrides
  }
}

function snapshot(mode: "static" | "interactive") {
  return {
    panel: panelPayload({ execution_mode: mode, versions: [] }),
    execution_mode: mode,
    mode_source: "default" as const,
    revision: "feedface00112233",
    version_id: 90,
    root: "",
    entry: "index.html",
    skipped: [],
    truncated: false
  }
}

function renderLink(text: string, extra: { readOnly?: boolean } = {}, sharedReadOnly = false) {
  const item: Extract<ChatRenderItem, { type: "message" }> = {
    type: "message",
    id: 5,
    role: "assistant",
    text,
    bookmarkable: true,
    pinnable: false,
    attachments: []
  }
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={client}>
      <MemoryRouter>
        <ChatMessage item={item} payload={payload(sharedReadOnly)} prefix="" queryKey={["chats", "122", ""] as const} onNotice={() => {}} {...extra} />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("chat HTML links open the shared preview engine", () => {
  beforeEach(() => {
    vi.mocked(openCodingHtmlPreview).mockReset().mockResolvedValue(snapshot("static"))
    vi.mocked(fetchChatPreviewPanelAccessToken).mockReset().mockResolvedValue({
      token: "tok",
      url: "http://preview-panel-31-0123456789abcdef.lvh.me",
      expires_in: 60
    })
    vi.mocked(fetchPreviewPanelHistory)
      .mockReset()
      .mockResolvedValue(panelPayload() as never)
    vi.mocked(endPreviewViewerSession)
      .mockReset()
      .mockResolvedValue(undefined as never)
    vi.mocked(fetchSourceFileContent).mockReset()
  })

  it("opens a repository HTML markdown link in the trusted popup with a mode badge, reload, close and a raw-source link", async () => {
    renderLink(`[site](${WORKSPACE}/site/index.html)`)
    fireEvent.click(screen.getByRole("link", { name: "site" }))

    const dialog = await screen.findByRole("dialog", { name: /HTML preview of site\/index\.html/ })
    expect(openCodingHtmlPreview).toHaveBeenCalledWith("/api/v1/app/chats/122/coding_html_preview", "site/index.html", null, null)
    expect(fetchSourceFileContent).not.toHaveBeenCalled()
    expect(await screen.findByTestId("repository-html-preview-mode-badge")).toHaveTextContent("Static preview")
    await waitFor(() => expect(document.querySelector("iframe")).not.toBeNull())
    const iframe = document.querySelector("iframe")!
    expect(iframe.getAttribute("sandbox")).toBe("")
    expect(dialog.contains(iframe)).toBe(true)
    expect(dialog.contains(screen.getByRole("button", { name: "Reload" }))).toBe(true)
    expect(screen.getByTestId("chat-html-link-raw").getAttribute("href")).toBe(
      "/api/v1/app/chats/122/source_file/raw?path=site%2Findex.html&ref=feedface00112233"
    )
    expect(screen.getByRole("button", { name: "Close HTML preview" })).toBeInTheDocument()
  })

  it("honours an interactive default (sandbox allows scripts only) and keeps the badge outside the frame", async () => {
    vi.mocked(openCodingHtmlPreview).mockResolvedValue(snapshot("interactive"))
    renderLink(`[site](${WORKSPACE}/index.html#top)`)
    fireEvent.click(screen.getByRole("link", { name: "site" }))

    const badge = await screen.findByTestId("repository-html-preview-mode-badge")
    expect(badge).toHaveTextContent("Interactive preview")
    await waitFor(() => expect(document.querySelector("iframe")).not.toBeNull())
    expect(document.querySelector("iframe")!.getAttribute("sandbox")).toBe("allow-scripts")
    expect(document.querySelector("iframe")!.contains(badge)).toBe(false)
  })

  it("asks first when the repository default is ask, and does not load anything until chosen", async () => {
    vi.mocked(openCodingHtmlPreview).mockImplementation(async (_p, _f, _r, mode) => {
      if (!mode) throw new ApiError("choose", { status: 409, code: "preview_mode_required" })
      return snapshot(mode)
    })
    renderLink(`[site](${WORKSPACE}/index.html)`)
    fireEvent.click(screen.getByRole("link", { name: "site" }))

    expect(await screen.findByTestId("repository-html-preview-ask")).toBeInTheDocument()
    expect(document.querySelector("iframe")).toBeNull()
    expect(fetchChatPreviewPanelAccessToken).not.toHaveBeenCalled()
    fireEvent.click(screen.getByRole("button", { name: "Static preview" }))
    await waitFor(() => expect(document.querySelector("iframe")).not.toBeNull())
  })

  it("shows a not-found message for a renamed or deleted file and a forbidden one after access is revoked", async () => {
    vi.mocked(openCodingHtmlPreview).mockRejectedValue(new ApiError("gone", { status: 404, code: "not_found" }))
    renderLink(`[site](${WORKSPACE}/gone.html)`)
    fireEvent.click(screen.getByRole("link", { name: "site" }))
    expect(await screen.findByText(/no longer exists at this revision/)).toBeInTheDocument()
    expect(document.querySelector("iframe")).toBeNull()
  })

  it("shows the forbidden message when access to the repository was revoked", async () => {
    vi.mocked(openCodingHtmlPreview).mockRejectedValue(new ApiError("no", { status: 403, code: "forbidden" }))
    renderLink(`[site](${WORKSPACE}/index.html)`, { readOnly: true })
    fireEvent.click(screen.getByRole("link", { name: "site" }))
    expect(await screen.findByText("This file is not available for preview.")).toBeInTheDocument()
  })

  it("does not treat traversal, other chats, other repositories or external URLs as repository HTML", () => {
    renderLink(
      [
        `[a](${WORKSPACE}/../secret.html)`,
        `[b](${WORKSPACE}/%2e%2e/secret.html)`,
        `[c](/syrus-home/.syrus/chat-workspaces/999/repositories/tkadauke/syrus/index.html)`,
        `[d](https://example.com${WORKSPACE}/index.html)`,
        `[e](https://example.com/index.html)`,
        `[f](//evil.test${WORKSPACE}/index.html)`
      ].join(" ")
    )
    for (const name of ["a", "b", "c", "d", "e", "f"]) {
      const link = screen.queryByRole("link", { name })
      if (link) fireEvent.click(link)
    }
    expect(screen.queryByRole("dialog")).toBeNull()
    expect(openCodingHtmlPreview).not.toHaveBeenCalled()
  })

  it("leaves non-HTML workspace links on the source preview", async () => {
    vi.mocked(fetchSourceFileContent).mockResolvedValue({ path: "a.rb", content: "x", binary: false, too_large: false } as never)
    renderLink(`[rb](${WORKSPACE}/a.rb)`)
    fireEvent.click(screen.getByRole("link", { name: "rb" }))
    await waitFor(() => expect(fetchSourceFileContent).toHaveBeenCalled())
    expect(openCodingHtmlPreview).not.toHaveBeenCalled()
  })

  it("opens an attached preview-panel version in interactive mode by default and loads exactly that version", async () => {
    renderLink("[v89](/api/v1/app/chats/122/preview_panels/31/files/old.html?v=89)")
    fireEvent.click(screen.getByRole("link", { name: "v89" }))

    expect(await screen.findByTestId("repository-html-preview-mode-badge")).toHaveTextContent("Interactive preview")
    await waitFor(() => expect(document.querySelector("iframe")).not.toBeNull())
    expect(fetchPreviewPanelHistory).toHaveBeenCalledWith(31)
    expect(fetchChatPreviewPanelAccessToken).toHaveBeenCalledWith(
      "/api/v1/app/chats/122/preview_panels/31/token",
      89,
      "interactive",
      expect.stringMatching(/^[0-9a-f]{16}$/)
    )
    expect(screen.getByTestId("chat-html-link-raw").getAttribute("href")).toContain("/api/v1/app/chats/122/preview_panels/31/files/old.html")
    expect(document.querySelector("iframe")!.getAttribute("src")).toContain("v=89")
  })

  it("opens the linked file of a panel version, not its entry page", async () => {
    vi.mocked(fetchPreviewPanelHistory).mockResolvedValue(panelPayload({ versions: [{ id: 89, entry_path: "index.html" }], current_version_id: 89 }) as never)
    renderLink("[a](/api/v1/app/chats/122/preview_panels/31/files/pages/a.html?v=89)")
    fireEvent.click(screen.getByRole("link", { name: "a" }))
    await waitFor(() => expect(document.querySelector("iframe")).not.toBeNull())
    expect(new URL(document.querySelector("iframe")!.getAttribute("src")!).pathname).toBe("/pages/a.html")
    expect(screen.getByTestId("chat-html-link-raw").getAttribute("href")).toContain("/files/pages/a.html")
  })

  it("opens a panel link in a read-only shared chat through the chat-scoped token path", async () => {
    vi.mocked(fetchPreviewPanelHistory).mockRejectedValue(new Error("forbidden"))
    renderLink("[v90](/api/v1/app/chats/122/preview_panels/31/files/index.html?v=90)", {}, true)
    fireEvent.click(screen.getByRole("link", { name: "v90" }))
    await waitFor(() => expect(document.querySelector("iframe")).not.toBeNull())
    expect(fetchChatPreviewPanelAccessToken).toHaveBeenCalledWith("/api/v1/app/chats/122/preview_panels/31/token", 90, "interactive", expect.any(String))
  })

  it("opens a panel link on the real shared-chat route using the share-token-bearing paths", async () => {
    const tokenPath = "/api/v1/app/chats/122/preview_panels/31/token?share_token=abc"
    vi.mocked(fetchSharedChat).mockResolvedValue({
      chat: { id: 122, title: "Shared" },
      messages: [
        { type: "message", id: 5, role: "assistant", text: "[v90](/api/v1/app/chats/122/preview_panels/31/files/index.html?v=90)", bookmarkable: false }
      ],
      preview_panels: [{ ...panelPayload(), app_token_path: tokenPath, app_file_base_path: "/api/v1/app/chats/122/preview_panels/31/files" }],
      has_more_older: false,
      before_id: null
    } as never)
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/chats/shared/abc"]}>
          <Routes>
            <Route element={<SharedChatRoute />} path="/chats/shared/:token" />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    )
    fireEvent.click(await screen.findByRole("link", { name: "v90" }))
    await waitFor(() => expect(document.querySelector("iframe")).not.toBeNull())
    expect(fetchPreviewPanelHistory).not.toHaveBeenCalled()
    expect(fetchChatPreviewPanelAccessToken).toHaveBeenCalledWith(tokenPath, 90, "interactive", expect.any(String))
    expect(screen.getByTestId("chat-html-link-raw").getAttribute("href")).toMatch(/\/files\/index\.html\?v=90&raw=1&share_token=abc$/)
  })

  it("reports a missing panel version instead of falling back to another one", async () => {
    renderLink("[v1](/api/v1/app/chats/122/preview_panels/31/files/index.html?v=1)")
    fireEvent.click(screen.getByRole("link", { name: "v1" }))
    expect(await screen.findByText("This preview version no longer exists.")).toBeInTheDocument()
    expect(document.querySelector("iframe")).toBeNull()
  })

  it("closes with Escape and the close button, ending the preview session and returning focus", async () => {
    renderLink(`[site](${WORKSPACE}/index.html)`)
    const link = screen.getByRole("link", { name: "site" })
    link.focus()
    fireEvent.click(link)
    await waitFor(() => expect(document.querySelector("iframe")).not.toBeNull())
    expect(endPreviewViewerSession).not.toHaveBeenCalled()

    fireEvent.keyDown(document, { key: "Escape" })

    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
    expect(endPreviewViewerSession).toHaveBeenCalledTimes(1)
    expect(endPreviewViewerSession).toHaveBeenCalledWith(expect.stringMatching(/^[0-9a-f]{16}$/))
    expect(document.querySelector("iframe")).toBeNull()

    fireEvent.click(link)
    await waitFor(() => expect(document.querySelector("iframe")).not.toBeNull())
    fireEvent.click(screen.getByRole("button", { name: "Close HTML preview" }))
    await waitFor(() => expect(endPreviewViewerSession).toHaveBeenCalledTimes(2))
    // A reopened popup is a new viewer, so earlier session grants cannot carry over.
    const ids = vi.mocked(endPreviewViewerSession).mock.calls.map((call) => call[0])
    expect(new Set(ids).size).toBe(2)
  })
})
