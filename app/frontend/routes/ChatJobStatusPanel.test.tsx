import { jsonResponse } from "../testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { beforeEach, describe, expect, it, vi } from "vitest"
import { MemoryRouter, Route, Routes, useLocation } from "react-router-dom"
import { ChatJobStatusPanel } from "./ChatJobStatusPanel"
import i18n from "../i18n"
import type { ChatJobStatusJobItem, ChatJobStatusItem, ChatJobStatusPendingProposal } from "../api/chats"
import { applyAppEvent } from "../lib/appEvents"

function renderPanel(chatId: number | string = 8, onSelectMessage?: (messageId: number) => void) {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={["/app-shell/chats/8"]}>
        <LocationProbe />
        <Routes>
          <Route element={<ChatJobStatusPanel chatId={chatId} onSelectMessage={onSelectMessage} />} path="/app-shell/chats/:id" />
          <Route element={<div data-testid="job-detail" />} path="/app-shell/jobs/:id" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function renderPanelWithClient(queryClient: QueryClient, chatId: number | string = 8) {
  return render(
    <QueryClientProvider client={queryClient}>
      <MemoryRouter initialEntries={["/app-shell/chats/8"]}>
        <Routes>
          <Route element={<ChatJobStatusPanel chatId={chatId} />} path="/app-shell/chats/:id" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function LocationProbe() {
  const location = useLocation()
  return (
    <div data-testid="location">
      {location.pathname}
      {location.search}
    </div>
  )
}

function jobItem(overrides: Partial<ChatJobStatusItem & { kind: "job" }> = {}): ChatJobStatusJobItem {
  return {
    kind: "job",
    job_id: 42,
    slug: "JOB-42",
    title: "Inspect the aqueduct",
    state: "open",
    workflow_step: null,
    active_workflow: null,
    pr_number: null,
    pr_url: null,
    blocker: null,
    updated_at: "2026-01-01T12:00:00Z",
    ...overrides
  }
}

function epicItem(overrides: Partial<ChatJobStatusItem & { kind: "epic" }> = {}): ChatJobStatusItem {
  return {
    kind: "epic",
    epic_id: 5,
    slug: "EPIC-5",
    title: "Aqueduct renovation",
    state: "in_progress",
    progress: { done: 1, total: 3 },
    latest_updated_at: "2026-01-01T12:00:00Z",
    children: [
      {
        kind: "job",
        job_id: 10,
        slug: "JOB-10",
        title: "Survey route",
        state: "open",
        workflow_step: null,
        active_workflow: null,
        pr_number: null,
        pr_url: null,
        blocker: null,
        updated_at: "2026-01-01T12:00:00Z"
      }
    ],
    ...overrides
  }
}

describe("ChatJobStatusPanel empty state", () => {
  beforeEach(() => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([]))
  })

  it("shows the empty state when no confirmed proposals exist", async () => {
    renderPanel()

    expect(await screen.findByText("No confirmed proposals yet.")).toBeInTheDocument()
  })

  it("shows the empty state when the API returns a non-array payload", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ items: [] }))

    renderPanel()

    expect(await screen.findByText("No confirmed proposals yet.")).toBeInTheDocument()
  })
})

describe("ChatJobStatusPanel restricted Jobs", () => {
  it("renders a non-navigable placeholder without Job metadata", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({ pending_proposals: [], items: [{ kind: "restricted_job", updated_at: "2026-01-01T12:00:00Z" }] })
    )

    renderPanel()

    expect(await screen.findByText("Job details are not available to you.")).toBeInTheDocument()
    expect(screen.queryByRole("button")).not.toBeInTheDocument()
    expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/chats/8")
  })
})

