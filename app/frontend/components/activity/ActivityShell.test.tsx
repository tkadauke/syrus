import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { useState } from "react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import * as permissionApi from "../../api/permissionRequests"
import * as notificationApi from "../../api/notifications"
import * as questionApi from "../../api/agentQuestions"
import { setSlugReferenceRegistryForTests } from "../../lib/slugReferenceRegistry"
import { Modal } from "../Modal"
import { NotificationsBell } from "../Notifications"
import { PermissionInboxDrawer } from "../PermissionInboxDrawer"
import { QuestionInboxDrawer } from "../QuestionInboxDrawer"
import { ActivityProvider } from "./ActivityProvider"

vi.mock("../../api/permissionRequests", async () => {
  const actual = await vi.importActual<typeof import("../../api/permissionRequests")>("../../api/permissionRequests")
  return { ...actual, fetchPermissionRequests: vi.fn(), decidePermissionRequest: vi.fn() }
})
vi.mock("../../api/notifications", async () => {
  const actual = await vi.importActual<typeof import("../../api/notifications")>("../../api/notifications")
  return { ...actual, fetchNotifications: vi.fn(), markNotificationRead: vi.fn(), markAllNotificationsRead: vi.fn() }
})
vi.mock("../../api/agentQuestions", async () => {
  const actual = await vi.importActual<typeof import("../../api/agentQuestions")>("../../api/agentQuestions")
  return { ...actual, fetchOpenAgentQuestions: vi.fn() }
})

type Listener = (event: { matches: boolean }) => void
let mobile = true
const listeners = new Set<Listener>()

function setMobile(value: boolean) {
  mobile = value
  act(() => listeners.forEach((listener) => listener({ matches: value })))
}

function request(id: number, purpose: string) {
  return {
    id,
    state: "pending" as const,
    actionable: true,
    purpose,
    requested_by: "agent",
    runtime_role: "implementer",
    created_at: "2026-11-02T00:00:00Z",
    checkpoint_state: "waiting",
    non_actionable_reason: null,
    origin: { type: "Job", id: 42, label: "JOB-42" },
    subject: { type: "User", id: 1, label: "Release agent" },
    repository: null,
    items: []
  }
}

function notification(id: number, body: string, read = false) {
  return {
    id,
    kind: "job_failed",
    body,
    read_at: read ? "2026-11-02T00:00:00Z" : null,
    pr_url: null,
    job_id: null,
    job_title: null,
    target_path: null,
    created_at: "2026-11-02T00:00:00Z"
  }
}

function mockData(approvals = [request(1, "Publish the release note"), request(2, "Delete the cache")]) {
  vi.mocked(permissionApi.fetchPermissionRequests).mockResolvedValue({
    requests: approvals,
    summary: { pending_count: approvals.length, blocked_agent_count: approvals.length },
    pagination: { page: 1, per_page: 50, total: approvals.length, total_pages: 1 }
  } as never)
  vi.mocked(notificationApi.fetchNotifications).mockResolvedValue({
    notifications: [notification(1, "Build failed"), notification(2, "PR merged", true)],
    unread_count: 1,
    pagination: { page: 1, per_page: 20, total: 2, total_pages: 1 }
  } as never)
  vi.mocked(questionApi.fetchOpenAgentQuestions).mockResolvedValue({
    questions: [
      {
        id: 8,
        job_id: 42,
        job_slug: "JOB-42",
        repository_path: "/repositories/8",
        epic: null,
        job_title: "Choose a path",
        repository_slug: "acme/widgets",
        asked_at: "2026-11-02T00:00:00Z",
        times_out_at: null,
        questions: [{ question: "Which path?", options: ["Safe"], multiple: false }],
        app_answer_path: "/answer",
        job_path: "/jobs/42"
      }
    ]
  } as never)
}

