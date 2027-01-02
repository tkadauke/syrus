import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import type { ReactNode } from "react"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { describe, expect, it, onTestFinished, vi } from "vitest"
import MemoriesDefaultRoute, { MemoriesRoute } from "./Memories"

describe("MemoriesRoute", () => {
  it("exports the route as the default plugin sidebar component", () => {
    expect(MemoriesDefaultRoute).toBe(MemoriesRoute)
  })

  it("labels the memories page with the plugin locale", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(memoriesPayload())))

    renderRoute(<MemoriesRoute />, "/app-shell/memories")

    expect(await screen.findByRole("main", { name: "Memories" })).toBeInTheDocument()
  })

  it("shows provider-aware backup and restore controls", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(memoriesPayload())))

    renderRoute(<MemoriesRoute />, "/app-shell/memories")

    expect(await screen.findByText("Use Rails for the app.")).toBeInTheDocument()
    expect(screen.queryByText("Memory provider: Agent Memory")).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("link", { name: "Backup & restore" }))

    expect(await screen.findByText("Memory provider: Agent Memory")).toBeInTheDocument()
    expect(screen.queryByText("Use Rails for the app.")).not.toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Download backup" })).toHaveAttribute("href", "/api/v1/app/memories/backup")
    expect(screen.getByRole("button", { name: "Validate and preview" })).toBeDisabled()
    expect(screen.getByLabelText("Conflicts")).toHaveValue("skip")
  })

  it("uploads backups with authenticated form handling and renders the dry-run preview", async () => {
    const token = document.createElement("meta")
    token.name = "csrf-token"
    token.content = "memory-csrf-token"
    document.head.prepend(token)
    onTestFinished(() => token.remove())
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/memories/backup/preview") {
        return Promise.resolve(
          jsonResponse({
            provider: memoriesPayload().provider,
            preview_token: "signed-preview",
            dry_run: true,
            counts: { created: 1, skipped: 2, conflicted: 0, transformed: 0, failed: 0 },
            transformations: [],
            conflicts: [],
            failures: [],
            validation: { record_count: 3, byte_count: 123, checksum: "abc" }
          })
        )
      }
      return Promise.resolve(jsonResponse(memoriesPayload()))
    })

    renderRoute(<MemoriesRoute />, "/app-shell/memories")

    fireEvent.click(await screen.findByRole("link", { name: "Backup & restore" }))
    const file = new File(["backup"], "memory.jsonl", { type: "application/x-ndjson" })
    fireEvent.change(await screen.findByLabelText("Backup file"), { target: { files: [file] } })
    fireEvent.click(screen.getByRole("button", { name: "Validate and preview" }))

    expect(await screen.findByText("Preview: 1 new, 2 unchanged, 0 conflicts, 0 failures.")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Confirm import" })).toBeInTheDocument()
    const previewRequest = fetchSpy.mock.calls.find(([input]) => String(input) === "/api/v1/app/memories/backup/preview")
    expect(previewRequest?.[1]).toEqual(
      expect.objectContaining({
        method: "POST",
        credentials: "same-origin",
        headers: expect.objectContaining({ Accept: "application/json", "X-CSRF-Token": "memory-csrf-token" }),
        body: expect.any(FormData)
      })
    )
    expect((previewRequest?.[1]?.body as FormData).get("backup")).toBe(file)
    expect((previewRequest?.[1]?.body as FormData).get("conflict_policy")).toBe("skip")
  })

  it("renders filters, admin owner column, rows, and pagination", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(() =>
      Promise.resolve(
        jsonResponse(
          memoriesPayload({
            current_user: { id: 1, admin: true },
            pagination: { page: 1, per_page: 20, total: 21, total_pages: 2 }
          })
        )
      )
    )

    renderRoute(<MemoriesRoute />, "/app-shell/memories")

    expect(await screen.findByText("Use Rails for the app.")).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Owner" })).toBeInTheDocument()
    expect(screen.getByRole("row", { name: /acme\/widgets/ })).toHaveTextContent("Use Rails for the app.")
    expect(screen.getByText("Ada Lovelace")).toBeInTheDocument()
    expect(screen.getByText("Use Rails for the app.")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "+ Add filter" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Create memory" })).toBeInTheDocument()
    expect(screen.getByText("Showing 1-20 of 21")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Next" })).toBeInTheDocument()
    expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/memories", expect.objectContaining({ credentials: "same-origin" }))
  })

  it("renders memories with shared sortable and configurable table controls", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() =>
      Promise.resolve(
        jsonResponse(
          memoriesPayload({
            memories: [
              memoryRow({ id: 10, content: "Zeta memory", created_at: "2026-06-20T12:00:00Z" }),
              memoryRow({ id: 11, content: "Alpha memory", created_at: "2026-06-21T12:00:00Z" })
            ],
            pagination: { page: 1, per_page: 20, total: 2, total_pages: 1 }
          })
        )
      )
    )

    renderRoute(<MemoriesRoute />, "/app-shell/memories")

    expect(await screen.findByText("2 memories")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Columns" })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Content" }))
    expectAppearsBefore(screen.getByText("Alpha memory"), screen.getByText("Zeta memory"))

    fireEvent.click(screen.getByRole("button", { name: "Content" }))
    expectAppearsBefore(screen.getByText("Zeta memory"), screen.getByText("Alpha memory"))

    fireEvent.click(screen.getByRole("button", { name: "Columns" }))
    const menu = screen.getByRole("menu")
    expect(within(menu).getByRole("checkbox", { name: "Scope" })).toBeChecked()
    expect(within(menu).getByRole("button", { name: "Move Scope down" })).toBeInTheDocument()
  })

  it("updates query params when filters are applied", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(memoriesPayload())))

    renderRoute(
      <Routes>
        <Route element={<MemoriesRoute />} path="/app-shell/memories" />
      </Routes>,
      "/app-shell/memories"
    )

    await screen.findByText("Use Rails for the app.")
    fireEvent.click(screen.getByRole("button", { name: "+ Add filter" }))
    fireEvent.change(screen.getByPlaceholderText("Search filters..."), { target: { value: "published" } })
    fireEvent.click(screen.getByRole("button", { name: "Published yes/no" }))

    await waitFor(() => {
      expect(fetchSpy.mock.calls.some(([url]) => String(url).startsWith("/api/v1/app/memories?q="))).toBe(true)
    })
  })

  it("renders memory content as markdown", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() =>
      Promise.resolve(
        jsonResponse(
          memoriesPayload({
            memories: [
              memoryRow({
                content: "## Setup\n\nUse **Rails** and [Vite](/docs/vite).\n\n- Keep tests green"
              })
            ]
          })
        )
      )
    )

    renderRoute(<MemoriesRoute />, "/app-shell/memories")

    expect(await screen.findByRole("heading", { name: "Setup" })).toBeInTheDocument()
    expect(screen.getByRole("strong")).toHaveTextContent("Rails")
    expect(screen.getByRole("link", { name: "Vite" })).toHaveAttribute("href", "/docs/vite")
    expect(screen.getByRole("listitem")).toHaveTextContent("Keep tests green")
    expect(screen.queryByText(/\*\*Rails\*\*/)).not.toBeInTheDocument()
  })

  it("opens long memory content in a markdown modal", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() =>
      Promise.resolve(
        jsonResponse(
          memoriesPayload({
            memories: [
              memoryRow({
                content: "## Long memory\n\nUse **Rails** for the app.\n\n" + "Keep repository setup documented. ".repeat(6)
              })
            ]
          })
        )
      )
    )

    renderRoute(<MemoriesRoute />, "/app-shell/memories")

    expect(await screen.findByRole("button", { name: "See more" })).toBeInTheDocument()
    expect(screen.queryByRole("dialog", { name: "Memory content" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "See more" }))

    const dialog = await screen.findByRole("dialog", { name: "Memory content" })
    expect(within(dialog).getByRole("heading", { name: "Long memory" })).toBeInTheDocument()
    expect(within(dialog).getByRole("strong")).toHaveTextContent("Rails")
    expect(screen.queryByRole("button", { name: "Collapse" })).not.toBeInTheDocument()
  })

  it("opens short memory content in a markdown modal", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() =>
      Promise.resolve(
        jsonResponse(
          memoriesPayload({
            memories: [
              memoryRow({
                content: "## Short memory\n\nUse **Rails**."
              })
            ]
          })
        )
      )
    )

    renderRoute(<MemoriesRoute />, "/app-shell/memories")

    fireEvent.click(await screen.findByRole("button", { name: "See more" }))

    const dialog = await screen.findByRole("dialog", { name: "Memory content" })
    expect(within(dialog).getByRole("heading", { name: "Short memory" })).toBeInTheDocument()
    expect(within(dialog).getByRole("strong")).toHaveTextContent("Rails")
  })

  it("creates, edits, publishes, and deletes through the API", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url === "/api/v1/app/memories" && init?.method === "POST") return Promise.resolve(jsonResponse(memoriesPayload({ message: "Memory created." })))
      if (url === "/api/v1/app/memories/10" && init?.method === "PATCH") return Promise.resolve(jsonResponse(memoriesPayload({ message: "Memory updated." })))
      if (url === "/api/v1/app/memories/10/publish" && init?.method === "POST")
        return Promise.resolve(jsonResponse(memoriesPayload({ message: "Memory published." })))
      if (url === "/api/v1/app/memories/10" && init?.method === "DELETE")
        return Promise.resolve(jsonResponse(memoriesPayload({ memories: [], message: "Memory deleted." })))
      return Promise.resolve(jsonResponse(memoriesPayload()))
    })

    renderRoute(<MemoriesRoute />, "/app-shell/memories")

    await screen.findByText("Use Rails for the app.")
    fireEvent.click(screen.getByRole("button", { name: "Create memory" }))
    const createDialog = await screen.findByRole("dialog", { name: "Create memory" })
    fireEvent.change(within(createDialog).getByLabelText("Content"), { target: { value: "Remember this." } })
    fireEvent.click(within(createDialog).getByRole("button", { name: "Save" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/memories", expect.objectContaining({ method: "POST" }))
    })

    await screen.findByText("Memory created.")
    const row = await screen.findByRole("row", { name: /Use Rails for the app/ })
    fireEvent.click(within(row).getByRole("button", { name: "Edit" }))
    const editDialog = await screen.findByRole("dialog", { name: "Edit memory" })
    fireEvent.change(within(editDialog).getByLabelText("Content"), { target: { value: "Use Rails and Vite." } })
    fireEvent.click(within(editDialog).getByRole("button", { name: "Save" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/memories/10", expect.objectContaining({ method: "PATCH" }))
    })

    await screen.findByText("Memory updated.")
    fireEvent.click(screen.getByRole("button", { name: "Publish" }))
    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/memories/10/publish", expect.objectContaining({ method: "POST" }))
    })

    await screen.findByText("Memory published.")
    fireEvent.click(within(row).getByRole("button", { name: "Delete" }))
    const confirmation = await screen.findByRole("dialog", { name: "Delete this memory?" })
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/memories/10", expect.objectContaining({ method: "DELETE" }))
    const confirmDelete = within(confirmation).getByRole("button", { name: "Confirm" })
    expect(confirmDelete).toHaveClass("bg-danger")
    fireEvent.click(confirmDelete)
    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/memories/10", expect.objectContaining({ method: "DELETE" }))
    })
    expect(await screen.findByText("Memory deleted.")).toBeInTheDocument()
  }, 15000)

  it("shows a changed badge for edited memories and opens the history modal", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      const url = String(input)
      if (url === "/api/v1/app/memories/10/audit_events") {
        return Promise.resolve(
          jsonResponse({
            memory_id: 10,
            audit_events: [
              {
                id: 1,
                event_type: "created",
                actor: { kind: "system" },
                previous: { content: null, kind: null, confidence: null },
                new: { content: "Use Rails for the app.", kind: "project_fact", confidence: null },
                created_at: "2026-06-20T12:00:00Z"
              },
              {
                id: 2,
                event_type: "updated",
                actor: { kind: "user", id: 2, name: "Ada Lovelace" },
                previous: { content: "Use Rails for the app.", kind: "project_fact", confidence: null },
                new: { content: "Use Rails and Vite for the app.", kind: "decision", confidence: 0.8 },
                created_at: "2026-06-23T12:00:00Z"
              }
            ]
          })
        )
      }
      return Promise.resolve(
        jsonResponse(
          memoriesPayload({
            memories: [memoryRow({ changed: true })]
          })
        )
      )
    })

    renderRoute(<MemoriesRoute />, "/app-shell/memories")

    const row = await screen.findByRole("row", { name: /Use Rails for the app/ })
    fireEvent.click(within(row).getByRole("button", { name: "Changed" }))

    const dialog = await screen.findByRole("dialog", { name: "Memory history" })
    expect(await within(dialog).findByText("Created")).toBeInTheDocument()
    expect(within(dialog).getByText("Updated")).toBeInTheDocument()
    expect(within(dialog).getByText("Use Rails and Vite for the app.")).toBeInTheDocument()
    expect(within(dialog).getByText("By Ada Lovelace")).toBeInTheDocument()
  })

  it("does not show a changed badge for unmodified memories", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() =>
      Promise.resolve(
        jsonResponse(
          memoriesPayload({
            memories: [memoryRow({ changed: false })]
          })
        )
      )
    )

    renderRoute(<MemoriesRoute />, "/app-shell/memories")

    const row = await screen.findByRole("row", { name: /Use Rails for the app/ })
    expect(within(row).queryByRole("button", { name: "Changed" })).not.toBeInTheDocument()
  })

  it("toggles to the deleted memories view and back", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const url = String(input)
      if (url.includes("deleted=true")) {
        return Promise.resolve(
          jsonResponse(
            memoriesPayload({
              deleted: true,
              memories: [
                memoryRow({
                  content: "Old fact.",
                  deleted_at: "2026-06-25T12:00:00Z",
                  deleted_by: { id: 1, name: "Grace Hopper" }
                })
              ]
            })
          )
        )
      }
      return Promise.resolve(jsonResponse(memoriesPayload()))
    })

    renderRoute(<MemoriesRoute />, "/app-shell/memories")

    await screen.findByText("Use Rails for the app.")
    expect(screen.getByRole("button", { name: "View deleted" })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "View deleted" }))

    await screen.findByText("Old fact.")
    expect(screen.getByText("Deleted by Grace Hopper")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Create memory" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Delete" })).not.toBeInTheDocument()
    await waitFor(() => {
      expect(fetchSpy.mock.calls.some(([url]) => String(url).includes("deleted=true"))).toBe(true)
    })

    fireEvent.click(screen.getByRole("button", { name: "View active" }))
    await screen.findByText("Use Rails for the app.")
  })
})