describe("ChatJobStatusPanel plugin actions", () => {
  it("loads the plugin namespace before rendering an extension action label", async () => {
    i18n.removeResourceBundle("en", "sdlc_pipeline")
    delete (i18n.services.backendConnector.state as Record<string, number>)["en|sdlc_pipeline"]
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        items: [],
        pending_proposals: [],
        extensions: {
          actions: [
            {
              id: "pipeline.1",
              label_i18n_key: "sdlc_pipeline:chat_view_pipeline",
              repository_id: 1,
              repository_label: "acme/one",
              path: "/repositories/1/plugin/sdlc-pipeline"
            }
          ]
        }
      })
    )

    renderPanel()

    expect(await screen.findByRole("button", { name: "View pipeline" })).toBeInTheDocument()
  })

  it("requires an explicit repository action and preserves its filtered path", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        items: [],
        pending_proposals: [],
        extensions: {
          actions: [
            {
              id: "pipeline.1",
              label_i18n_key: "sdlc_pipeline:chat_view_pipeline",
              repository_id: 1,
              repository_label: "acme/one",
              path: "/repositories/1/plugin/sdlc-pipeline?q=one"
            },
            {
              id: "pipeline.2",
              label_i18n_key: "sdlc_pipeline:chat_view_pipeline",
              repository_id: 2,
              repository_label: "acme/two",
              path: "/repositories/2/plugin/sdlc-pipeline?q=two"
            }
          ]
        }
      })
    )
    const listener = vi.fn()
    window.addEventListener("syrus:tool-presentation", listener)
    renderPanel()

    expect(await screen.findByRole("button", { name: "View pipeline · acme/one" })).toBeVisible()
    expect(listener).not.toHaveBeenCalled()
    fireEvent.click(screen.getByRole("button", { name: "View pipeline · acme/two" }))
    expect(listener).toHaveBeenCalledTimes(1)
    expect((listener.mock.calls[0][0] as CustomEvent).detail).toMatchObject({ chat_session_id: 8, path: "/repositories/2/plugin/sdlc-pipeline?q=two" })
    window.removeEventListener("syrus:tool-presentation", listener)
  })
})

describe("ChatJobStatusPanel job cards", () => {
  beforeEach(() => {
    Object.assign(navigator, {
      clipboard: { writeText: vi.fn().mockResolvedValue(undefined) }
    })
  })

  it("renders a standalone job card with title and slug", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([jobItem()]))

    renderPanel()

    expect(await screen.findByText("Inspect the aqueduct")).toBeInTheDocument()
    expect(screen.getByText("JOB-42")).toBeInTheDocument()
  })

  it("shows the workflow step when present", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([jobItem({ workflow_step: "implement" })]))

    renderPanel()

    expect(await screen.findByText("Step: implement")).toBeInTheDocument()
  })

  it("keeps queued feedback steps distinct from the Job state", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse([
        jobItem({
          state: "implemented",
          workflow_step: "chat_feedback",
          active_workflow: {
            id: 15652,
            slug: "WF-552",
            state: "queued",
            trigger_kind: "chat_feedback",
            step: "chat_feedback"
          },
          blocker: null
        })
      ])
    )

    renderPanel()

    expect(await screen.findByText("Step: chat feedback")).toBeInTheDocument()
    expect(screen.queryByText("Queued")).not.toBeInTheDocument()
    expect(screen.queryByText("Implemented")).not.toBeInTheDocument()
    expect(screen.getByText("Awaiting review")).toBeInTheDocument()
  })

  it("shows a PR link when pr_number and pr_url are set", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([jobItem({ pr_number: 7, pr_url: "https://github.com/acme/widgets/pull/7" })]))

    renderPanel()

    const link = await screen.findByRole("link", { name: "PR #7" })
    expect(link).toHaveAttribute("href", "https://github.com/acme/widgets/pull/7")
  })

  it("navigates to the app-shell job detail page when the card is clicked", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([jobItem()]))

    renderPanel()

    const card = await screen.findByRole("button", { name: /Inspect the aqueduct/i })
    fireEvent.click(card)

    await waitFor(() => {
      expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/jobs/42")
    })
  })

  it("navigates to the app-shell job detail page when the card is activated by keyboard", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([jobItem()]))

    renderPanel()

    const card = await screen.findByRole("button", { name: /Inspect the aqueduct/i })
    fireEvent.keyDown(card, { key: "Enter" })

    await waitFor(() => {
      expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/jobs/42")
    })
  })

  it("copies the job slug to clipboard when the slug button is clicked", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([jobItem()]))

    renderPanel()

    const copyButton = await screen.findByRole("button", { name: "Copy JOB-42 to clipboard" })
    fireEvent.click(copyButton)

    expect(navigator.clipboard.writeText).toHaveBeenCalledWith("JOB-42")
  })

  it("does not navigate when the job slug button is clicked", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([jobItem()]))

    renderPanel()

    await screen.findByText("Inspect the aqueduct")
    const locationBefore = screen.getByTestId("location").textContent

    fireEvent.click(screen.getByRole("button", { name: "Copy JOB-42 to clipboard" }))

    await waitFor(() => expect(navigator.clipboard.writeText).toHaveBeenCalledWith("JOB-42"))
    expect(screen.getByTestId("location").textContent).toBe(locationBefore)
  })
})

