import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { jsonResponse } from "../testSupport"
import type { PermissionRequestsPayload } from "../api/permissionRequests"
import { PermissionInboxDrawer } from "./PermissionInboxDrawer"

describe("PermissionInboxDrawer", () => {
  let inbox: PermissionRequestsPayload
  beforeEach(() => {
    inbox = {
      requests: [],
      summary: { pending_count: 0, blocked_agent_count: 0 },
      pagination: { page: 1, per_page: 50, total: 0, total_pages: 0 }
    }
    vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
      const path = String(url).split("?")[0]
      if (path === "/api/v1/app/permission_requests/count") return jsonResponse({ summary: inbox.summary })
      if (path === "/api/v1/app/permission_requests") return jsonResponse(inbox)
      if (path === "/api/v1/app/permission_requests/12") return jsonResponse({ request: inbox.requests[0] })
      if (path === "/api/v1/app/permission_requests/12/decide" && JSON.parse(String(init?.body)).decision === "denied") {
        const request = { ...inbox.requests[0], state: "rejected", actionable: false, checkpoint_state: "denied" }
        inbox.requests = []
        inbox.summary = { pending_count: 0, blocked_agent_count: 0 }
        return jsonResponse({ request })
      }
      return jsonResponse({})
    })
  })
  afterEach(() => {
    vi.restoreAllMocks()
    vi.useRealTimers()
  })

  it("renders the open drawer in a body portal above the app chrome", async () => {
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const { container } = render(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <PermissionInboxDrawer />
        </MemoryRouter>
      </QueryClientProvider>
    )
    fireEvent.click(screen.getByRole("button", { name: "Open approval inbox" }))
    const drawer = await screen.findByRole("complementary")
    expect(drawer.parentElement).toBe(document.body)
    expect(container.contains(drawer)).toBe(false)
    expect(drawer.className).toContain("z-50")
  })

  it("shows plain-English context on compact request cards", async () => {
    inbox = {
      requests: [
        {
          presentation: { statement: "Publish the release note", agent: "Release agent", scope: "Release channel", consequences: ["send a message"] },
          id: 12,
          state: "pending",
          actionable: true,
          purpose: "Publish the release note",
          requested_by: "agent",
          runtime_role: "implementer",
          created_at: "2026-11-02T00:00:00Z",
          checkpoint_state: "waiting",
          non_actionable_reason: null,
          origin: { type: "Job", id: 42, label: "JOB-42" },
          subject: { type: "User", id: 1, label: "Release agent" },
          repository: null,
          items: [
            {
              id: 3,
              kind: "operation",
              state: "pending",
              capability: "communication.chat@v1",
              operation: "send@v1",
              resource_type: "job",
              resource_scope: { job_id: 42 },
              arguments: { channel: "release", message: "Drawer must show this argument" },
              effects: ["communication"],
              risk: "medium",
              purpose: "Announce completion",
              policy_chain: [],
              decisive_rule: { source: "role_default", policy: "ask" },
              requested_durations: ["invocation"],
              selected_duration: null,
              decision_reason: null,
              decided_at: null
            }
          ]
        }
      ],
      summary: { pending_count: 1, blocked_agent_count: 1 },
      pagination: { page: 1, per_page: 50, total: 1, total_pages: 1 }
    }
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <PermissionInboxDrawer />
        </MemoryRouter>
      </QueryClientProvider>
    )

    const control = await screen.findByRole("button", { name: "Approvals, 1 pending; 1 blocked agent waiting for your decision" })
    expect(control).toHaveAttribute("data-blocked", "true")
    expect(screen.getByTestId("approval-waiting-halo")).toHaveClass(
      "motion-safe:animate-approval-waiting-halo",
      "motion-reduce:ring-2",
      "motion-reduce:ring-warning-border"
    )
    fireEvent.click(control)

    expect(await screen.findByText("Release channel")).toBeInTheDocument()
    // Arguments and capability names exist only inside the collapsed Technical details.
    const card = screen.getByTestId("permission-request-12")
    expect((within(card).getByTestId("permission-technical-details") as HTMLDetailsElement).open).toBe(false)
    const visible = card.cloneNode(true) as HTMLElement
    visible.querySelector("details")?.remove()
    expect(visible.textContent).not.toMatch(/Drawer must show this argument|Arguments|communication\.chat|send@v1|role_default|\{/)
    vi.mocked(api.fetchPermissionRequests).mockResolvedValue({
      requests: [],
      summary: { pending_count: 0, blocked_agent_count: 0 },
      pagination: { page: 1, per_page: 50, total: 1, total_pages: 1 }
    })
    vi.mocked(api.fetchPermissionRequestCount).mockResolvedValue({ summary: { pending_count: 0, blocked_agent_count: 0 } })
    fireEvent.click(screen.getByRole("button", { name: "Deny" }))
    await waitFor(() => expect(screen.queryByTestId("approval-waiting-halo")).not.toBeInTheDocument())
  })

  it("has no waiting halo when no agent is blocked", async () => {
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <PermissionInboxDrawer />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByRole("button", { name: "Open approval inbox" })).toHaveAttribute("data-blocked", "false")
    expect(screen.queryByTestId("approval-waiting-halo")).not.toBeInTheDocument()
  })

  it("refreshes empty compact cards when the polled count reports pending requests", async () => {
    const empty: PermissionRequestsPayload = {
      requests: [],
      summary: { pending_count: 0, blocked_agent_count: 0 },
      pagination: { page: 1, per_page: 5, total: 0, total_pages: 0 }
    }
    const pending = Array.from({ length: 5 }, (_, index) => ({
      presentation: { statement: `Approve deployment ${index + 1}` },
      id: 18 + index,
      state: "pending",
      actionable: true,
      purpose: `Approve deployment ${index + 1}`,
      requested_by: "agent",
      runtime_role: "implementer",
      created_at: "2026-11-02T00:00:00Z",
      checkpoint_state: null,
      non_actionable_reason: null,
      origin: null,
      subject: null,
      repository: null,
      items: []
    }))
    inbox = empty
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <PermissionInboxDrawer />
        </MemoryRouter>
      </QueryClientProvider>
    )
    await screen.findByRole("button", { name: "Open approval inbox" })

    const summaryKey = ["permission_requests", "summary"]
    await waitFor(() => expect(client.getQueryData(summaryKey)).toEqual(empty))
    inbox = {
      requests: pending,
      summary: { pending_count: 8, blocked_agent_count: 0 },
      pagination: { page: 1, per_page: 5, total: 8, total_pages: 2 }
    }
    act(() => {
      client.setQueryData(["permission_requests", "count"], { summary: inbox.summary })
    })

    const control = await screen.findByRole("button", { name: "Approvals, 8 pending" })
    await waitFor(() => expect(client.getQueryData(summaryKey)).toMatchObject({ requests: pending }))
    fireEvent.click(control)
    for (const request of pending) expect(await screen.findByText(`Allow: ${request.purpose}?`)).toBeVisible()
  })

  it("stops the newly-blocked ping after one pulse and immediately on resolution", async () => {
    const empty: PermissionRequestsPayload = {
      requests: [],
      summary: { pending_count: 0, blocked_agent_count: 0 },
      pagination: { page: 1, per_page: 50, total: 0, total_pages: 0 }
    }
    inbox = empty
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <PermissionInboxDrawer />
        </MemoryRouter>
      </QueryClientProvider>
    )
    await screen.findByRole("button", { name: "Open approval inbox" })
    vi.useFakeTimers()

    act(() => {
      client.setQueryData(["permission_requests", "count"], { summary: { pending_count: 1, blocked_agent_count: 1 } })
      vi.advanceTimersByTime(0)
    })
    expect(screen.getByTestId("approval-newly-blocked-ping")).toBeInTheDocument()

    act(() => vi.advanceTimersByTime(1_000))
    expect(screen.queryByTestId("approval-newly-blocked-ping")).not.toBeInTheDocument()

    act(() => {
      client.setQueryData(["permission_requests", "count"], { summary: empty.summary })
      vi.advanceTimersByTime(0)
    })
    act(() => {
      client.setQueryData(["permission_requests", "count"], { summary: { pending_count: 1, blocked_agent_count: 1 } })
      vi.advanceTimersByTime(0)
    })
    expect(screen.getByTestId("approval-newly-blocked-ping")).toBeInTheDocument()

    act(() => {
      client.setQueryData(["permission_requests", "count"], { summary: empty.summary })
      vi.advanceTimersByTime(0)
    })
    expect(screen.queryByTestId("approval-newly-blocked-ping")).not.toBeInTheDocument()
  })
})
