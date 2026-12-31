import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { useState } from "react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { jsonResponse } from "../../testSupport"
import { setSlugReferenceRegistryForTests } from "../../lib/slugReferenceRegistry"
import { Modal } from "../Modal"
import { NotificationsBell } from "../Notifications"
import { PermissionInboxDrawer } from "../PermissionInboxDrawer"
import { QuestionInboxDrawer } from "../QuestionInboxDrawer"
import { ActivityProvider } from "./ActivityProvider"

type Listener = (event: { matches: boolean }) => void
let mobile = true
const listeners = new Set<Listener>()

function setMobile(value: boolean) {
  mobile = value
  act(() => listeners.forEach((listener) => listener({ matches: value })))
}

function request(id: number, purpose: string, state: "pending" | "approved" = "pending") {
  return {
    id,
    state,
    actionable: state === "pending",
    purpose,
    requested_by: "agent",
    runtime_role: "implementer",
    created_at: "2026-11-02T00:00:00Z",
    checkpoint_state: state === "pending" ? "waiting" : "resumed",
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

let approvals: ReturnType<typeof request>[]

function mockData() {
  approvals = [request(1, "Publish the release note"), request(2, "Delete the cache")]
  const inbox = () => {
    const pending = approvals.filter((approval) => approval.state === "pending").length
    return {
      requests: approvals,
      summary: { pending_count: pending, blocked_agent_count: pending },
      pagination: { page: 1, per_page: 50, total: approvals.length, total_pages: 1 }
    }
  }
  const notifications = {
    notifications: [notification(1, "Build failed"), notification(2, "PR merged", true)],
    unread_count: 1,
    pagination: { page: 1, per_page: 20, total: 2, total_pages: 1 }
  }
  const questions = {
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
  }
  vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    const path = String(input).split("?")[0]
    if (path === "/api/v1/app/permission_requests") return jsonResponse(inbox())
    if (path === "/api/v1/app/permission_requests/count") return jsonResponse({ summary: inbox().summary })
    if (path === "/api/v1/app/notifications") return jsonResponse(notifications)
    if (path === "/api/v1/app/agent_questions") return jsonResponse(questions)
    if (path === "/api/v1/app/notifications/1/mark_read" && init?.method === "PATCH") {
      notifications.notifications[0] = notification(1, "Build failed", true)
      notifications.unread_count = 0
      return jsonResponse({ notification: notifications.notifications[0], unread_count: 0 })
    }
    return jsonResponse({})
  })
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

    fireEvent.click(screen.getByRole("button", { name: "open nested" }))
    expect(screen.getByRole("dialog", { name: "Customize rule" })).toBeInTheDocument()
    fireEvent.keyDown(document, { key: "Escape" })
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "Customize rule" })).not.toBeInTheDocument())
    expect(screen.getByRole("dialog", { name: "Activity" })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "open nested" }))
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
    renderChrome()
    fireEvent.click(await screen.findByRole("button", { name: /^Notifications/ }))
    const shell = await screen.findByRole("dialog", { name: "Activity" })
    expect(await within(shell).findByTestId("activity-count-notifications")).toHaveTextContent("1")
    fireEvent.click(await within(shell).findByText("Build failed"))
    await waitFor(() => expect(within(shell).queryByTestId("activity-count-notifications")).not.toBeInTheDocument())
  })

  it("layers a nested modal above the shell and isolates later body portals", async () => {
    renderChrome()
    fireEvent.click(await screen.findByRole("button", { name: /^Approvals/ }))
    const shell = await screen.findByRole("dialog", { name: "Activity" })
    expect(shell).toHaveClass("z-50")
    const late = document.createElement("div")
    document.body.appendChild(late)
    const live = document.createElement("div")
    live.setAttribute("aria-live", "polite")
    document.body.appendChild(live)
    await waitFor(() => expect(late).toHaveAttribute("inert"))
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
    const inboxPayload = () => {
      const group = {
        members: remaining,
        origin_count: new Set(remaining.map((member) => member.origin.id)).size,
        snapshot: remaining.map((member) => member.id).join("-")
      }
      const requests = remaining.length ? [{ ...remaining[0], group }] : []
      return { requests, summary: currentSummary(), pagination: { page: 1, per_page: 5, total: requests.length, total_pages: 1 } }
    }
    vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      const path = String(input).split("?")[0]
      const body = init?.body ? JSON.parse(String(init.body)) : {}
      if (init?.method === "POST" && path === "/api/v1/app/permission_requests/batch_decide") {
        const denied = remaining.filter((member) => body.request_ids.includes(member.id))
        remaining = remaining.filter((member) => !body.request_ids.includes(member.id))
        return jsonResponse({ requests: denied.map((member) => ({ ...member, state: "rejected" })) })
      }
      if (init?.method === "POST" && /\/permission_requests\/\d+\/items\/\d+\/smart_decision$/.test(path)) {
        remaining = members.filter((member) => member.origin.id === 2)
        return jsonResponse({ request: { ...members[0], state: "confirming" }, additional_resolved: 3 })
      }
      if (init?.method === "POST" && /\/permission_requests\/\d+\/decide$/.test(path)) {
        const id = Number(path.split("/").at(-2))
        const approved = remaining.find((member) => member.id === id)!
        remaining = remaining.filter((member) => member.id !== id)
        return jsonResponse({ request: { ...approved, state: "confirming" } })
      }
      if (path === "/api/v1/app/permission_requests") return jsonResponse(inboxPayload())
      if (path === "/api/v1/app/permission_requests/count") return jsonResponse({ summary: currentSummary() })
      if (path.includes("permission_rule")) return jsonResponse({ preview: { valid: true, additional_matches: 3 } })
      return jsonResponse({})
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

  it("retires a resolved approval even when the refreshed inbox still includes it", async () => {
    const { client } = renderChrome()
    fireEvent.click(await screen.findByRole("button", { name: /^Approvals/ }))
    const shell = await screen.findByRole("dialog", { name: "Activity" })
    await within(shell).findByText(/Delete the cache/)
    approvals = [request(1, "Publish the release note"), request(2, "Delete the cache", "approved")]
    await client.invalidateQueries({ queryKey: ["permission_requests"] })
    await waitFor(() => expect(within(shell).queryByText(/Delete the cache/)).not.toBeInTheDocument())
    expect(within(shell).getByText(/Publish the release note/)).toBeVisible()
    await waitFor(() => expect(within(shell).getByTestId("activity-count-approvals")).toHaveTextContent("1"))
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