describe("ChatJobStatusPanel blocker banner", () => {
  it.each([
    ["implemented", "awaiting_review", "implemented", "warning", "Waiting for pull request review and approval"],
    ["landing", "landing_failed", "landing_failed", "danger", "Auto-merge failed. Check the landing queue."],
    ["queued", "dependency_failed", "dependency_failed", "danger", "A dependency failed to complete successfully."]
  ] as const)("matches the stripe, pill and description for %s with %s", async (state, reason, effective_state, tone, description) => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse([jobItem({ state, blocker: { reason, description }, work_status: { state, effective_state, outcome: null } })])
    )
    renderPanel()
    const banner = await screen.findByText(description)
    expect(banner).toHaveClass(`bg-${tone}-surface`)
    expect(banner.querySelector("svg")).toHaveStyle({ color: `var(--color-${tone}-text)` })
    const card = banner.closest('[role="button"]')!
    expect(card.firstElementChild).toHaveStyle({ backgroundColor: `var(--color-${tone})` })
    expect(card.querySelector("[data-work-tone]")).toHaveAttribute("data-work-tone", tone)
  })
})

describe("ChatJobStatusPanel epic tree", () => {
  beforeEach(() => {
    Object.assign(navigator, {
      clipboard: { writeText: vi.fn().mockResolvedValue(undefined) }
    })
  })

  it("renders an epic section with title and progress pill", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([epicItem()]))

    renderPanel()

    expect(await screen.findByText("Aqueduct renovation")).toBeInTheDocument()
    expect(screen.getByText("EPIC-5")).toBeInTheDocument()
    expect(screen.getByText("1/3")).toBeInTheDocument()
  })

  it("renders child job cards under the epic when expanded", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([epicItem()]))

    renderPanel()

    expect(await screen.findByText("Survey route")).toBeInTheDocument()
    expect(screen.getByText("JOB-10")).toBeInTheDocument()
  })

  it("navigates epic child job cards within the app-shell route prefix", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([epicItem()]))

    renderPanel()

    const childCard = await screen.findByRole("button", { name: /Survey route/i })
    fireEvent.click(childCard)

    await waitFor(() => {
      expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/jobs/10")
    })
  })

  it("collapses and expands the epic section on header click", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([epicItem()]))

    renderPanel()

    expect(await screen.findByText("Survey route")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: /Collapse Aqueduct renovation/ }))

    expect(screen.queryByText("Survey route")).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: /Expand Aqueduct renovation/ }))

    expect(await screen.findByText("Survey route")).toBeInTheDocument()
  })

  it("copies the epic slug to clipboard when the slug button is clicked", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([epicItem()]))

    renderPanel()

    const copyButton = await screen.findByRole("button", { name: "Copy EPIC-5 to clipboard" })
    fireEvent.click(copyButton)

    expect(navigator.clipboard.writeText).toHaveBeenCalledWith("EPIC-5")
  })

  it("does not toggle the epic section when the epic slug button is clicked", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([epicItem()]))

    renderPanel()

    expect(await screen.findByText("Survey route")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Copy EPIC-5 to clipboard" }))

    expect(screen.getByText("Survey route")).toBeInTheDocument()
  })

  it("keeps the epic slug badge from shrinking so a long title can't squeeze it into a character-by-character wrap", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([epicItem({ title: "A very long epic title that competes for space with the slug badge" })]))

    renderPanel()

    const slugButton = await screen.findByRole("button", { name: "Copy EPIC-5 to clipboard" })
    expect(slugButton.closest("span[class]")?.className).toContain("shrink-0")

    const title = screen.getByText("A very long epic title that competes for space with the slug badge")
    expect(title.className).toContain("min-w-0")
    expect(title.className).toContain("truncate")
  })

  it("does not emit React invalid nesting warnings for copyable slugs inside clickable cards", async () => {
    const consoleError = vi.spyOn(console, "error").mockImplementation(() => undefined)
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([epicItem(), jobItem()]))

    renderPanel()

    expect(await screen.findByText("Aqueduct renovation")).toBeInTheDocument()
    expect(await screen.findByText("Inspect the aqueduct")).toBeInTheDocument()

    const nestingWarnings = consoleError.mock.calls.filter((args) => {
      const message = args.map(String).join(" ")
      return message.includes("validateDOMNesting") || message.includes("cannot be a descendant of")
    })
    expect(nestingWarnings).toEqual([])
  })
})