function renderChrome(extra?: React.ReactNode) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  const view = render(
    <QueryClientProvider client={client}>
      <MemoryRouter>
        <ActivityProvider>
          <PermissionInboxDrawer />
          <QuestionInboxDrawer />
          <NotificationsBell initialUnreadCount={1} prefix="" />
          {extra}
        </ActivityProvider>
      </MemoryRouter>
    </QueryClientProvider>
  )
  return { client, ...view }
}

describe("Activity shell", () => {
  beforeEach(() => {
    mobile = true
    listeners.clear()
    window.matchMedia = vi.fn().mockImplementation((query: string) => ({
      get matches() {
        return query.includes("max-width: 767px") ? mobile : query.includes("pointer: coarse")
      },
      addEventListener: (_: string, listener: Listener) => listeners.add(listener),
      removeEventListener: (_: string, listener: Listener) => listeners.delete(listener)
    })) as never
    mockData()
  })
  afterEach(() => {
    setSlugReferenceRegistryForTests(null)
    vi.restoreAllMocks()
    document.body.style.overflow = ""
    window.history.replaceState(null, "")
  })

  it("keeps the draft when tapping a description slug and leaves server redirects to the browser", async () => {
    setSlugReferenceRegistryForTests([
      {
        prefix: "JOB",
        type: "job",
        displayLabel: "Job",
        copyable: true,
        linkable: true,
        previewAvailable: true,
        linkifiesGeneratedText: true,
        hrefTemplate: "/jobs/JOB-:id",
        mobileInteractionHints: {},
        pluginPreviewComponent: null
      }
    ])
    const back = vi.spyOn(window.history, "back").mockImplementation(() => {})
    const { client } = renderChrome()
    client.setQueryData(["jobs", "42"], { job: { id: 42, issue_body: "See JOB-9 and [workflow](/s/WF-12)" } })
    client.setQueryData(["jobs", "9"], { job: { id: 9, state: "open", issue_title: "Related work" } })
    fireEvent.click(await screen.findByRole("button", { name: "Open questions: 1" }))
    const shell = within(await screen.findByRole("dialog", { name: "Activity" }))
    fireEvent.change(shell.getByRole("textbox"), { target: { value: "My draft" } })
    fireEvent.click(shell.getByRole("button", { name: "Show job description" }))
    fireEvent.click(await shell.findByRole("link", { name: "JOB-9" }))
    const actions = await shell.findByRole("dialog", { name: "Actions for JOB-9" })
    expect(within(actions).getByText("Related work")).toBeVisible()
    expect(back).not.toHaveBeenCalled()
    act(() => window.dispatchEvent(new PopStateEvent("popstate")))
    await waitFor(() => expect(actions).not.toBeInTheDocument())
    expect(shell.getByRole("textbox")).toHaveValue("My draft")

    // Observe the native click before suppressing jsdom's document navigation.
    const nativeClick = vi.fn((event: MouseEvent) => {
      const handled = event.defaultPrevented
      event.preventDefault()
      return handled
    })
    document.addEventListener("click", nativeClick, { once: true })
    fireEvent.click(shell.getByRole("link", { name: "workflow" }))
    expect(nativeClick).toHaveReturnedWith(false)
    expect(back).not.toHaveBeenCalled()
  })

  it("keeps question preview actions inside Activity and dismisses only the preview on Escape", async () => {
    const { client } = renderChrome()
    client.setQueryData(["jobs", "42"], { job: { id: 42, state: "open", issue_title: "Choose a path" } })
    fireEvent.click(await screen.findByRole("button", { name: "Open questions: 1" }))
    const shell = await screen.findByRole("dialog", { name: "Activity" })
    const preview = await within(shell).findByRole("button", { name: "Preview JOB-42" })
    fireEvent.keyDown(preview, { key: "Enter" })
    const actions = await within(shell).findByRole("dialog", { name: "Actions for JOB-42" })
    expect(actions.closest("[inert]")).toBeNull()
    expect(within(actions).getByRole("link", { name: "Open JOB-42" })).toHaveAttribute("href", "/jobs/42")
    fireEvent.keyDown(preview, { key: "Escape" })
    await waitFor(() => expect(actions).not.toBeInTheDocument())
    expect(shell).toBeVisible()
  })

  it("opens directly on Notifications from the bell and Approvals from the shield, with both badge counts", async () => {
    renderChrome()
    fireEvent.click(await screen.findByRole("button", { name: /^Notifications/ }))
    const shell = await screen.findByRole("dialog", { name: "Activity" })
    expect(within(shell).getByRole("tab", { name: /Notifications/ })).toHaveAttribute("aria-selected", "true")
    expect(await within(shell).findByText("Build failed")).toBeVisible()
    expect(within(shell).getByTestId("activity-count-notifications")).toHaveTextContent("1")
    expect(await within(shell).findByTestId("activity-count-approvals")).toHaveTextContent("2")
    expect(await within(shell).findByTestId("activity-count-questions")).toHaveTextContent("1")
    expect(screen.getAllByRole("dialog")).toHaveLength(1)
    expect(document.body.style.overflow).toBe("hidden")

    fireEvent.click(within(shell).getByRole("button", { name: "Close Activity" }))
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument())
    expect(document.body.style.overflow).toBe("")
  })

  it("opens on Approvals from the approval icon and switches tabs without a second overlay", async () => {
    renderChrome()
    fireEvent.click(await screen.findByRole("button", { name: /^Approvals/ }))
    const shell = await screen.findByRole("dialog", { name: "Activity" })
    expect(within(shell).getByRole("tab", { name: /Approvals/ })).toHaveAttribute("aria-selected", "true")
    expect(await within(shell).findByText(/Publish the release note/)).toBeVisible()

    fireEvent.click(within(shell).getByRole("tab", { name: /Notifications/ }))
    expect(within(shell).getByText("Build failed")).toBeVisible()
    expect(screen.getAllByRole("dialog")).toHaveLength(1)
  })

  it("keeps each tab's scroll position when switching", async () => {
    renderChrome()
    fireEvent.click(await screen.findByRole("button", { name: /^Approvals/ }))
    const shell = await screen.findByRole("dialog", { name: "Activity" })
    const approvalsPanel = within(shell).getByRole("tabpanel", { name: /Approvals/, hidden: true })
    approvalsPanel.scrollTop = 120
    fireEvent.click(within(shell).getByRole("tab", { name: /Notifications/ }))
    approvalsPanel.scrollTop = 0
    fireEvent.click(within(shell).getByRole("tab", { name: /Approvals/ }))
    expect(approvalsPanel.scrollTop).toBe(120)
  })

  it("supports arrow-key navigation between tabs", async () => {
    renderChrome()
    fireEvent.click(await screen.findByRole("button", { name: /^Notifications/ }))
    const shell = await screen.findByRole("dialog", { name: "Activity" })
    const first = within(shell).getByRole("tab", { name: /Notifications/ })
    fireEvent.keyDown(first, { key: "ArrowRight" })
    expect(within(shell).getByRole("tab", { name: /Approvals/ })).toHaveAttribute("aria-selected", "true")
    expect(within(shell).getByRole("tab", { name: /Approvals/ })).toHaveFocus()
  })

  it("closes on Escape and restores focus to the invoking control", async () => {
    renderChrome()
    const trigger = await screen.findByRole("button", { name: /^Approvals/ })
    trigger.focus()
    fireEvent.click(trigger)
    await screen.findByRole("dialog", { name: "Activity" })
    fireEvent.keyDown(document, { key: "Escape" })
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument())
    await waitFor(() => expect(trigger).toHaveFocus())
  })

  it("closes from the browser back gesture and pushes a single history entry", async () => {
    renderChrome()
    const push = vi.spyOn(window.history, "pushState")
    fireEvent.click(await screen.findByRole("button", { name: /^Notifications/ }))
    await screen.findByRole("dialog", { name: "Activity" })
    expect(push).toHaveBeenCalledTimes(1)
    act(() => window.dispatchEvent(new PopStateEvent("popstate")))
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument())
  })

  it("closes a nested dialog before Activity on Escape and on back", async () => {
    function NestedToggle() {
      const [open, setOpen] = useState(false)
      return (
        <>
          <button onClick={() => setOpen(true)} type="button">
            open nested
          </button>
          <Modal label="Customize rule" onClose={() => setOpen(false)} open={open}>
            <button type="button">inner</button>
          </Modal>
        </>
      )
    }
    renderChrome(<NestedToggle />)
    fireEvent.click(await screen.findByRole("button", { name: /^Approvals/ }))
    await screen.findByRole("dialog", { name: "Activity" })

    fireEvent.click(screen.getByText("open nested"))
    expect(screen.getByRole("dialog", { name: "Customize rule" })).toBeInTheDocument()
    fireEvent.keyDown(document, { key: "Escape" })
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "Customize rule" })).not.toBeInTheDocument())
    expect(screen.getByRole("dialog", { name: "Activity" })).toBeInTheDocument()

    fireEvent.click(screen.getByText("open nested"))
    act(() => window.dispatchEvent(new PopStateEvent("popstate")))
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "Customize rule" })).not.toBeInTheDocument())
    expect(screen.getByRole("dialog", { name: "Activity" })).toBeInTheDocument()

    act(() => window.dispatchEvent(new PopStateEvent("popstate")))
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "Activity" })).not.toBeInTheDocument())
  })

  it("pops its history entry before navigating so no dead overlay entry is left behind", async () => {
    const back = vi.spyOn(window.history, "back")
    renderChrome()
    fireEvent.click(await screen.findByRole("button", { name: /^Approvals/ }))
    const shell = await screen.findByRole("dialog", { name: "Activity" })
    fireEvent.click(await within(shell).findByRole("link", { name: "View all requests" }))
    expect(back).toHaveBeenCalledTimes(1)
    expect(screen.getByRole("dialog", { name: "Activity" })).toBeInTheDocument()
    act(() => window.dispatchEvent(new PopStateEvent("popstate")))
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "Activity" })).not.toBeInTheDocument())
  })

  it("marks a notification read from the Activity shell", async () => {
    vi.mocked(notificationApi.markNotificationRead).mockResolvedValue({ notification: notification(1, "Build failed", true), unread_count: 0 } as never)
    renderChrome()
    fireEvent.click(await screen.findByRole("button", { name: /^Notifications/ }))
    const shell = await screen.findByRole("dialog", { name: "Activity" })
    expect(await within(shell).findByTestId("activity-count-notifications")).toHaveTextContent("1")
    const row = (await within(shell).findByText("Build failed")).closest("[role], div") as HTMLElement
    fireEvent.click(row)
    await waitFor(() => expect(notificationApi.markNotificationRead).toHaveBeenCalledWith(1))
  })

  it("layers a nested modal above the shell and isolates later body portals", async () => {
    renderChrome()
    fireEvent.click(await screen.findByRole("button", { name: /^Approvals/ }))
    const shell = await screen.findByRole("dialog", { name: "Activity" })
    expect(shell).toHaveClass("z-50")
    const late = document.createElement("div")
    document.body.appendChild(late)
    await waitFor(() => expect(late).toHaveAttribute("inert"))
    const live = document.createElement("div")
    live.setAttribute("aria-live", "polite")
    document.body.appendChild(live)
    await Promise.resolve()
    expect(live).not.toHaveAttribute("inert")
    const modalView = render(
      <Modal label="Customize rule" onClose={() => undefined} open>
        <button type="button">inner</button>
      </Modal>
    )
    const modal = screen.getByRole("dialog", { name: "Customize rule" }).parentElement as HTMLElement
    expect(modal.className).toContain("z-50")
    // Equal z-index: the later body child (the modal) paints above the shell.
    expect(shell.compareDocumentPosition(modal) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    modalView.unmount()
    fireEvent.click(within(shell).getByRole("button", { name: "Close Activity" }))
    act(() => window.dispatchEvent(new PopStateEvent("popstate")))
    await waitFor(() => expect(late).not.toHaveAttribute("inert"))
    late.remove()
    live.remove()
  })

  it("closes when the viewport rotates to a desktop width", async () => {
    renderChrome()
    fireEvent.click(await screen.findByRole("button", { name: /^Notifications/ }))
    await screen.findByRole("dialog", { name: "Activity" })
    setMobile(false)
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "Activity" })).not.toBeInTheDocument())
  })

  it.each([true, false])("refreshes grouped reads and blocked indicators immediately on mobile=%s", async (isMobile) => {
    mobile = isMobile
    const members = Array.from({ length: 7 }, (_, index) => ({
      ...request(index + 1, "List chats"),
      executable: true,
      origin: { type: "ChatSession", id: (index % 2) + 1, label: index % 2 ? "Research" : "Main" },
      items: [
        {
          id: index + 20,
          kind: "operation",
          state: "pending",
          capability: "chats.read_shared",
          operation: "list",
          resource_type: "none",
          resource_scope: {},
          arguments: { page: index + 1 },
          effects: ["confidential_read"],
          risk: "medium",
          purpose: null,
          policy_chain: [],
          decisive_rule: {},
          requested_durations: ["invocation", "chat_session"],
          selected_duration: null,
          decision_reason: null,
          decided_at: null,
          smart_option: {
            kind: "allow_chat" as const,
            duration: "chat_session" as const,
            breadth: "tool" as const,
            digest: "review",
            draft: { duration: "chat_session", chat_session_id: (index % 2) + 1 },
            ceiling: {},
            summary: { allows: [], excludes: [] },
            context: { coworker: "Maya", operation: "list", repository: null, resource_scope_label: null, duration: "chat_session" }
          }
        }
      ]
    }))
    const before = { pending_count: 1, raw_pending_count: 7, blocked_agent_count: 2 }
    const after = { pending_count: 1, raw_pending_count: 3, blocked_agent_count: 1 }
    let remaining = members
    const currentSummary = () => {
      if (remaining === members) return before
      if (!remaining.length) return { pending_count: 0, raw_pending_count: 0, blocked_agent_count: 0 }
      return { ...after, raw_pending_count: remaining.length }
    }
    vi.mocked(permissionApi.decidePermissionRequest).mockImplementation(async (id) => {
      const approved = remaining.find((member) => member.id === id)!
      remaining = remaining.filter((member) => member.id !== id)
      return { request: { ...approved, state: "confirming" } }
    })
    vi.spyOn(permissionApi, "batchDecidePermissionRequests").mockImplementation(async (ids) => {
      const denied = remaining.filter((member) => ids.includes(member.id))
      remaining = remaining.filter((member) => !ids.includes(member.id))
      return { requests: denied.map((member) => ({ ...member, state: "rejected" })) }
    })
    vi.mocked(permissionApi.fetchPermissionRequests).mockImplementation(async () => {
      const group = {
        members: remaining,
        origin_count: new Set(remaining.map((member) => member.origin.id)).size,
        snapshot: remaining.map((member) => member.id).join("-")
      }
      const requests = remaining.length ? [{ ...remaining[0], group }] : []
      return { requests, summary: currentSummary(), pagination: { page: 1, per_page: 5, total: requests.length, total_pages: 1 } }
    })
    vi.spyOn(permissionApi, "fetchPermissionRequestCount").mockImplementation(async () => ({ summary: currentSummary() }))
    vi.spyOn(window, "fetch").mockImplementation(
      async () =>
        new Response(JSON.stringify({ preview: { valid: true, additional_matches: 3 } }), {
          headers: { "Content-Type": "application/json" }
        })
    )
    vi.spyOn(permissionApi, "smartDecidePermissionRequest").mockImplementation(async () => {
      remaining = members.filter((member) => member.origin.id === 2)
      return { request: { ...members[0], state: "confirming" }, additional_resolved: 3 }
    })
    const { client } = renderChrome()
    client.setQueryData(["permission_requests", "detail", 90], { request: members[0] })
    const trigger = await screen.findByRole("button", { name: /Approvals, 1 pending.*2 blocked/ })
    fireEvent.click(trigger)
    const panel = within(await screen.findByRole(isMobile ? "dialog" : "complementary"))
    const disclosure = await panel.findByRole("button", { name: "7 requests · 2 origins" })
    expect(disclosure).toHaveAttribute("aria-expanded", "false")
    fireEvent.click(disclosure)
    expect(disclosure).toHaveAttribute("aria-expanded", "true")
    expect(panel.getByRole("button", { name: "Allow all 7" })).toBeVisible()
    expect(panel.getByRole("button", { name: "Deny all 7" })).toBeVisible()
    const first = within(panel.getByTestId("permission-request-1"))
    expect(first.getByRole("button", { name: "Allow once" })).toBeVisible()
    fireEvent.change(first.getByLabelText("Remember this decision"), { target: { value: "chat_session:tool" } })
    expect(await first.findByText("Estimated additional matches: 3")).toBeVisible()
    expect(first.getByText(/Chat #1/)).toBeVisible()
    fireEvent.click(first.getByRole("button", { name: "Confirm" }))
    expect(await panel.findByText("Additional requests resolved: 3")).toBeVisible()
    const nextGroup = await panel.findByRole("button", { name: "3 requests · 1 origin" })
    expect(nextGroup).toBeVisible()
    expect(panel.queryByTestId("permission-request-1")).toBeNull()
    await waitFor(() => expect(trigger.getAttribute("aria-label")).toMatch(/Approvals, 1 pending.*1 blocked/))
    expect(client.getQueryData(["permission_requests", "count"])).toEqual({ summary: after })
    expect(client.getQueryState(["permission_requests", "detail", 90])?.isInvalidated).toBe(true)

    fireEvent.click(nextGroup)
    if (isMobile) {
      fireEvent.click(within(panel.getByTestId("permission-request-2")).getByRole("button", { name: "Allow once" }))
      const pair = await panel.findByRole("button", { name: /2 requests/ })
      expect(panel.queryByText("Additional requests resolved: 3")).toBeNull()
      expect(pair).toHaveAccessibleName("2 requests · 1 origin")
      fireEvent.click(pair)
    }
    fireEvent.click(panel.getByRole("button", { name: isMobile ? "Deny all 2" : "Deny all 3" }))
    expect(await panel.findByText("No permission requests need attention.")).toBeVisible()
    expect(panel.queryByText("Additional requests resolved: 3")).toBeNull()
  })

  it("retires an approval live when it disappears from the shared query", async () => {
    const { client } = renderChrome()
    fireEvent.click(await screen.findByRole("button", { name: /^Approvals/ }))
    const shell = await screen.findByRole("dialog", { name: "Activity" })
    await within(shell).findByText(/Delete the cache/)
    act(() => {
      client.setQueryData(["permission_requests", "summary"], {
        requests: [{ ...request(2, "Delete the cache"), state: "approved", actionable: false }, request(1, "Publish the release note")],
        summary: { pending_count: 1, blocked_agent_count: 1 },
        pagination: { page: 1, per_page: 50, total: 2, total_pages: 1 }
      })
    })
    await waitFor(() => expect(within(shell).queryByText(/Delete the cache/)).not.toBeInTheDocument())
    expect(within(shell).getByTestId("activity-count-approvals")).toHaveTextContent("1")
  })

  it("keeps the desktop popover and drawer distinct from the Activity shell", async () => {
    mobile = false
    renderChrome()
    fireEvent.click(await screen.findByRole("button", { name: /^Notifications/ }))
    expect(screen.queryByTestId("activity-shell")).not.toBeInTheDocument()
    expect(await screen.findByText("Build failed")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: /^Approvals/ }))
    expect(await screen.findByRole("complementary")).toBeInTheDocument()
    expect(screen.queryByTestId("activity-shell")).not.toBeInTheDocument()
  })
})
