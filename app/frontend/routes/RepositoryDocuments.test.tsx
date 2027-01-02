import { jsonResponse } from "../testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { describe, expect, it, vi, afterEach } from "vitest"
import { RepositoryDocumentsRoute } from "./RepositoryDocuments"

function documentsPayload(overrides: Record<string, unknown> = {}) {
  return {
    tabs: [],
    repository: { id: 1, slug: "acme/widgets", repository_path: "/repositories/1" },
    can_write: true,
    documents: [
      {
        id: 20,
        kind: "file",
        title: "Architecture notes",
        filename: "architecture.pdf",
        content_type: "application/pdf",
        byte_size: 1024,
        uploaded_by: "Ada Lovelace",
        created_at: "2026-01-01T00:00:00Z"
      }
    ],
    pagination: { page: 1, per_page: 25, total: 1, total_pages: 1 },
    ...overrides
  }
}

function renderRoute(search = "") {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={["/app-shell/repositories/1/documents" + search]}>
        <Routes>
          <Route element={<RepositoryDocumentsRoute />} path="/app-shell/repositories/:repositoryId/documents" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function renderRouteWithDocuments(documents: Record<string, unknown>[], rawContent: Record<string, string> = {}) {
  const payload = documentsPayload({ documents })
  const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
    const url = String(input)
    const fileMatch = url.match(/\/repository_documents\/(\d+)\/file$/)
    if (fileMatch) {
      return Promise.resolve(new Response(rawContent[fileMatch[1]] ?? "", { status: 200 }))
    }
    return Promise.resolve(jsonResponse(payload))
  })
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={["/app-shell/repositories/1/documents"]}>
        <Routes>
          <Route element={<RepositoryDocumentsRoute />} path="/app-shell/repositories/:repositoryId/documents" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
  return fetchSpy
}

describe("RepositoryDocumentsRoute delete", () => {
  afterEach(() => vi.restoreAllMocks())

  it("offers an actual download for the picked repository without delete controls", async () => {
    const file_path = "/api/v1/app/repository_documents/20/file"
    const payload = documentsPayload()
    vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ ...payload, documents: [{ ...payload.documents[0], file_path }] }))
    renderRoute("?operation=download")
    const link = await screen.findByRole("link", { name: "Download document" })
    expect(link.getAttribute("href")).toBe(file_path)
    expect(link.getAttribute("download")).toBe("architecture.pdf")
    expect(screen.queryByRole("button", { name: "Delete" })).toBeNull()
  })

  it("opens confirm dialog instead of window.confirm when deleting a document", async () => {
    vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse(documentsPayload()))
    renderRoute()

    const deleteButton = await screen.findByRole("button", { name: "Delete" })
    fireEvent.click(deleteButton)

    const dialog = await screen.findByRole("dialog")
    expect(within(dialog).getByRole("button", { name: "Confirm" })).toHaveClass("bg-danger")
  })

  it("hides document mutations from read-tier members", async () => {
    vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse(documentsPayload({ can_write: false })))
    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter initialEntries={["/app-shell/repositories/1/documents"]}>
          <Routes>
            <Route element={<RepositoryDocumentsRoute />} path="/app-shell/repositories/:repositoryId/documents" />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByText("Architecture notes")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Delete" })).not.toBeInTheDocument()
    expect(screen.queryByLabelText("Google Doc URL")).not.toBeInTheDocument()
  })

  it("calls the delete API when the user confirms", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url === "/api/v1/app/repository_documents/20" && init?.method === "DELETE") {
        return Promise.resolve(jsonResponse({ id: 20, message: "Document removed." }))
      }
      return Promise.resolve(jsonResponse(documentsPayload()))
    })

    renderRoute()

    const deleteButton = await screen.findByRole("button", { name: "Delete" })
    fireEvent.click(deleteButton)
    fireEvent.click(within(await screen.findByRole("dialog")).getByRole("button", { name: "Confirm" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/repository_documents/20", expect.objectContaining({ method: "DELETE" }))
    })
  })

  it("does not call the delete API when the user cancels", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse(documentsPayload()))

    renderRoute()

    const deleteButton = await screen.findByRole("button", { name: "Delete" })
    fireEvent.click(deleteButton)

    fireEvent.click(within(await screen.findByRole("dialog")).getByRole("button", { name: "Cancel" }))
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument())
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/repository_documents/20", expect.objectContaining({ method: "DELETE" }))
  })
})

describe("RepositoryDocumentsRoute preview", () => {
  afterEach(() => vi.restoreAllMocks())

  it("opens a preview modal with rendered markdown for a markdown document", async () => {
    renderRouteWithDocuments(
      [
        {
          id: 21,
          kind: "file",
          title: "Notes",
          filename: "notes.md",
          content_type: "text/markdown",
          byte_size: 12,
          uploaded_by: "Ada Lovelace",
          created_at: "2026-01-01T00:00:00Z",
          file_path: "/api/v1/app/repository_documents/21/file"
        }
      ],
      { "21": "# Hello there" }
    )

    fireEvent.click(await screen.findByRole("button", { name: /Notes/ }))

    expect(await screen.findByRole("heading", { name: "Hello there", level: 1 })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Preview" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Source" })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Open raw" })).toHaveAttribute("href", "/api/v1/app/repository_documents/21/file")
  })

  it("renders an image document inline without fetching its content as text", async () => {
    const fetchSpy = renderRouteWithDocuments([
      {
        id: 22,
        kind: "file",
        title: "Screenshot",
        filename: "screenshot.png",
        content_type: "image/png",
        byte_size: 512,
        uploaded_by: "Ada Lovelace",
        created_at: "2026-01-01T00:00:00Z",
        file_path: "/api/v1/app/repository_documents/22/file"
      }
    ])

    fireEvent.click(await screen.findByRole("button", { name: /Screenshot/ }))

    const image = await screen.findByRole("img", { name: "Screenshot" })
    expect(image).toHaveAttribute("src", "/api/v1/app/repository_documents/22/file")
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/repository_documents/22/file", expect.anything())
  })

  it("opens PDF documents directly in a new tab instead of the preview modal", async () => {
    const openSpy = vi.spyOn(window, "open").mockImplementation(() => null)
    renderRouteWithDocuments([
      {
        id: 23,
        kind: "file",
        title: "Architecture notes",
        filename: "architecture.pdf",
        content_type: "application/pdf",
        byte_size: 1024,
        uploaded_by: "Ada Lovelace",
        created_at: "2026-01-01T00:00:00Z",
        file_path: "/api/v1/app/repository_documents/23/file"
      }
    ])

    fireEvent.click(await screen.findByRole("button", { name: /Architecture notes/ }))

    await waitFor(() => {
      expect(openSpy).toHaveBeenCalledWith("/api/v1/app/repository_documents/23/file", "_blank", "noopener")
    })
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
  })
})