describe("ChatJobStatusPanel hide closed", () => {
  beforeEach(() => {
    localStorage.clear()
  })

  it("does not show the hide-closed button when no jobs are closed", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([jobItem({ state: "running" })]))

    renderPanel()

    await screen.findByText("Inspect the aqueduct")
    expect(screen.queryByRole("button", { name: /hide closed/i })).not.toBeInTheDocument()
  })

  it("shows the hide-closed button when at least one standalone job is closed", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([jobItem({ state: "closed" })]))

    renderPanel()

    expect(await screen.findByRole("button", { name: /hide closed/i })).toBeInTheDocument()
  })

  it("hides closed standalone jobs when the toggle is clicked", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse([
        jobItem({ job_id: 1, slug: "JOB-1", title: "Open job", state: "running" }),
        jobItem({ job_id: 2, slug: "JOB-2", title: "Closed job", state: "closed" })
      ])
    )

    renderPanel()

    expect(await screen.findByText("Open job")).toBeInTheDocument()
    expect(screen.getByText("Closed job")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: /hide closed/i }))

    expect(screen.getByText("Open job")).toBeInTheDocument()
    expect(screen.queryByText("Closed job")).not.toBeInTheDocument()
  })

  it("shows closed jobs again when the toggle is clicked a second time", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([jobItem({ job_id: 1, slug: "JOB-1", title: "Closed job", state: "closed" })]))

    renderPanel()

    await screen.findByText("Closed job")
    fireEvent.click(screen.getByRole("button", { name: /hide closed/i }))
    expect(screen.queryByText("Closed job")).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: /show closed/i }))
    expect(await screen.findByText("Closed job")).toBeInTheDocument()
  })

  it("hides closed children inside an epic but keeps open children visible", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse([
        epicItem({
          children: [
            {
              kind: "job",
              job_id: 10,
              slug: "JOB-10",
              title: "Open child",
              state: "running",
              workflow_step: null,
              active_workflow: null,
              pr_number: null,
              pr_url: null,
              blocker: null,
              updated_at: "2026-01-01T12:00:00Z"
            },
            {
              kind: "job",
              job_id: 11,
              slug: "JOB-11",
              title: "Closed child",
              state: "closed",
              workflow_step: null,
              active_workflow: null,
              pr_number: null,
              pr_url: null,
              blocker: null,
              updated_at: "2026-01-01T11:00:00Z"
            }
          ]
        })
      ])
    )

    renderPanel()

    expect(await screen.findByText("Open child")).toBeInTheDocument()
    expect(screen.getByText("Closed child")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: /hide closed/i }))

    expect(screen.getByText("Open child")).toBeInTheDocument()
    expect(screen.queryByText("Closed child")).not.toBeInTheDocument()
    expect(screen.getByText("Aqueduct renovation")).toBeInTheDocument()
  })

  it("hides the entire epic when all its children are closed and hide is active", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse([
        epicItem({
          children: [
            {
              kind: "job",
              job_id: 10,
              slug: "JOB-10",
              title: "Done child",
              state: "closed",
              workflow_step: null,
              active_workflow: null,
              pr_number: null,
              pr_url: null,
              blocker: null,
              updated_at: "2026-01-01T12:00:00Z"
            }
          ]
        })
      ])
    )

    renderPanel()

    expect(await screen.findByText("Aqueduct renovation")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: /hide closed/i }))

    expect(screen.queryByText("Aqueduct renovation")).not.toBeInTheDocument()
  })

  it("shows the hide-closed button when an epic has at least one closed child", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse([
        epicItem({
          children: [
            {
              kind: "job",
              job_id: 10,
              slug: "JOB-10",
              title: "Closed child",
              state: "closed",
              workflow_step: null,
              active_workflow: null,
              pr_number: null,
              pr_url: null,
              blocker: null,
              updated_at: "2026-01-01T12:00:00Z"
            }
          ]
        })
      ])
    )

    renderPanel()

    expect(await screen.findByRole("button", { name: /hide closed/i })).toBeInTheDocument()
  })

  it("persists the hide-closed preference to localStorage and restores it on remount", async () => {
    const items = [jobItem({ job_id: 1, slug: "JOB-1", title: "Closed job", state: "closed" })]
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(items)))

    const { unmount } = render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter initialEntries={["/app-shell/chats/8"]}>
          <Routes>
            <Route element={<ChatJobStatusPanel chatId={8} />} path="/app-shell/chats/:id" />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    )

    await screen.findByText("Closed job")
    fireEvent.click(screen.getByRole("button", { name: /hide closed/i }))
    expect(screen.queryByText("Closed job")).not.toBeInTheDocument()

    unmount()

    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter initialEntries={["/app-shell/chats/8"]}>
          <Routes>
            <Route element={<ChatJobStatusPanel chatId={8} />} path="/app-shell/chats/:id" />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    )

    await screen.findByRole("button", { name: /show closed/i })
    expect(screen.queryByText("Closed job")).not.toBeInTheDocument()
  })
})

