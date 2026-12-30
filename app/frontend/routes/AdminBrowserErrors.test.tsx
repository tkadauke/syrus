import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { jsonResponse } from "../testSupport"
import { AdminBrowserErrors } from "./AdminBrowserErrors"

function renderRoute() {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={["/admin/browser_errors"]}>
        <Routes>
          <Route element={<AdminBrowserErrors />} path="/admin/browser_errors" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("AdminBrowserErrors", () => {
  afterEach(() => vi.restoreAllMocks())

  it("renders dashboard-style filter chips for browser error searches", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        current_revision: "abc123",
        revision_scope: "current",
        filters: {},
        timeline: [],
        pagination: {
          page: 1,
          per_page: 50,
          has_next_page: false,
          has_previous_page: false,
          next_page: null,
          previous_page: null
        },
        events: [browserErrorEvent()]
      })
    )

    renderRoute()

    expect(await screen.findByRole("heading", { name: "Browser errors" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Since is 24h" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Revision is Current SHA" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Per page is 50" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "+ Add filter" })).toBeInTheDocument()
    expect(await screen.findByText("undefined is not an object")).toBeInTheDocument()
    expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/admin/browser_errors", expect.anything())
  })

  it("sorts by a clicked column header and reverses direction on a second click", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        current_revision: "abc123",
        revision_scope: "current",
        filters: {},
        timeline: [],
        pagination: {
          page: 1,
          per_page: 50,
          has_next_page: false,
          has_previous_page: false,
          next_page: null,
          previous_page: null
        },
        events: [browserErrorEvent()]
      })
    )

    renderRoute()
    await screen.findByText("undefined is not an object")

    fireEvent.click(screen.getByRole("button", { name: /Path/i }))

    await waitFor(() => {
      const requests = fetchSpy.mock.calls.map(([input]) => Object.fromEntries(new URL(String(input), window.location.origin).searchParams))
      expect(requests).toContainEqual(expect.objectContaining({ sort: "path", direction: "asc" }))
    })

    fireEvent.click(screen.getByRole("button", { name: /Path/i }))

    await waitFor(() => {
      const requests = fetchSpy.mock.calls.map(([input]) => Object.fromEntries(new URL(String(input), window.location.origin).searchParams))
      expect(requests).toContainEqual(expect.objectContaining({ sort: "path", direction: "desc" }))
    })
  })

  it("keeps expandable details working inside the shared table panel", async () => {
    vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      if (String(input).endsWith("/1"))
        return jsonResponse({
          stack: "TypeError: broken at App.tsx:12",
          component_stack: null,
          component_stack_unavailable_reason: "React did not supply a component stack",
          error_cause: { name: "ChunkError" },
          last_interaction: { event_type: "click", target: { tag: "button" } },
          resource_timings: [{ name: "/assets/lazy.js", duration_ms: 450 }],
          correlation_id: "correlation-123",
          occurrence_count: 4,
          burst_duration_ms: 19_000,
          last_occurred_at: "2026-08-17T20:46:54Z",
          recoverable: true,
          recent_api_requests: [],
          recent_errors: [],
          viewport: {},
          feature_flags: {},
          metadata: {
            resource_path: "/assets/spa-entry.js",
            last_completed_milestone: "shell_loaded",
            browser_online: "false",
            service_worker_controlled: "true",
            resource_timing: { response_status: "503", transfer_classification: "network" }
          },
          route_params: {},
          url: null,
          user_agent: null
        })
      return jsonResponse({
        current_revision: "abc123",
        revision_scope: "current",
        filters: {},
        timeline: [],
        pagination: {
          page: 1,
          per_page: 50,
          has_next_page: false,
          has_previous_page: false,
          next_page: null,
          previous_page: null
        },
        events: [browserErrorEvent()]
      })
    })

    renderRoute()
    await screen.findByText("undefined is not an object")

    fireEvent.click(screen.getByRole("button", { name: "Details" }))

    expect(await screen.findByText("TypeError: broken at App.tsx:12")).toBeInTheDocument()
    expect(screen.getByText("React did not supply a component stack")).toBeInTheDocument()
    expect(screen.getByText(/ChunkError/)).toBeInTheDocument()
    expect(screen.getByText(/lazy\.js/)).toBeInTheDocument()
    expect(screen.getByText(/correlation-123/)).toBeInTheDocument()
    expect(screen.getByText(/spa-entry\.js/)).toBeInTheDocument()
    expect(screen.getByText(/shell_loaded/)).toBeInTheDocument()
    expect(screen.getByText(/transfer_classification/)).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Hide" })).toBeInTheDocument()
  })
})

function browserErrorEvent(overrides: Record<string, unknown> = {}) {
  return {
    id: 1,
    occurred_at: "2026-08-17T20:46:35Z",
    app_revision: "abc123",
    fingerprint: "fp",
    name: "TypeError",
    message: "undefined is not an object",
    stack: null,
    component_stack: null,
    url: "https://syrus.example/jobs/3188",
    path: "/jobs/3188",
    route_id: "job",
    route_params: {},
    trace_id: null,
    correlation_id: null,
    occurrence_count: 1,
    burst_duration_ms: 0,
    last_occurred_at: "2026-08-17T20:46:35Z",
    user_agent: "Safari",
    viewport: {},
    feature_flags: {},
    recent_api_requests: [],
    recent_errors: [],
    metadata: {},
    actions: [],
    user: { id: 1, display_name: "Thomas", email_address: "thomas@example.com" },
    ...overrides
  }
}
