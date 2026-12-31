import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import type { PermissionRequestsPayload } from "../api/permissionRequests"
import { jsonResponse } from "../testSupport"
import { PermissionInboxRoute } from "./PermissionInbox"

const request = {
  presentation: {
    statement: "Send a message to another chat",
    agent: "Release agent",
    origin: "Job: Ship 1.0",
    scope: "Chat Release room",
    consequences: ["send a message"],
    why_approval_required: "Your settings require your approval before an agent does this.",
    requested_durations: ["This one time"]
  },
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
      arguments: { channel: "release" },
      effects: ["communication"],
      risk: "medium",
      purpose: "Announce completion",
      policy_chain: [],
      decisive_rule: { source: "role_default", policy: "ask" },
      requested_durations: ["invocation", "job"],
      selected_duration: null,
      decision_reason: null,
      decided_at: null
    }
  ]
}

describe("PermissionInboxRoute", () => {
  afterEach(() => vi.restoreAllMocks())

  function mockInbox(payload: PermissionRequestsPayload) {
    return vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      if (init?.method === "POST" && String(input).endsWith("/batch_decide")) return jsonResponse({ requests: [] })
      if (init?.method === "POST") return jsonResponse({ request: { ...request, state: "confirmed" } })
      return jsonResponse(payload)
    })
  }

  it("shows plain-English context and approves the selected compatible duration", async () => {
    const fetchSpy = mockInbox({
      requests: [request],
      summary: { pending_count: 1, blocked_agent_count: 1 },
      pagination: { page: 1, per_page: 50, total: 1, total_pages: 1 }
    })
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/permissions/inbox"]}>
          <PermissionInboxRoute />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByRole("heading", { name: "Allow: Send a message to another chat?" })).toBeInTheDocument()
    expect(screen.getByText("Release agent · Job: Ship 1.0")).toBeInTheDocument()
    expect(screen.getByText("Chat Release room")).toBeInTheDocument()
    expect(screen.getByText("Why is approval required?")).toBeInTheDocument()
    for (const metadata of screen.queryAllByText(/communication\.chat|send@v1|job_id|\{|"|role_default/)) {
      expect(metadata).not.toBeVisible()
    }
    fireEvent.change(screen.getByLabelText("Authority duration"), { target: { value: "job" } })
    fireEvent.click(screen.getByRole("button", { name: "Approve" }))
    await waitFor(() => {
      const decision = fetchSpy.mock.calls.find(([url, init]) => url === "/api/v1/app/permission_requests/12/decide" && init?.method === "POST")
      expect(JSON.parse(String(decision?.[1]?.body))).toMatchObject({ decision: "approved", duration: "job" })
    })
  })

  it("submits the reviewed IDs only and refreshes a stale group", async () => {
    const members = [request, { ...request, id: 13, items: [{ ...request.items[0], id: 4, arguments: { channel: "other" } }] }].map((member) => ({
      ...member,
      executable: true,
      items: member.items.map((item) => ({ ...item, effects: ["local_read"], smart_option: null }))
    }))
    const group = { members, snapshot: "reviewed", origin_count: 1 }
    const pagination = { page: 1, per_page: 50, total: 1, total_pages: 1 }
    const summary = { pending_count: 1, raw_pending_count: 2, blocked_agent_count: 2 }
    let current: PermissionRequestsPayload = { requests: [{ ...members[0], group }], summary, pagination } as never
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      if (init?.method === "POST" && String(input).endsWith("/batch_decide")) {
        current = { requests: [members[1]], pagination, summary: { ...summary, raw_pending_count: 1, blocked_agent_count: 1 } } as never
        return jsonResponse({ error: { code: "stale_group" } }, 409)
      }
      return jsonResponse(current)
    })
    render(
      <QueryClientProvider client={new QueryClient()}>
        <MemoryRouter>
          <PermissionInboxRoute />
        </MemoryRouter>
      </QueryClientProvider>
    )
    fireEvent.click(await screen.findByRole("button", { name: /2 requests/ }))
    expect(screen.getByText('"other"')).toBeVisible()
    expect(screen.queryByRole("checkbox")).toBeNull()
    fireEvent.click(screen.getByRole("button", { name: "Deny all 2" }))
    await waitFor(() => expect(screen.queryByRole("button", { name: "Deny all 2" })).toBeNull())
    const batch = fetchSpy.mock.calls.find(([url, init]) => String(url).endsWith("/batch_decide") && init?.method === "POST")
    expect(JSON.parse(String(batch?.[1]?.body))).toMatchObject({ request_ids: [12, 13], decision: "denied", snapshot: "reviewed" })
    expect(screen.getByTestId("permission-request-13")).toBeVisible()
  })

  it("batches selected requests using only a shared duration", async () => {
    const second = { ...request, id: 13, purpose: "Second request", items: [{ ...request.items[0], id: 4, requested_durations: ["job"] }] }
    const fetchSpy = mockInbox({
      requests: [request, second],
      summary: { pending_count: 2, blocked_agent_count: 2 },
      pagination: { page: 1, per_page: 50, total: 2, total_pages: 1 }
    })
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/permissions/inbox"]}>
          <PermissionInboxRoute />
        </MemoryRouter>
      </QueryClientProvider>
    )

    const first = await screen.findByLabelText("Select request: Publish the release note")
    const individualDurations = screen.getAllByLabelText("Authority duration")
    fireEvent.click(first)
    fireEvent.click(screen.getByLabelText("Select request: Second request"))
    const shared = screen.getAllByLabelText("Authority duration").find((field) => !individualDurations.includes(field))
    expect(shared).toHaveValue("job")
    fireEvent.click(screen.getByRole("button", { name: "Approve selected" }))
    await waitFor(() => {
      const decision = fetchSpy.mock.calls.find(([url, init]) => url === "/api/v1/app/permission_requests/batch_decide" && init?.method === "POST")
      expect(JSON.parse(String(decision?.[1]?.body))).toMatchObject({ request_ids: [12, 13], decision: "approved", duration: "job" })
    })
  })

  it("keeps a pending request read-only when it is not actionable by the viewer", async () => {
    mockInbox({
      requests: [{ ...request, actionable: false }],
      summary: { pending_count: 1, blocked_agent_count: 1 },
      pagination: { page: 1, per_page: 50, total: 1, total_pages: 1 }
    })
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/permissions/inbox"]}>
          <PermissionInboxRoute />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByRole("heading", { name: "Allow: Send a message to another chat?" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Approve" })).not.toBeInTheDocument()
    expect(screen.queryByLabelText("Select request: Publish the release note")).not.toBeInTheDocument()
  })

  it("preserves the app-shell prefix in pagination links", async () => {
    mockInbox({
      requests: [request],
      summary: { pending_count: 1, blocked_agent_count: 1 },
      pagination: { page: 1, per_page: 50, total: 51, total_pages: 2 }
    })
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/app-shell/permissions/inbox"]}>
          <PermissionInboxRoute />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByRole("link", { name: "Next" })).toHaveAttribute("href", "/app-shell/permissions/inbox?page=2")
  })

  it("sends the encoded filter to the server and offers labeled choices from the response", async () => {
    const tree = { and: [{ field: "action", op: "is_one_of", value: ["communication.chat/send@v1"] }] }
    const q = btoa(JSON.stringify(tree)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
    const fetchSpy = mockInbox({
      requests: [request],
      filter_options: {
        state: [{ value: "pending", label: "Pending" }],
        subject: [{ value: "User:1", label: "Release agent" }],
        action: [{ value: "communication.chat/send@v1", label: "Send a message to another chat" }],
        effect: [{ value: "communication", label: "send a message" }],
        origin_type: [{ value: "Job", label: "Job" }]
      },
      summary: { pending_count: 1, blocked_agent_count: 1 },
      pagination: { page: 2, per_page: 50, total: 120, total_pages: 3 }
    })
    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter initialEntries={[`/permissions/inbox?page=2&q=${q}`]}>
          <PermissionInboxRoute />
        </MemoryRouter>
      </QueryClientProvider>
    )

    await screen.findByText("Page 2 of 3")
    const list = fetchSpy.mock.calls.find(([url]) => String(url).startsWith("/api/v1/app/permission_requests?"))
    const params = new URL(String(list?.[0]), window.location.origin).searchParams
    expect(params.get("page")).toBe("2")
    expect(params.get("q")).toBe(q)
    expect(screen.getByRole("link", { name: "Next" }).getAttribute("href")).toContain(`q=${q}`)
    expect(screen.getByRole("link", { name: "Previous" }).getAttribute("href")).toContain(`q=${q}`)
  })
})