function pendingProposal(overrides: Partial<ChatJobStatusPendingProposal> = {}): ChatJobStatusPendingProposal {
  return {
    id: 1,
    kind: "job",
    title: "Survey aqueduct route",
    state: "proposed",
    anchor_message_id: 42,
    dependency_ids: [],
    active_children_count: null,
    created_at: "2026-05-30T12:00:00.000Z",
    ...overrides
  }
}

describe("ChatJobStatusPanel pending proposals", () => {
  function proposalPosts(calls: Parameters<typeof fetch>[]) {
    return calls
      .flatMap(([input, init]) => {
        const match = String(input).match(/\/chats\/8\/proposals\/(\d+)\/(confirm|reject)$/)
        if (init?.method !== "POST" || !match) return []
        const body = init.body ? JSON.parse(String(init.body)) : {}
        return [{ id: Number(match[1]), action: match[2], route_to_backlog: body.route_to_backlog, start: body.start }]
      })
      .sort((left, right) => left.id - right.id)
  }

  it("renders a pending Job proposal card above confirmed job status cards", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        pending_proposals: [pendingProposal()],
        items: [jobItem({ title: "Confirmed job" })]
      })
    )

    renderPanel()

    expect(await screen.findByText("Survey aqueduct route")).toBeInTheDocument()
    const proposedSection = screen.getByLabelText("Proposed")
    expect(proposedSection).toContainElement(screen.getByText("Survey aqueduct route"))
    expect(screen.getByText("Confirmed job")).toBeInTheDocument()
  })

  it("renders a pending Epic proposal card with its kind and active child count", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        pending_proposals: [pendingProposal({ id: 2, kind: "epic", title: "Aqueduct renovation epic", active_children_count: 3 })],
        items: []
      })
    )

    renderPanel()

    expect(await screen.findByText("Aqueduct renovation epic")).toBeInTheDocument()
    expect(screen.getByText("Epic")).toBeInTheDocument()
    expect(screen.getByText("3 jobs")).toBeInTheDocument()
  })

  it("calls onSelectMessage with the proposal's anchor message id when a pending card is clicked", async () => {
    const onSelectMessage = vi.fn()
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        pending_proposals: [pendingProposal({ anchor_message_id: 99 })],
        items: []
      })
    )

    renderPanel(8, onSelectMessage)

    const card = await screen.findByRole("button", { name: /Survey aqueduct route/i })
    fireEvent.click(card)

    expect(onSelectMessage).toHaveBeenCalledWith(99)
  })

  it("shows the proposed section instead of the confirmed-empty message when only pending proposals exist", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        pending_proposals: [pendingProposal()],
        items: []
      })
    )

    renderPanel()

    expect(await screen.findByText("Survey aqueduct route")).toBeInTheDocument()
    expect(screen.queryByText("No confirmed proposals yet.")).not.toBeInTheDocument()
  })

  it("shows the empty state when there are neither pending proposals nor confirmed jobs", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ pending_proposals: [], items: [] }))

    renderPanel()

    expect(await screen.findByText("No confirmed proposals yet.")).toBeInTheDocument()
  })

  it("reveals bulk actions after selection and implements selected Jobs and Epics", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((_input, init) => {
      if (init?.method === "POST") return Promise.resolve(jsonResponse({ message: "Proposal confirmed." }))
      return Promise.resolve(
        jsonResponse({
          pending_proposals: [
            pendingProposal({ id: 1, title: "Survey aqueduct route" }),
            pendingProposal({ id: 2, kind: "epic", title: "Aqueduct renovation epic", active_children_count: 3 })
          ],
          items: []
        })
      )
    })

    renderPanel()

    expect(await screen.findByText("Survey aqueduct route")).toBeInTheDocument()
    for (const name of ["Implement", "Reject", "Backlog"]) {
      expect(screen.queryByRole("button", { name })).not.toBeInTheDocument()
    }
    fireEvent.click(screen.getByRole("checkbox", { name: "Select all proposals" }))
    expect(screen.getByRole("button", { name: "Reject" })).toBeEnabled()
    expect(screen.getByRole("button", { name: "Backlog" })).toBeEnabled()

    fireEvent.click(screen.getByRole("button", { name: "Implement" }))

    await waitFor(() => {
      expect(proposalPosts(fetchSpy.mock.calls)).toMatchObject([
        { id: 1, action: "confirm", route_to_backlog: false, start: undefined },
        { id: 2, action: "confirm", route_to_backlog: false, start: true }
      ])
    })
  })

  it("confirms selected dependencies before their dependents", async () => {
    const confirmed = new Set<number>()
    const postOrder: number[] = []
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const match = String(input).match(/proposals\/(\d+)\/confirm$/)
      if (init?.method === "POST" && match) {
        const proposalId = Number(match[1])
        postOrder.push(proposalId)
        if (proposalId === 2 && !confirmed.has(1)) confirmed.add(1)
        if (confirmed.has(proposalId)) {
          return Promise.resolve(jsonResponse({ error: { message: "Proposal is already confirmed." } }, 422))
        }
        confirmed.add(proposalId)
        return Promise.resolve(jsonResponse({ message: "Proposal confirmed." }))
      }
      return Promise.resolve(
        jsonResponse({
          pending_proposals: [
            pendingProposal({ id: 2, title: "Build on the foundation", dependency_ids: [1] }),
            pendingProposal({ id: 1, title: "Lay the foundation" })
          ],
          items: []
        })
      )
    })

    renderPanel()
    fireEvent.click(await screen.findByRole("checkbox", { name: "Select all proposals" }))
    fireEvent.click(screen.getByRole("button", { name: "Implement" }))

    await waitFor(() => expect(postOrder).toEqual([1, 2]))
    await waitFor(() => {
      for (const name of ["Implement", "Reject", "Backlog"]) {
        expect(screen.queryByRole("button", { name })).not.toBeInTheDocument()
      }
    })
    expect(screen.queryByText("Could not update all selected proposals.")).not.toBeInTheDocument()
  })

  it("routes selected Job proposals to backlog", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((_input, init) => {
      if (init?.method === "POST") return Promise.resolve(jsonResponse({ message: "Proposal confirmed." }))
      return Promise.resolve(jsonResponse({ pending_proposals: [pendingProposal()], items: [] }))
    })

    renderPanel()
    fireEvent.click(await screen.findByRole("checkbox", { name: "Select Survey aqueduct route" }))
    fireEvent.click(screen.getByRole("button", { name: "Backlog" }))

    await waitFor(() => {
      expect(proposalPosts(fetchSpy.mock.calls)).toMatchObject([{ id: 1, action: "confirm", route_to_backlog: true, start: undefined }])
    })
  })

  it.each([
    ["Epic-only", [pendingProposal({ id: 1, kind: "epic" }), pendingProposal({ id: 2, kind: "epic", title: "Reservoir epic" })]],
    ["mixed Job and Epic", [pendingProposal({ id: 1 }), pendingProposal({ id: 2, kind: "epic", title: "Reservoir epic" })]]
  ])("routes a %s selection to backlog", async (_label, pendingProposals) => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((_input, init) => {
      if (init?.method === "POST") return Promise.resolve(jsonResponse({ message: "Proposal confirmed." }))
      return Promise.resolve(jsonResponse({ pending_proposals: pendingProposals, items: [] }))
    })

    renderPanel()
    fireEvent.click(await screen.findByRole("checkbox", { name: "Select all proposals" }))
    fireEvent.click(screen.getByRole("button", { name: "Backlog" }))

    await waitFor(() => {
      const posts = proposalPosts(fetchSpy.mock.calls)
      expect(posts.map((post) => post.id)).toEqual(pendingProposals.map((proposal) => proposal.id).sort((a, b) => a - b))
      for (const proposal of pendingProposals) {
        expect(posts.filter((post) => post.id === proposal.id)).toMatchObject([{ action: "confirm", route_to_backlog: true, start: undefined }])
      }
    })
  })

  it("continues backlog routing after a failure and exposes the partial failure inline", async () => {
    const attempted: number[] = []
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const match = String(input).match(/proposals\/(\d+)\/confirm$/)
      if (init?.method === "POST" && match) {
        const proposalId = Number(match[1])
        attempted.push(proposalId)
        if (proposalId === 1) return Promise.resolve(jsonResponse({ error: { message: "First proposal failed." } }, 422))
        return Promise.resolve(jsonResponse({ message: "Proposal confirmed." }))
      }
      return Promise.resolve(jsonResponse({ pending_proposals: [pendingProposal({ id: 1, kind: "epic" }), pendingProposal({ id: 2 })], items: [] }))
    })

    renderPanel()
    fireEvent.click(await screen.findByRole("checkbox", { name: "Select all proposals" }))
    fireEvent.click(screen.getByRole("button", { name: "Backlog" }))

    await waitFor(() => expect(attempted).toEqual([1, 2]))
    expect(await screen.findByRole("alert")).toHaveTextContent("First proposal failed.")
    expect(screen.getByRole("button", { name: "Backlog" })).toBeEnabled()
  })

  it("rejects every selected proposal", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((_input, init) => {
      if (init?.method === "POST") return Promise.resolve(jsonResponse({ message: "Proposal rejected." }))
      return Promise.resolve(
        jsonResponse({
          pending_proposals: [pendingProposal({ id: 1 }), pendingProposal({ id: 2, title: "Inspect reservoir" })],
          items: []
        })
      )
    })

    renderPanel()
    fireEvent.click(await screen.findByRole("checkbox", { name: "Select all proposals" }))
    fireEvent.click(screen.getByRole("button", { name: "Reject" }))

    await waitFor(() => {
      expect(proposalPosts(fetchSpy.mock.calls)).toMatchObject([
        { id: 1, action: "reject" },
        { id: 2, action: "reject" }
      ])
    })
  })
})

