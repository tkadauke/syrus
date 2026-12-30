import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { describe, expect, it, vi, afterEach } from "vitest"
import { RepositoryScheduledTasksRoute } from "./RepositoryScheduledTasks"

function tasksPayload(overrides: Record<string, unknown> = {}) {
  return {
    repository: { id: 1, slug: "acme/widgets", repository_path: "/repositories/1" },
    tasks: [
      {
        id: 10,
        name: "Daily check",
        prompt: "Check for issues.",
        schedule_label: "0 9 * * 1",
        next_fire_at: null,
        state: "scheduled",
        active: true
      }
    ],
    message: null,
    ...overrides
  }
}

function repositoryTask(overrides: Record<string, unknown> = {}) {
  return {
    id: 10,
    name: "Daily check",
    prompt: "Check for issues.",
    schedule_label: "0 9 * * 1",
    next_fire_at: null,
    state: "scheduled",
    active: true,
    ...overrides
  }
}

function renderRoute(payload = tasksPayload()) {
  const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
    if (init?.method === "DELETE") return Promise.resolve(jsonResponse(tasksPayload({ tasks: [] })))
    if (String(input) === "/api/v1/app/repositories/1/plugin_tabs") {
      return Promise.resolve(
        jsonResponse({
          tabs: [
            { id: "overview", key: "overview", label: "Overview", path: "/repositories/1", paths: ["/repositories/1"], order: 0 },
            {
              id: "scheduled_tasks.repository",
              key: "scheduled_tasks.repository",
              label: "Scheduled Tasks",
              path: "/repositories/1/scheduled_tasks",
              paths: ["/repositories/1/scheduled_tasks"],
              order: 10
            }
          ]
        })
      )
    }
    return Promise.resolve(jsonResponse(payload))
  })
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      {/* The real sidebar_pages route declares this segment as `:repository_id`
          (snake_case) -- see sidebar_pages.rb. A `:repositoryId` route here would
          hide the param-name mismatch bug instead of catching it. */}
      <MemoryRouter initialEntries={["/app-shell/repositories/1/scheduled_tasks"]}>
        <Routes>
          <Route element={<RepositoryScheduledTasksRoute />} path="/app-shell/repositories/:repository_id/scheduled_tasks" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
  return fetchSpy
}

describe("RepositoryScheduledTasksRoute loading", () => {
  afterEach(() => vi.restoreAllMocks())

  it("resolves past the loading state using the repository_id route param", async () => {
    const fetchSpy = renderRoute()

    await waitFor(() => {
      expect(screen.queryByText("Loading scheduled tasks...")).not.toBeInTheDocument()
    })
    expect(await screen.findByText("Daily check")).toBeInTheDocument()
    expect(await screen.findByRole("link", { name: "Scheduled Tasks" })).toHaveAttribute("href", "/app-shell/repositories/1/scheduled_tasks")
    expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/repositories/1/plugin_tabs", expect.anything())
  })

  it("renders repository tasks with shared sortable and configurable table controls", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() =>
      Promise.resolve(
        jsonResponse(
          tasksPayload({
            tasks: [repositoryTask({ id: 10, name: "Weekly check" }), repositoryTask({ id: 11, name: "Daily sync" })]
          })
        )
      )
    )
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/app-shell/repositories/1/scheduled_tasks"]}>
          <Routes>
            <Route element={<RepositoryScheduledTasksRoute />} path="/app-shell/repositories/:repository_id/scheduled_tasks" />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    )

    const table = await screen.findByRole("table")
    expect(screen.getByRole("button", { name: "Columns" })).toBeInTheDocument()

    let rows = within(table).getAllByRole("row")
    expect(rows[1]).toHaveTextContent("Daily sync")
    expect(rows[2]).toHaveTextContent("Weekly check")

    fireEvent.click(screen.getByRole("button", { name: "Name" }))

    await waitFor(() => {
      rows = within(table).getAllByRole("row")
      expect(rows[1]).toHaveTextContent("Weekly check")
      expect(rows[2]).toHaveTextContent("Daily sync")
    })

    fireEvent.click(screen.getByRole("button", { name: "Columns" }))
    expect(screen.getByLabelText("Schedule")).toBeChecked()
    expect(screen.getByRole("button", { name: "Move Schedule down" })).toBeInTheDocument()
  })

  it("does not offer to enable a fired one-shot", async () => {
    renderRoute(
      tasksPayload({
        tasks: [repositoryTask({ name: "Completed task", state: "fired", active: false })]
      })
    )

    expect(await screen.findByText("Completed task")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Enable" })).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Delete" })).toBeInTheDocument()
  })
})

describe("RepositoryScheduledTasksRoute delete", () => {
  afterEach(() => vi.restoreAllMocks())

  it("opens confirm dialog instead of window.confirm when deleting a task", async () => {
    renderRoute()

    const deleteButton = await screen.findByRole("button", { name: "Delete" })
    fireEvent.click(deleteButton)

    const dialog = await screen.findByRole("dialog", { name: /Delete/i })
    expect(within(dialog).getByRole("button", { name: "Confirm" })).toHaveClass("bg-danger")
    expect(within(dialog).getByRole("button", { name: "Cancel" })).toBeVisible()
  })

  it("calls the delete API when the user confirms", async () => {
    const fetchSpy = renderRoute()

    const deleteButton = await screen.findByRole("button", { name: "Delete" })
    fireEvent.click(deleteButton)

    fireEvent.click(within(await screen.findByRole("dialog")).getByRole("button", { name: "Confirm" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/repositories/1/scheduled_tasks/10", expect.objectContaining({ method: "DELETE" }))
    })
  })

  it("does not call the delete API when the user cancels", async () => {
    const fetchSpy = renderRoute()

    const deleteButton = await screen.findByRole("button", { name: "Delete" })
    await act(async () => {
      fireEvent.click(deleteButton)
    })

    const dialog = await screen.findByRole("dialog")
    await act(async () => fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" })))
    expect(dialog).not.toBeInTheDocument()
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/repositories/1/scheduled_tasks/10", expect.objectContaining({ method: "DELETE" }))
  })
})
