import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"

import MockupsPage from "./MockupsPage"

function summary(overrides: Record<string, unknown> = {}) {
  return {
    id: 1,
    slug: "MOCKUP-1",
    title: "Nav sketch",
    preview_panel_id: 4,
    chat_session_id: 2,
    chat_path: "/chats/2",
    entry_viewer_kind: "html",
    file_count: 3,
    published_at: "2026-09-05T10:00:00Z",
    updated_at: "2026-09-05T10:00:00Z",
    app_path: "/mockups/MOCKUP-1",
    ...overrides
  }
}

function detail(panelOverrides: Record<string, unknown> = {}) {
  return {
    mockup: summary(),
    panel: {
      id: 4,
      title: "Nav sketch",
      state: "open",
      visibility: "public",
      file_count: 3,
      url: "http://preview-panel-4.lvh.me",
      app_export_path: "/api/v1/app/preview_panels/4/export",
      app_file_base_path: "/api/v1/app/preview_panels/4/files",
      app_token_path: "/api/v1/app/preview_panels/4/token",
      app_visibility_path: "/api/v1/app/preview_panels/4",
      current_version_id: 9,
      entry_path: "index.html",
      entry_content_type: "text/html",
      entry_viewer_kind: "html",
      updated_at: "2026-09-05T10:00:00Z",
      versions: [{ id: 9, created_at: "2026-09-05T10:00:00Z", entry_path: "index.html", entry_content_type: "text/html", entry_viewer_kind: "html" }],
      ...panelOverrides
    }
  }
}