describe("ChatJobStatusPanel live updates", () => {
  beforeEach(() => localStorage.clear())

  it("renders merged, active and approved Epics with consistent indicators", async () => {
    const groups = [
      ["merged", "merged", "merged", "merged"],
      ["queued", "queued", "queued", "running"],
      ["approved", "approved"]
    ] as const
    const items = groups.map((stages, index) =>
      epicItem({
        epic_id: index + 1,
        slug: `EPIC-${index + 1}`,
        title: "Database browser upgrades with an exceptionally long title",
        state: index === 0 ? "done" : "in_progress",
        progress: { done: index === 0 ? 4 : 0, total: stages.length },
        children: stages.map((stage, i) => {
          const state = stage === "merged" ? "closed" : stage
          const id = index * 10 + i
          return jobItem({
            job_id: id,
            slug: `JOB-${id}`,
            title: "Verify shared connections across all configured databases",
            state,
            work_status: { state, effective_state: stage, outcome: stage === "merged" ? "merged" : null }
          })
        })
      })
    )
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse([...items, jobItem({ state: "landing" })]))
    renderPanel()
    expect(await screen.findByRole("img", { name: "Done" })).toBeInTheDocument()
    groups.forEach((stages, index) => {
      stages.forEach((stage, i) => {
        const slug = `JOB-${index * 10 + i}`
        const card = screen.getByRole("button", { name: new RegExp(`Verify shared connections.*\\b${slug}\\b`) })
        const label = within(card).getByText(new RegExp(`^${stage}$`, "i"))
        if (stage === "merged" || stage === "approved") {
          expect(label.closest("[data-work-tone]")).toHaveAttribute("data-work-tone", "success")
          expect(card.firstElementChild).toHaveStyle({ backgroundColor: "var(--color-success)" })
        }
        if (stage === "running") expect(card.querySelectorAll('[data-work-motion="spin"]')).toHaveLength(1)
        else expect(card.querySelector("[data-work-motion]")).toBeNull()
      })
    })
    const landing = screen.getByRole("button", { name: /Inspect the aqueduct/ })
    expect(landing.querySelectorAll('[data-work-motion="fade"]')).toHaveLength(1)
    expect(document.querySelector('[data-work-motion="dock"]')).toBeNull()
  })

  it("replaces landing Epic progress and stale activity with the live merge outcome", async () => {
    const client = new QueryClient()
    const item = epicItem({
      work_status: { state: "in_progress", effective_state: "landing", outcome: null },
      children: [jobItem({ state: "landing" })],
      progress: { done: 0, total: 1 }
    })
    client.setQueryData(["chats", "8", "job_status"], { pending_proposals: [], items: [item] })
    renderPanelWithClient(client)
    expect(screen.getByRole("img", { name: "Landing" })).toBeInTheDocument()
    const merged = jobItem({
      state: "closed",
      work_status: { state: "closed", effective_state: "merged", outcome: "merged" },
      active_workflow: { id: 1, slug: "WF-1", state: "running", step: "implement", trigger_kind: "initial" }
    })
    act(() => {
      applyAppEvent(client, {
        type: "chat.updated",
        resource: "chat",
        id: 8,
        changed: ["job"],
        payload: { action: "job_status_changed", job_id: 42, item: epicItem({ state: "done", children: [merged], progress: { done: 1, total: 1 } }) }
      })
    })
    expect(await screen.findByText("Merged")).toBeInTheDocument()
    expect(screen.getByText("1/1")).toBeInTheDocument()
    expect(screen.queryByText("Step: implement")).toBeNull()
    expect(document.querySelector("[data-work-motion]")).toBeNull()
  })

  it("reuses fresh cached status when reopening the Jobs tab", () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(["chats", "8", "job_status"], {
      pending_proposals: [],
      items: [jobItem({ title: "Cached status" })]
    })
    const fetchSpy = vi.spyOn(window, "fetch")

    renderPanelWithClient(queryClient)

    expect(screen.getByText("Cached status")).toBeInTheDocument()
    expect(fetchSpy).not.toHaveBeenCalled()
  })
})

