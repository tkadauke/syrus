import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { jsonResponse } from "../testSupport"
import { AdminMcpToolUsage } from "./AdminMcpToolUsage"

function usageFilters(calls: Parameters<typeof fetch>[]) {
  return calls
    .map(([input]) => new URL(String(input), window.location.origin))
    .filter((url) => url.pathname === "/api/v1/app/admin/mcp_tool_usage")
    .map((url) => Object.fromEntries(url.searchParams))
}

function renderRoute(initialEntry = "/admin/mcp_tool_usage") {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={[initialEntry]}>
        <Routes>
          <Route element={<AdminMcpToolUsage />} path="/admin/mcp_tool_usage" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function payload() {
  return {
    window: { start: "2026-08-14T00:00:00Z", end: "2026-08-21T00:00:00Z" },
    surface: "all",
    filters: { tool_name: null, server_name: null },
    totals: { calls: 10, errors: 2 },
    top_tools: [
      { tool_name: "read_live_state", server_name: "syrus-mcp-sidecar", calls: 6, errors: 1, error_rate: 0.1667 }
    ],
    error_rates: [
      { tool_name: "repo_info", server_name: "syrus-chat-sidecar", calls: 4, errors: 2, error_rate: 0.5 }
    ],
    surface_breakdown: [
      { surface: "workflow", calls: 6, errors: 1, error_rate: 0.1667 },
      { surface: "chat", calls: 4, errors: 2, error_rate: 0.5 }
    ],
    provider_breakdown: [
      { provider: "claude", calls: 10, errors: 2, error_rate: 0.2 }
    ],
    server_breakdown: [
      { server_name: "syrus-mcp-sidecar", calls: 6, errors: 1, error_rate: 0.1667 },
      { server_name: "syrus-chat-sidecar", calls: 4, errors: 2, error_rate: 0.5 }
    ],
    sidecar_mode_breakdown: [
      { sidecar_mode: "stdio", calls: 10, errors: 2, error_rate: 0.2 }
    ],
    authority_breakdown: [
      { authority: "workspace", calls: 6, errors: 1, error_rate: 0.1667 },
      { authority: "operator_host", calls: 4, errors: 1, error_rate: 0.25 }
    ],
    unused_advertised_tools: ["submit_summary"],
    custom_card_gaps: {
      ranked_gaps: [
        {
          tool_name: "repo_info",
          calls: 4,
          errors: 2,
          error_rate: 0.5,
          result_bytes: 2048,
          last_used_at: "2026-08-20T12:00:00Z",
          server_names: ["syrus-chat-sidecar"],
          owner_type: "core",
          owner_name: "core",
          recommendation_target: "core",
          card_status: "missing",
          recommendation: "custom_card_next"
        }
      ],
      high_volume_without_custom_card: [],
      high_error_with_weak_or_no_custom_card: [],
      unused_advertised_tools: [],
      unclassified_advertised_tools: []
    },
    recent_calls: [
      {
        id: 1,
        occurred_at: "2026-08-20T12:00:00Z",
        surface: "workflow",
        provider: "claude",
        tool_name: "read_live_state",
        server_name: "syrus-mcp-sidecar",
        status: "completed",
        error: false,
        error_class: null,
        error_message_summary: null,
        sidecar_mode: "stdio",
        daemon_worker_id: null,
        authority: "workspace",
        job_id: 42,
        job_path: "/jobs/42",
        workflow_id: 7,
        workflow_path: "/jobs/42?tab=workflows#workflow-7",
        run_id: 99,
        run_path: "/admin/runs/99/transcript",
        chat_session_id: null,
        chat_path: null
      }
    ],
    startup_timing: {
      window: { start: "2026-08-14T00:00:00Z", end: "2026-08-21T00:00:00Z" },
      filters: { provider: null, server_name: null },
      phase_latency: [
        { phase: "agent_process_spawn", count: 3, avg_ms: 0, p50_ms: 0, p95_ms: 0, max_ms: 0 },
        { phase: "first_assistant_message", count: 3, avg_ms: 1500, p50_ms: 1400, p95_ms: 2100, max_ms: 2200 }
      ],
      turns_observed: 3,
      stalled_turns: 1
    }
  }
}

describe("AdminMcpToolUsage", () => {
  afterEach(() => vi.restoreAllMocks())

  it("renders usage totals, breakdowns, unused tools, and linked recent calls", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse(payload()))

    renderRoute()

    expect(await screen.findByRole("heading", { name: "MCP tool usage" })).toBeInTheDocument()
    expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/admin/mcp_tool_usage", expect.anything())

    expect((await screen.findAllByText("read_live_state")).length).toBeGreaterThan(0)
    expect(screen.getAllByText("repo_info").length).toBeGreaterThan(0)
    expect(screen.getByText("operator_host")).toBeInTheDocument()
    expect(screen.getByText("submit_summary")).toBeInTheDocument()
    expect(screen.getByText("Custom card gap ranking")).toBeInTheDocument()
    expect(screen.getByText("2.0 KB")).toBeInTheDocument()
    expect(screen.getByText("custom card next")).toBeInTheDocument()

    const jobLink = screen.getByRole("link", { name: "JOB-42" })
    expect(jobLink).toHaveAttribute("href", "/jobs/42")
    expect(screen.getByRole("link", { name: "Run #99" })).toHaveAttribute("href", "/admin/runs/99/transcript")

    expect(screen.getByText("MCP startup lifecycle")).toBeInTheDocument()
    expect(screen.getByText("agent process spawn")).toBeInTheDocument()
    expect(screen.getByText("1500 ms")).toBeInTheDocument()
  })

  it("re-fetches with a since parameter when the window preset changes", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse(payload()))

    renderRoute()
    await screen.findByRole("heading", { name: "MCP tool usage" })

    fireEvent.click(screen.getByRole("button", { name: "Window is Last 7 days" }))
    fireEvent.change(screen.getByLabelText("Value"), { target: { value: "30d" } })

    await waitFor(() => {
      expect(usageFilters(fetchSpy.mock.calls)).toContainEqual(expect.objectContaining({ window_preset: "30d", since: expect.any(String) }))
    })
  })

  it("reads the surface filter from shared FilterBar URL params", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse(payload()))

    renderRoute("/admin/mcp_tool_usage?surface=chat")
    await screen.findByRole("heading", { name: "MCP tool usage" })

    expect(screen.getByRole("button", { name: "Surface is Chat" })).toBeInTheDocument()
    await waitFor(() => {
      expect(usageFilters(fetchSpy.mock.calls)).toContainEqual(expect.objectContaining({ surface: "chat" }))
    })
  })

  it("reads exact tool and server filters from shared FilterBar URL params", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse(payload()))

    renderRoute("/admin/mcp_tool_usage?tool_name=browser_navigate&server_name=syrus-mcp-sidecar")
    await screen.findByRole("heading", { name: "MCP tool usage" })

    expect(screen.getByRole("button", { name: "Tool is browser_navigate" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Server is syrus-mcp-sidecar" })).toBeInTheDocument()
    await waitFor(() => {
      expect(usageFilters(fetchSpy.mock.calls)).toContainEqual(expect.objectContaining({ tool_name: "browser_navigate", server_name: "syrus-mcp-sidecar" }))
    })
  })

  it("reads the daemon worker filter from shared FilterBar URL params", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse(payload()))

    renderRoute("/admin/mcp_tool_usage?daemon_worker_id=worker-a")
    await screen.findByRole("heading", { name: "MCP tool usage" })

    expect(screen.getByRole("button", { name: "Daemon worker is worker-a" })).toBeInTheDocument()
    await waitFor(() => {
      expect(usageFilters(fetchSpy.mock.calls)).toContainEqual(expect.objectContaining({ daemon_worker_id: "worker-a" }))
    })
  })
})
