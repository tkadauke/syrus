import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import type { ReactNode } from "react"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { describe, expect, it, vi } from "vitest"
import { jsonResponse } from "@app/testSupport"
import type { OperationalLogsPayload } from "../api/adminOperationalLogs"
import { AdminOperationalLogs } from "./AdminOperationalLogs"

describe("AdminOperationalLogs", () => {
  it("renders filters, log rows, and paginates", async () => {
    const firstPage = logsPayload({
      filter_schema: [
        { field: "since", label: "Since", bucket: "text", operators: ["is"] },
        { field: "revision_scope", label: "Revision", bucket: "enum", operators: ["is"] },
        { field: "per_page", label: "Per page", bucket: "enum", operators: ["is"] }
      ]
    })
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(firstPage))

    renderRoute(<AdminOperationalLogs />)

    expect(await screen.findByRole("heading", { name: "Operational Logs" })).toBeInTheDocument()
    await expectLogRequest(fetchSpy.mock.calls, "since=1h&revision_scope=current&per_page=50")
    expect(screen.getByRole("button", { name: "Since is 1h" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Revision is Current SHA" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Per page is 50" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "+ Add filter" })).toBeInTheDocument()

    const table = await screen.findByRole("table")
    expect(within(table).getByText("error")).toBeInTheDocument()
    expect(within(table).getByText("worker · worker-a · pid 123")).toBeInTheDocument()
    expect(within(table).queryByText("abcdef1234567890".slice(0, 12))).not.toBeInTheDocument()
    expect(within(table).getByText("JOB-331 · WF-200 · RUN-892 · REQ req-1")).toBeInTheDocument()
    const message = within(table).getByText("failed token=[REDACTED] migration")
    expect(message).toBeVisible()
    expect(within(table).getByText("path=/jobs api_key=api_key=[REDACTED]")).toBeInTheDocument()

    const nextButtons = screen.getAllByRole("button", { name: "Next" })
    const beforeTable = nextButtons.find((button) => button.compareDocumentPosition(table) & Node.DOCUMENT_POSITION_FOLLOWING)
    expect(beforeTable).toBeEnabled()
    expect(nextButtons.some((button) => button.compareDocumentPosition(table) & Node.DOCUMENT_POSITION_PRECEDING)).toBe(true)
    fireEvent.click(beforeTable!)
    const requests = await expectLogRequest(fetchSpy.mock.calls, "since=1h&revision_scope=current&per_page=50&page=2")
    for (const request of requests) {
      if (request.path === "/api/v1/app/admin/operational_logs" && request.params.page === "2") {
        expect(request.params, "Pagination should reuse the first page’s filter schema").not.toHaveProperty("include_filter_schema")
      }
    }
  })

  it("sorts log rows through the shared event table headers", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(logsPayload()))

    renderRoute(<AdminOperationalLogs />)
    await screen.findByText("failed token=[REDACTED] migration")

    fireEvent.click(screen.getByRole("button", { name: /Message/i }))

    await expectLogRequest(fetchSpy.mock.calls, "since=1h&revision_scope=current&per_page=50&sort=message&direction=asc")
  })

  it("applies search filters from the URL", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(logsPayload({ logs: [] })))

    renderRoute(
      <AdminOperationalLogs />,
      "/app-shell/admin/operational_logs?query=migration&since=2h&until=2026-08-05T10%3A00%3A00Z&level=error&role=worker&hostname=worker-a&revision_scope=all&per_page=100"
    )

    await screen.findByRole("heading", { name: "Operational Logs" })
    expect(screen.getByRole("button", { name: "Search is migration" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Level is error" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Role is worker" })).toBeInTheDocument()

    await expectLogRequest(
      fetchSpy.mock.calls,
      "query=migration&since=2h&until=2026-08-05T10%3A00%3A00Z&level=error&role=worker&hostname=worker-a&revision_scope=all&per_page=100"
    )
  })

  it("requests the filter schema when loaded directly on a later page", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        logsPayload({
          filter_schema: [{ field: "level", label: "Level", bucket: "enum", operators: ["is"], values: [{ value: "error", label: "error" }] }],
          pagination: {
            page: 2,
            per_page: 50,
            has_next_page: false,
            has_previous_page: true,
            next_page: null,
            previous_page: 1
          }
        })
      )
    )

    renderRoute(<AdminOperationalLogs />, "/app-shell/admin/operational_logs?page=2")

    expect(await screen.findByRole("heading", { name: "Operational Logs" })).toBeInTheDocument()
    await expectLogRequest(fetchSpy.mock.calls, "page=2&include_filter_schema=true")
    expect(screen.getByRole("button", { name: "+ Add filter" })).toBeInTheDocument()
  })

  it("renders disabled and empty states", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        logsPayload({
          enabled: false,
          logs: [],
          error: { code: "operational_log_indexing_disabled", message: "Operational log indexing is disabled for this instance." }
        })
      )
    )

    renderRoute(<AdminOperationalLogs />)

    expect(await screen.findByText("Operational log indexing is disabled for this instance.")).toBeInTheDocument()
  })

  it("renders empty state when enabled with no rows", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(logsPayload({ logs: [] })))

    renderRoute(<AdminOperationalLogs />)

    expect(await screen.findByText("No operational logs match these filters.")).toBeInTheDocument()
  })

  it("renders loading and error states", async () => {
    vi.spyOn(window, "fetch").mockRejectedValue(new Error("network down"))

    renderRoute(<AdminOperationalLogs />)

    expect(screen.getByText("Loading operational logs...")).toBeInTheDocument()
    expect(await screen.findByText("Unable to load operational logs.")).toBeInTheDocument()
  })

  it("dedupes job_class from context and only shows per-row revision when scope is all", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        logsPayload({
          revision_scope: "all",
          logs: [
            {
              id: 11,
              occurred_at: "2026-08-05T10:05:00Z",
              level: "info",
              role: "worker",
              hostname: "worker-b",
              app_revision: "0123456789ab",
              pid: 456,
              source: "run_job",
              job_id: null,
              workflow_id: null,
              run_id: null,
              request_id: null,
              message: "RunJob",
              context: { job_class: "RunJob", queue: "runs" }
            }
          ]
        })
      )
    )

    renderRoute(<AdminOperationalLogs />)

    const table = await screen.findByRole("table")
    expect(within(table).getByText("0123456789ab")).toBeInTheDocument()
    expect(within(table).getByText("queue=runs")).toBeInTheDocument()
    expect(within(table).queryByText(/job_class=/)).not.toBeInTheDocument()
  })
})