describe("ChatJobStatusPanel pending proposal live updates", () => {
  it("adds a pending proposal card live when an update_proposal broadcast reports a new proposed proposal", async () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(["chats", "8", "job_status"], { pending_proposals: [], items: [] })
    renderPanelWithClient(queryClient)

    await waitFor(() => expect(screen.queryByText("Survey aqueduct route")).not.toBeInTheDocument())

    act(() => {
      applyAppEvent(queryClient, {
        type: "chat.updated",
        resource: "chat",
        id: 8,
        changed: ["proposal"],
        payload: {
          action: "update_proposal",
          proposal_id: 1,
          job_status_proposal: pendingProposal({ id: 1, title: "Survey aqueduct route" })
        }
      })
    })

    expect(await screen.findByText("Survey aqueduct route")).toBeInTheDocument()
  })

  it("removes a pending proposal card live the moment an update_proposal broadcast confirms or rejects it", async () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(["chats", "8", "job_status"], {
      pending_proposals: [pendingProposal({ id: 1, title: "Survey aqueduct route" })],
      items: []
    })
    renderPanelWithClient(queryClient)

    expect(await screen.findByText("Survey aqueduct route")).toBeInTheDocument()

    act(() => {
      applyAppEvent(queryClient, {
        type: "chat.updated",
        resource: "chat",
        id: 8,
        changed: ["proposal"],
        payload: {
          action: "update_proposal",
          proposal_id: 1,
          job_status_proposal: pendingProposal({ id: 1, title: "Survey aqueduct route", state: "confirmed" })
        }
      })
    })

    await waitFor(() => expect(screen.queryByText("Survey aqueduct route")).not.toBeInTheDocument())
  })

  it("does not patch a different chat's job_status cache", async () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(["chats", "8", "job_status"], { pending_proposals: [], items: [] })
    renderPanelWithClient(queryClient)

    expect(await screen.findByText("No confirmed proposals yet.")).toBeVisible()

    act(() => {
      applyAppEvent(queryClient, {
        type: "chat.updated",
        resource: "chat",
        id: 99,
        changed: ["proposal"],
        payload: {
          action: "update_proposal",
          proposal_id: 2,
          job_status_proposal: pendingProposal({ id: 2, title: "Other chat's proposal" })
        }
      })
    })

    expect(queryClient.getQueryData(["chats", "8", "job_status"])).toMatchObject({ pending_proposals: [], items: [] })
    expect(screen.queryByText("Other chat's proposal")).not.toBeInTheDocument()
  })
})