function renderPage(initialEntry = "/mockups") {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={[initialEntry]}>
        <Routes>
          <Route element={<MockupsPage />} path="/mockups" />
          <Route element={<MockupsPage />} path="/mockups/:id" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function mockMockupsFetch() {
  return vi.spyOn(window, "fetch").mockImplementation((input) => {
    const path = String(input)
    if (path.startsWith("/api/v1/app/preview_panels/4/token")) {
      return Promise.resolve(jsonResponse({ token: "session-token", url: "http://preview-panel-4-0123456789abcdef.lvh.me", expires_in: 86400 }))
    }
    if (path.startsWith("/api/v1/app/mockups/")) return Promise.resolve(jsonResponse(detail()))
    if (path.startsWith("/api/v1/app/preview_panels/4/files/index.html")) {
      return Promise.resolve(jsonResponse({ content: "<h1>Rendered mockup</h1>", binary: false }))
    }
    return Promise.resolve(
      jsonResponse({
        mockups: [summary()],
        filter: null,
        filter_schema: [],
        pagination: { page: 1, per_page: 30, total: 1, has_next_page: false, has_previous_page: false }
      })
    )
  })
}

describe("MockupsPage", () => {
  afterEach(() => vi.restoreAllMocks())

  it("lists mockups by slug and title", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() =>
      Promise.resolve(
        jsonResponse({
          mockups: [summary()],
          filter: null,
          filter_schema: [],
          pagination: { page: 1, per_page: 30, total: 1, has_next_page: false, has_previous_page: false }
        })
      )
    )

    renderPage()

    expect(await screen.findByText("MOCKUP-1")).toBeInTheDocument()
    expect(screen.getByText("Nav sketch")).toBeInTheDocument()
  })

  it("keeps filter controls available when a later page omits its schema", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/mockups?schema=1") {
        return Promise.resolve(
          jsonResponse({
            filter_schema: [{ field: "title", label: "Title", bucket: "text", operators: ["contains"] }]
          })
        )
      }
      return Promise.resolve(
        jsonResponse({
          mockups: [summary()],
          filter: null,
          filter_schema: null,
          pagination: { page: 2, per_page: 30, has_next_page: false, has_previous_page: true }
        })
      )
    })

    renderPage("/mockups?page=2")
    fireEvent.click(await screen.findByRole("button", { name: "+ Add filter" }))

    expect(await screen.findByText("Title")).toBeInTheDocument()
  })

  it("says so when there are none, rather than showing an empty frame", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() =>
      Promise.resolve(
        jsonResponse({
          mockups: [],
          filter: null,
          filter_schema: [],
          pagination: { page: 1, per_page: 30, total: 0, has_next_page: false, has_previous_page: false }
        })
      )
    )

    renderPage()

    expect(await screen.findByText(/No mockups yet/)).toBeInTheDocument()
  })

  // The click opens the mockup beside the list rather than navigating away, so
  // the filtered list the operator built stays on screen.
  it("opens the selected mockup in the side panel", async () => {
    mockMockupsFetch()

    renderPage()
    fireEvent.click(await screen.findByRole("button", { name: /MOCKUP-1/ }))

    expect(await screen.findByRole("complementary", { name: "Mockup preview" })).toBeInTheDocument()
    // The html panel renders in a sandboxed iframe titled after the mockup.
    expect(await screen.findByTitle("Nav sketch")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Open chat" })).toHaveAttribute("href", "/chats/2")
    expect(screen.getByRole("link", { name: "Open Nav sketch in new tab" })).toHaveAttribute(
      "href",
      "http://preview-panel-4-0123456789abcdef.lvh.me/?mode=static&v=9&token=session-token"
    )
    expect(screen.getByRole("link", { name: "Export Nav sketch as zip" })).toHaveAttribute("href", "/api/v1/app/preview_panels/4/export?v=9")
  })

  it("renders the preview directly when the route carries a slug", async () => {
    mockMockupsFetch()

    renderPage("/mockups/MOCKUP-1")

    await waitFor(() => expect(screen.getByRole("complementary", { name: "Mockup preview" })).toBeInTheDocument())
  })

  it("requests a fresh token for private html mockups and appends it to the iframe URL", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path.startsWith("/api/v1/app/preview_panels/4/token")) {
        return Promise.resolve(jsonResponse({ token: "fresh-token", url: "http://preview-panel-4-0123456789abcdef.lvh.me", expires_in: 86400 }))
      }
      if (path.startsWith("/api/v1/app/mockups/")) {
        return Promise.resolve(jsonResponse(detail({ visibility: "private" })))
      }
      return Promise.resolve(
        jsonResponse({
          mockups: [summary()],
          filter: null,
          filter_schema: [],
          pagination: { page: 1, per_page: 30, total: 1, has_next_page: false, has_previous_page: false }
        })
      )
    })

    renderPage("/mockups/MOCKUP-1")

    await waitFor(() => {
      expect(screen.getByTitle("Nav sketch")).toHaveAttribute("src", "http://preview-panel-4-0123456789abcdef.lvh.me/?mode=static&v=9&token=fresh-token")
    })
  })

  it("updates sharing through the standalone preview panel endpoint and copies the public link", async () => {
    Object.assign(navigator, { clipboard: { writeText: vi.fn().mockResolvedValue(undefined) } })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/preview_panels/4" && init?.method === "PATCH") {
        return Promise.resolve(jsonResponse({ ...detail().panel, visibility: "public" }))
      }
      if (path.startsWith("/api/v1/app/mockups/")) {
        return Promise.resolve(jsonResponse({ ...detail(), panel: { ...detail().panel, visibility: "private" } }))
      }
      return Promise.resolve(
        jsonResponse({
          mockups: [summary()],
          filter: null,
          filter_schema: [],
          pagination: { page: 1, per_page: 30, total: 1, has_next_page: false, has_previous_page: false }
        })
      )
    })

    renderPage("/mockups/MOCKUP-1")

    fireEvent.click(await screen.findByRole("button", { name: "Change sharing for Nav sketch" }))
    fireEvent.click(screen.getByRole("option", { name: /Public/ }))

    await waitFor(() => {
      expect(window.fetch).toHaveBeenCalledWith("/api/v1/app/preview_panels/4", expect.objectContaining({ method: "PATCH" }))
    })

    fireEvent.click(screen.getByRole("button", { name: "Change sharing for Nav sketch" }))
    fireEvent.click(screen.getByRole("button", { name: "Copy link" }))

    expect(navigator.clipboard.writeText).toHaveBeenCalledWith("http://preview-panel-4.lvh.me")
    expect(await screen.findByRole("status")).toHaveTextContent("Link copied to clipboard")
  })

  it("stacks the list and preview until the wide breakpoint", async () => {
    mockMockupsFetch()

    const { container } = renderPage("/mockups/MOCKUP-1")

    await screen.findByRole("complementary", { name: "Mockup preview" })
    const splitPane = container.querySelector(".lg\\:flex-row")
    expect(splitPane).toHaveClass("flex-col", "lg:flex-row")
    expect(screen.getByRole("complementary", { name: "Mockup preview" })).toHaveClass("min-h-[28rem]", "lg:w-1/2")
  })
})