function renderRoute(children: ReactNode, path: string) {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={[path]}>{children}</MemoryRouter>
    </QueryClientProvider>
  )
}

function expectAppearsBefore(first: HTMLElement, second: HTMLElement) {
  expect(first.compareDocumentPosition(second) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
}

function memoriesPayload(overrides: Record<string, unknown> = {}) {
  return {
    memories: [memoryRow()],
    kinds: ["user_pref", "project_fact", "feedback", "reference", "decision"],
    scopes: ["global", "repository"],
    repositories: [{ id: 3, name: "acme/widgets" }],
    provider: { key: "agent_memory", name: "Agent Memory", plugin: "agent_memory", capabilities: ["backup_export", "backup_import", "user_purge"] },
    filter: { and: [] },
    deleted: false,
    controls: {
      filter_schema: [
        { field: "content", label: "Content", bucket: "string", operators: ["contains"] },
        {
          field: "scope",
          label: "Scope",
          bucket: "enum",
          operators: ["is"],
          values: [
            { value: "global", label: "Global" },
            { value: "repository", label: "Repository" }
          ]
        },
        { field: "kind", label: "Kind", bucket: "enum", operators: ["is"], values: [{ value: "project_fact", label: "Project fact" }] },
        { field: "repository_id", label: "Repository", bucket: "fk", operators: ["is"], typeahead: true },
        { field: "published", label: "Published", bucket: "boolean", operators: ["is_true", "is_false"] }
      ]
    },
    current_user: { id: 1, admin: false },
    pagination: { page: 1, per_page: 20, total: 1, total_pages: 1 },
    ...overrides
  }
}

function memoryRow(overrides: Record<string, unknown> = {}) {
  return {
    id: 10,
    kind: "project_fact",
    scope: "repository",
    scope_id: 3,
    repository_name: "acme/widgets",
    content: "Use Rails for the app.",
    published: false,
    changed: false,
    deleted_at: null,
    deleted_by: null,
    created_at: "2026-06-23T12:00:00Z",
    updated_at: "2026-06-23T12:00:00Z",
    owner: { id: 2, name: "Ada Lovelace" },
    permissions: { can_manage: true, can_publish: true },
    ...overrides
  }
}

it("opens and cancels the requested memory editor without saving", async () => {
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse(memoriesPayload()))
  renderRoute(<MemoriesRoute />, "/app-shell/memories?compose=10&revision=2026-06-23T12:00:00Z")
  const dialog = await screen.findByRole("dialog", { name: "Edit memory" })
  expect(within(dialog).getByDisplayValue("Use Rails for the app.")).toBeInTheDocument()
  fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" }))
  await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument())
  expect(fetch.mock.calls.every(([, init]) => !init?.method || init.method === "GET")).toBe(true)
})

it.each([
  ["new", "Create memory"],
  ["10", "Edit memory"]
])("offers only supported scopes in %s", async (compose, title) => {
  vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ ...memoriesPayload(), scopes: ["global", "repository", "team", "instance"] }))
  renderRoute(<MemoriesRoute />, "/memories?compose=" + compose + "&revision=2026-06-23T12:00:00Z")
  const dialog = await screen.findByRole("dialog", { name: title })
  const scope = within(dialog).getByRole("combobox", { name: "Scope" })
  expect(within(scope).getByRole("option", { name: "Repository" })).toHaveValue("repository")
  expect(within(scope).getByRole("option", { name: "Global" })).toHaveValue("global")
  fireEvent.change(scope, { target: { value: "repository" } })
  expect(within(dialog).getByRole("combobox", { name: "Repository" })).toBeInTheDocument()
})