async function expectLogRequest(calls: Parameters<typeof fetch>[], search: string) {
  const expected = Object.fromEntries(new URLSearchParams(search))
  return waitFor(() => {
    const requests = calls.map(([path, options]) => {
      const url = new URL(String(path), window.location.origin)
      return { path: url.pathname, params: Object.fromEntries(url.searchParams), credentials: options?.credentials }
    })
    expect(requests).toContainEqual({
      path: "/api/v1/app/admin/operational_logs",
      params: expect.objectContaining(expected),
      credentials: "same-origin"
    })
    return requests
  })
}

function renderRoute(children: ReactNode, initialEntry = "/app-shell/admin/operational_logs") {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={[initialEntry]}>
        <Routes>
          <Route path="/app-shell/admin/operational_logs" element={children} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function logsPayload(overrides: Partial<OperationalLogsPayload> = {}) {
  return { ...logsPayloadBase(), ...overrides }
}

function logsPayloadBase(): OperationalLogsPayload {
  return {
    enabled: true,
    retention_seconds: 21600,
    current_revision: "abcdef1234567890",
    revision_scope: "current",
    filters: {
      query: null,
      since: "2026-08-05T09:00:00Z",
      until: null,
      level: null,
      role: null,
      hostname: null
    },
    pagination: {
      page: 1,
      per_page: 50,
      has_next_page: true,
      has_previous_page: false,
      next_page: 2,
      previous_page: null
    },
    logs: [
      {
        id: 10,
        occurred_at: "2026-08-05T10:00:00Z",
        level: "error",
        role: "worker",
        hostname: "worker-a",
        app_revision: "abcdef1234567890",
        pid: 123,
        source: "active_job",
        job_id: 331,
        workflow_id: 200,
        run_id: 892,
        request_id: "req-1",
        message: "failed token=[REDACTED] migration",
        context: { path: "/jobs", api_key: "api_key=[REDACTED]" }
      }
    ]
  }
}
