import { jsonResponse } from "../testSupport"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { afterEach, describe, expect, it, vi } from "vitest"
import { MemoryRouter, Route, Routes, useLocation } from "react-router-dom"
import type { EpicDetailJob, EpicDetailPayload } from "../api/epics"
import { EpicDetail, EpicDetailRoute, JobsSection } from "./EpicDetail"

function job(state: string, overrides: Partial<EpicDetailJob> = {}): EpicDetailJob {
  return {
    id: Math.random(),
    slug: "JOB-1",
    label: "JOB-1",
    title: "A job",
    path: "/jobs/1",
    state,
    landed: false,
    pr_number: null,
    pr_url: null,
    owner_user_id: null,
    owner_user: null,
    repository_slug: "owner/repo",
    ...overrides
  }
}

function detailPayload(overrides: Partial<EpicDetailPayload["epic"]> = {}): EpicDetailPayload {
  return {
    message: null,
    epic: {
      id: 3,
      number: 3,
      display_number: "EPIC-3",
      title: "Onboarding",
      description: "",
      state: "ready",
      landing: false,
      stuck: false,
      startable: true,
      can_unland: false,
      execution_blocked_on: [],
      owner: null,
      owned_by_current_user: false,
      claimable: true,
      claimed_at: null,
      github_issue_url: "",
      updated_at: new Date().toISOString(),
      archived: false,
      jobs_count: 0,
      epic_path: "/epics/3",
      owner_user_id: null,
      owner_status: "unclaimed",
      owner_user: null,
      repository: { id: 1, slug: "acme/widgets", repository_path: "/repositories/1", epic_dependency_policy: "linear" },
      max_commits_behind_base: null,
      furthest_behind_job_id: null,
      furthest_behind_job_path: null,
      epic_dependency_policy: "linear",
      resolved_epic_dependency_policy: "linear",
      ...overrides
    },
    summary: { done_jobs_count: 0, total_jobs_count: 0, dependency_edge_count: 0, blocked: false, blocked_reason: null, review_summary: null },
    state_transitions: [],
    graph: { empty: true, node_count: 0, epic_dependency_count: 0, job_blocker_count: 0, initially_open: false, nodes: [], edges: [] },
    dependencies: [],
    dependents: [],
    jobs: [],
    versions: [],
    paths: {
      dashboard_epics_path: "/dashboard/epics",
      edit_epic_path: "/epics/3/edit",
      app_state_path: "/api/v1/app/epics/3/state",
      app_start_path: "/api/v1/app/epics/3/start",
      app_archive_path: "/api/v1/app/epics/3/archive",
      app_claim_path: "/api/v1/app/epics/3/claim",
      app_unclaim_path: "/api/v1/app/epics/3/unclaim",
      app_reassign_path: "/api/v1/app/epics/3/reassign",
      app_dependencies_path: "/api/v1/app/epics/3/dependencies",
      app_unland_path: "/api/v1/app/epics/3/unland"
    }
  }
}

function renderDetail(payload: EpicDetailPayload) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter>
        <EpicDetail payload={payload} prefix="" />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("EpicDetail", () => {
  it("hides the machine marker from the Epic description", () => {
    renderDetail(detailPayload({ description: "<!-- syrus-epic: Onboarding -->\nVisible scope" }))

    expect(screen.getByText("Visible scope")).toBeInTheDocument()
    expect(screen.queryByText(/syrus-epic/)).not.toBeInTheDocument()
  })

  it("shows the empty state when the Epic description contains only a machine marker", () => {
    renderDetail(detailPayload({ description: "<!-- syrus-epic: Onboarding -->" }))

    expect(screen.getByText("(empty)")).toBeInTheDocument()
    expect(screen.queryByText(/syrus-epic/)).not.toBeInTheDocument()
  })

  it("canonicalizes slug routes so mutations update the displayed payload", async () => {
    const started = { message: "Started", epic: { id: 5, state: "in_progress", startable: false } }
    const initial = detailPayload({ id: 5, display_number: "EPIC-5" })
    initial.paths.app_start_path = "/api/v1/app/epics/5/start"
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((_input, init) => Promise.resolve(jsonResponse(init?.method === "POST" ? started : initial)))
    const client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })

    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/epics/EPIC-5"]}>
          <EpicLocationProbe />
          <Routes>
            <Route element={<EpicDetailRoute />} path="/epics/:id" />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    )

    await waitFor(() => expect(screen.getByTestId("epic-location")).toHaveTextContent("/epics/5"))
    fireEvent.click(screen.getByRole("button", { name: "Start implementing" }))
    await waitFor(() => expect(screen.queryByRole("button", { name: "Start implementing" })).not.toBeInTheDocument())
    expect(fetchSpy).toHaveBeenCalledWith(initial.paths.app_start_path, expect.objectContaining({ method: "POST" }))
  })

  it("uses responsive page gutters while keeping the header inset", async () => {
    const payload = detailPayload({ title: "Mobile gutter audit" })
    payload.jobs = [job("ready")]
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload))

    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/epics/3"]}>
          <Routes>
            <Route element={<EpicDetailRoute />} path="/epics/:id" />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    )

    await screen.findByText("Mobile gutter audit")
    const main = screen.getByRole("main")
    expect(main).toHaveClass("px-0", "sm:px-[var(--space-page-x)]")
    expect(main).not.toHaveClass("px-[var(--space-page-x)]")

    const header = main.querySelector("header")
    expect(header).toHaveAttribute("data-page-header-layout", "stacked")
    expect(header).toHaveClass("px-4", "sm:px-0", "block", "space-y-3")
    expect(header).not.toHaveClass("flex", "justify-between")

    fireEvent.click(screen.getByRole("button", { name: "Jobs (1)" }))
    const jobsSection = screen.getByRole("heading", { name: "Jobs" }).closest("section")
    expect(jobsSection).not.toHaveClass("px-4", "sm:px-0")
  })

  it("organizes peer Epic workspaces behind shared underline tabs", async () => {
    const payload = detailPayload({ description: "Coordinate the rollout across the child jobs." })
    payload.jobs = [job("open")]
    payload.graph = {
      empty: false,
      node_count: 2,
      epic_dependency_count: 1,
      job_blocker_count: 0,
      initially_open: true,
      nodes: [
        { id: "epic_3", kind: "epic", label: "EPIC-3 Onboarding", state: "ready", epic_id: null, url: "/epics/3", is_focal: true },
        { id: "epic_4", kind: "epic", label: "EPIC-4 Follow-up", state: "ready", epic_id: null, url: "/epics/4", is_focal: false }
      ],
      edges: [{ from_id: "epic_3", to_id: "epic_4" }]
    }
    payload.versions = [
      {
        id: 1,
        actor: { id: 2, email_address: "operator@example.com" },
        created_at: "2026-07-30T12:00:00Z",
        title_before: "Old title",
        title_after: "Onboarding",
        description_before: null,
        description_after: null
      }
    ]
    vi.spyOn(window, "fetch").mockImplementation((input) =>
      Promise.resolve(String(input).endsWith("/history") ? jsonResponse({ versions: payload.versions }) : jsonResponse({ provider_availability: {} }))
    )

    renderDetail(payload)

    const tabs = screen.getByRole("navigation", { name: "Epic sections" })
    expect(within(tabs).getByRole("button", { name: "Overview" })).toHaveClass("border-brand")
    expect(within(tabs).getByRole("button", { name: "Jobs (1)" })).toBeInTheDocument()
    expect(within(tabs).getByRole("button", { name: "Dependencies" })).toBeInTheDocument()
    expect(within(tabs).getByRole("button", { name: "History" })).toBeInTheDocument()
    expect(screen.getByText("Coordinate the rollout across the child jobs.")).toBeInTheDocument()
    expect(screen.queryByRole("heading", { name: "Jobs" })).not.toBeInTheDocument()

    fireEvent.click(within(tabs).getByRole("button", { name: "Jobs (1)" }))
    expect(within(tabs).getByRole("button", { name: "Jobs (1)" })).toHaveClass("border-brand")
    expect(screen.getByRole("heading", { name: "Jobs" })).toBeInTheDocument()
    expect(screen.queryByRole("heading", { name: "Details" })).not.toBeInTheDocument()

    fireEvent.click(within(tabs).getByRole("button", { name: "Dependencies" }))
    expect(screen.getByText("Dependency graph")).toBeInTheDocument()
    expect(screen.getByRole("heading", { name: "Dependencies" })).toBeInTheDocument()

    fireEvent.click(within(tabs).getByRole("button", { name: "History" }))
    expect(within(tabs).getByRole("button", { name: "History" })).toHaveClass("border-brand")
    expect(await screen.findByText("Old title")).toBeInTheDocument()
  })

  it("shows derived landing on linked Epics and keeps dependency controls", () => {
    const payload = detailPayload()
    const linked = { state: "in_progress", work_status: { state: "in_progress", effective_state: "landing", outcome: null } } as const
    payload.dependencies = [{ ...linked, epic_id: 4, title: "Upstream", url: "/epics/4" }]
    payload.dependents = [{ ...linked, epic_id: 5, title: "Downstream", url: "/epics/5" }]
    renderDetail(payload)
    fireEvent.click(screen.getByRole("button", { name: "Dependencies" }))
    for (const name of ["Upstream", "Downstream"]) {
      const row = screen.getByRole("link", { name }).closest("li")!
      expect(within(row).getByText("Landing").closest("[data-work-tone]")).toHaveAttribute("data-work-tone", "info")
    }
    expect(screen.getByRole("button", { name: /Remove.*Upstream/i })).toBeEnabled()
  })

  it("shows the Epic's own state when no child Job is landing", () => {
    renderDetail(detailPayload({ state: "in_progress", landing: false }))

    expect(screen.getByText("In progress")).toBeInTheDocument()
    expect(screen.queryByText("Landing")).not.toBeInTheDocument()
  })

  it("shows landing as the apparent status when a child Job is landing", () => {
    renderDetail(detailPayload({ state: "in_progress", landing: true }))

    expect(screen.getByText("Landing")).toBeInTheDocument()
    expect(screen.queryByText("In progress")).not.toBeInTheDocument()
  })

  it("stacks the detail header rows with long metadata and a failed merge-train banner", () => {
    const payload = detailPayload({
      title: "A deliberately long Epic title that should stay in the first stacked header row without distributing metadata",
      repository: {
        id: 1,
        slug: "very-long-owner-name/very-long-repository-name-with-many-segments",
        repository_path: "/repositories/1",
        epic_dependency_policy: "linear"
      }
    })
    payload.origin_chat = { chat_session_id: 7, message_id: 42 }
    payload.jobs = [job("ready"), job("done", { landed: true })]
    payload.summary = {
      ...payload.summary,
      total_jobs_count: 2,
      done_jobs_count: 1,
      dependency_edge_count: 4,
      blocked: true,
      blocked_reason: { key: "waiting_epic_siblings" }
    }
    payload.merge_train_status = {
      id: 22,
      state: "failed",
      phase: "failed",
      branch: "syrus/merge-train/very-long-integration-branch-name-that-must-wrap",
      member_count: 2,
      workflow_id: 99,
      workflow_state: "failed",
      current_step_kind: "merge_train_land",
      current_step_label: "Merge train land",
      reconciliation: null,
      failure_reason: "Base moved while the merge train was landing"
    }
    renderDetail(payload)

    const header = screen.getByRole("heading", { name: /deliberately long Epic title/ }).closest("header")
    expect(header).toHaveAttribute("data-page-header-layout", "stacked")
    expect(header).toHaveClass("block", "space-y-3")
    expect(header).not.toHaveClass("flex", "justify-between")

    const rows = Array.from(header?.children || [])
    expect(rows).toHaveLength(4)
    expect(within(rows[0] as HTMLElement).getByText(/deliberately long Epic title/)).toBeInTheDocument()
    expect(within(rows[0] as HTMLElement).getByText("Ready")).toBeInTheDocument()
    expect(within(rows[1] as HTMLElement).getByRole("link", { name: "very-long-owner-name/very-long-repository-name-with-many-segments" })).toBeInTheDocument()
    expect(within(rows[1] as HTMLElement).getByRole("link", { name: /view in chat/i })).toBeInTheDocument()
    expect(within(rows[2] as HTMLElement).getByRole("button", { name: "Start implementing" })).toBeInTheDocument()
    expect(within(rows[3] as HTMLElement).getByText("Merge train needs attention")).toBeInTheDocument()
    expect(within(rows[3] as HTMLElement).getByText(/Base moved while the merge train was landing/)).toBeInTheDocument()
  })
})

function EpicLocationProbe() {
  const location = useLocation()
  return (
    <div data-testid="epic-location">
      {location.pathname}
      {location.search}
    </div>
  )
}

describe("EpicDetail origin_chat link", () => {
  it("renders a View in Chat link when origin_chat is present", () => {
    const payload = detailPayload()
    payload.origin_chat = { chat_session_id: 7, message_id: 42 }
    renderDetail(payload)

    const link = screen.getByRole("link", { name: /view in chat/i })
    expect(link).toBeInTheDocument()
    expect(link).toHaveAttribute("href", "/chats/7#message-42")
  })

  it("omits the View in Chat link when origin_chat is absent", () => {
    renderDetail(detailPayload())

    expect(screen.queryByRole("link", { name: /view in chat/i })).not.toBeInTheDocument()
  })
})

describe("EpicDetail state transition confirm", () => {
  afterEach(() => vi.restoreAllMocks())

  function payloadWithTransition(confirmMessage: string | null) {
    const payload = detailPayload({ startable: false })
    payload.state_transitions = [{ label: "Close", target_state: "done", confirm: confirmMessage }]
    return payload
  }

  it("shows a ConfirmDialog before firing the state transition when confirm is set", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse(detailPayload()))
    renderDetail(payloadWithTransition("Close this epic?"))

    fireEvent.click(screen.getByRole("button", { name: "More actions" }))
    fireEvent.click(screen.getByRole("menuitem", { name: "Close" }))

    await waitFor(() => expect(screen.getByRole("dialog")).toBeInTheDocument())
    expect(screen.getByText("Close this epic?")).toBeInTheDocument()
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/epics/3/state", expect.objectContaining({ method: "PATCH" }))
  })

  it("fires the transition request when the operator confirms", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse(detailPayload()))
    renderDetail(payloadWithTransition("Close this epic?"))

    fireEvent.click(screen.getByRole("button", { name: "More actions" }))
    fireEvent.click(screen.getByRole("menuitem", { name: "Close" }))
    await waitFor(() => screen.getByRole("button", { name: "Confirm" }))
    await act(async () => screen.getByRole("button", { name: "Confirm" }).click())

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/epics/3/state", expect.objectContaining({ method: "PATCH" })))
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
  })

  it("does not fire the request when the operator cancels", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse(detailPayload()))
    renderDetail(payloadWithTransition("Close this epic?"))

    fireEvent.click(screen.getByRole("button", { name: "More actions" }))
    fireEvent.click(screen.getByRole("menuitem", { name: "Close" }))
    await waitFor(() => screen.getByRole("button", { name: "Cancel" }))
    await act(async () => screen.getByRole("button", { name: "Cancel" }).click())

    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/epics/3/state", expect.objectContaining({ method: "PATCH" }))
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
  })

  it("fires the transition immediately when confirm is null", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse(detailPayload()))
    renderDetail(payloadWithTransition(null))

    fireEvent.click(screen.getByRole("button", { name: "More actions" }))
    await act(async () => fireEvent.click(screen.getByRole("menuitem", { name: "Close" })))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/epics/3/state", expect.objectContaining({ method: "PATCH" })))
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
  })
})

describe("EpicDetail unland preflight", () => {
  afterEach(() => vi.restoreAllMocks())

  it("shows the complete preflight plan before starting mutable rollback work", async () => {
    const payload = detailPayload({ state: "done", startable: false, can_unland: true })
    const plan = {
      subject: "EPIC-3",
      affected: ["EPIC-3", "JOB-4"],
      base_sha: "base",
      commits: ["abc123"],
      files: ["app/example.rb"],
      dependents: ["JOB-9"],
      deployment_stages: { "JOB-4": ["production"] },
      warnings: ["Downstream dependent work exists"]
    }
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(plan))
    renderDetail(payload)

    fireEvent.click(screen.getByRole("button", { name: "Unland Epic" }))

    const dialog = await screen.findByRole("dialog")
    for (const detail of ["EPIC-3, JOB-4", "abc123", "app/example.rb", "JOB-9", "production", "Fast unland graders: None"]) {
      expect(
        within(dialog)
          .getAllByRole("listitem")
          .some((item) => item.textContent?.includes(detail)),
        detail
      ).toBe(true)
    }
    expect(dialog).toHaveTextContent(plan.warnings[0])
    expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/epics/3/unland", expect.objectContaining({ credentials: "same-origin" }))
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/epics/3/unland", expect.objectContaining({ method: "POST" }))
  })

  it("hides the control when unlanding is unavailable", () => {
    const payload = detailPayload({ state: "done", startable: false, can_unland: false })
    payload.unland = { available: false, state: null, rollback_job: null }
    payload.paths = { ...payload.paths, app_unland_path: null }
    renderDetail(payload)

    expect(screen.queryByRole("button", { name: "Unland Epic" })).not.toBeInTheDocument()
  })

  it("hides the control when the operator cannot mutate the Epic", () => {
    renderDetail(detailPayload({ state: "done", startable: false, can_unland: false }))

    expect(screen.queryByRole("button", { name: "Unland Epic" })).not.toBeInTheDocument()
  })
})

describe("EpicDetail start implementing", () => {
  afterEach(() => vi.restoreAllMocks())

  it("shows Start implementing for a startable Epic and POSTs to the start path", async () => {
    const started = detailPayload({ state: "in_progress", startable: false })
    started.message = "Epic started — ready child Jobs are dispatching."
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(started))
    renderDetail(detailPayload())

    fireEvent.click(screen.getByRole("button", { name: "Start implementing" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/epics/3/start", expect.objectContaining({ method: "POST" })))
  })

  it("hides Start implementing when the Epic is not startable", () => {
    renderDetail(detailPayload({ state: "in_progress", startable: false }))

    expect(screen.queryByRole("button", { name: "Start implementing" })).not.toBeInTheDocument()
  })

  it("explains when an in-progress Epic's children are blocked on dependencies", () => {
    renderDetail(detailPayload({ state: "in_progress", startable: false, execution_blocked_on: ["Pave the road first", "JOB-19"] }))

    expect(screen.queryByRole("button", { name: "Start implementing" })).not.toBeInTheDocument()
    expect(screen.getByText("Implementation started; child Jobs are waiting on Pave the road first, JOB-19")).toBeInTheDocument()
  })

  it("names an overlapping upstream Epic once in the waiting message", () => {
    renderDetail(detailPayload({ state: "in_progress", startable: false, execution_blocked_on: ["Deliver marble"] }))

    const message = screen.getByText("Implementation started; child Jobs are waiting on Deliver marble")
    expect(message.textContent?.match(/Deliver marble/g)).toHaveLength(1)
  })

  it("does not show the waiting hint when execution is unblocked", () => {
    renderDetail(detailPayload({ execution_blocked_on: [] }))

    expect(screen.queryByText(/^Waiting on /)).not.toBeInTheDocument()
  })
})

describe("EpicDetail dependency graph", () => {
  it("keeps a wide graph inside a horizontal scroll region", () => {
    const payload = detailPayload({ startable: false })
    payload.graph = {
      empty: false,
      node_count: 2,
      epic_dependency_count: 1,
      job_blocker_count: 0,
      initially_open: true,
      nodes: [
        {
          id: "epic_3",
          kind: "epic",
          label: "EPIC-3 Onboarding",
          state: "ready",
          epic_id: null,
          url: "/epics/3",
          is_focal: true
        },
        {
          id: "epic_4",
          kind: "epic",
          label: "EPIC-4 Follow-up",
          state: "ready",
          epic_id: null,
          url: "/epics/4",
          is_focal: false
        }
      ],
      edges: [{ from_id: "epic_3", to_id: "epic_4" }]
    }

    renderDetail(payload)

    fireEvent.click(screen.getByRole("button", { name: "Dependencies" }))
    expect(screen.getByLabelText("Dependency graph scroll region")).toHaveClass("overflow-x-auto")
  })
})

describe("Epic progress and member statuses", () => {
  it("shows an empty summary without segments or count chips", () => {
    renderDetail(detailPayload())
    expect(screen.getByText("No Jobs")).toBeInTheDocument()
    expect(document.querySelector(".work-progress")).toBeNull()
    fireEvent.click(screen.getByRole("button", { name: "Jobs (0)" }))
    expect(screen.getByText("No Jobs in this Epic.")).toBeInTheDocument()
  })

  it("uses the same normalized outcomes for member rows, chips and accessible progress", () => {
    const payload = detailPayload({ state: "in_progress", landing: true })
    payload.jobs = [
      job("closed", { work_status: { state: "closed", effective_state: "merged", outcome: "merged" } }),
      job("closed", { work_status: { state: "closed", effective_state: "merged", outcome: "merged" } }),
      job("closed", { work_status: { state: "closed", effective_state: "closed", outcome: "neutral" } }),
      job("closed", { work_status: { state: "closed", effective_state: "gave_up", outcome: "gave_up" } }),
      job("queued"),
      job("running"),
      job("approved", { work_status: { state: "approved", effective_state: "landing", active_work: "landing", outcome: null } }),
      job("blocked_by_epic")
    ].map((item, index) => ({ ...item, id: index + 1, slug: `JOB-${index + 1}`, title: `Task ${index + 1}` }))
    payload.epic.jobs_count = 8
    payload.provider_availability = {}
    payload.summary.total_jobs_count = 8
    payload.summary.done_jobs_count = 2
    renderDetail(payload)

    const progress = screen.getByLabelText(/Merged · 2 of 8/)
    expect(progress).toHaveAttribute(
      "aria-label",
      "Merged · 2 of 8, Closed · 1 of 8, Gave up · 1 of 8, Queued · 1 of 8, Running · 1 of 8, Landing · 1 of 8, Blocked by Epic · 1 of 8"
    )
    expect(progress.firstElementChild?.children).toHaveLength(7)
    expect(progress.firstElementChild?.firstElementChild).toHaveStyle({ width: "25%" })
    fireEvent.click(progress)
    expect(progress.closest("details")).toHaveAttribute("open")

    const chips = Array.from(document.querySelectorAll("[data-work-tone]")).filter((pill) => pill.querySelector(".tabular-nums"))
    expect(chips.map((chip) => chip.textContent)).toEqual(["Merged2", "Closed1", "Gave up1", "Queued1", "Running1", "Landing1", "Blocked by Epic1"])
    fireEvent.click(screen.getByRole("button", { name: "Jobs (8)" }))
    const rows = screen.getAllByRole("link", { name: /^Task / }).map((link) => link.closest("li")!)
    expect(rows.map((row) => row.querySelector("[data-work-tone]")?.textContent)).toEqual([
      "Merged",
      "Merged",
      "Closed",
      "Gave up",
      "Queued",
      "Running",
      "Landing",
      "Blocked by Epic"
    ])
    expect(rows[4].querySelector("[data-work-motion]")).toBeNull()
    expect(rows[5].querySelectorAll('[data-work-motion="spin"]')).toHaveLength(1)
    expect(rows[6].querySelectorAll('[data-work-motion="fade"]')).toHaveLength(1)
    expect(rows[6].querySelector('[data-work-motion="dock"]')).toBeNull()
  })

  it("includes unmaterialized Jobs in the progress denominator and pending chip", () => {
    const payload = detailPayload()
    payload.jobs = [job("approved")]
    payload.summary.total_jobs_count = 4
    renderDetail(payload)
    expect(screen.getByLabelText("Approved · 1 of 4, Pending · 3 of 4")).toBeInTheDocument()
    expect(screen.getByText("Pending")).toHaveTextContent("Pending3")
  })
})

describe("JobsSection", () => {
  it("renders an Add Job link in the header pointing to the new-job form", () => {
    render(
      <MemoryRouter>
        <JobsSection jobs={[]} newJobPath="/jobs/new?repository_id=42" prefix="" />
      </MemoryRouter>
    )
    const link = screen.getByRole("link", { name: "+ Add Job" })
    expect(link).toBeInTheDocument()
    expect(link).toHaveAttribute("href", "/jobs/new?repository_id=42")
  })

  it("prefixes the Add Job link when inside app-shell", () => {
    render(
      <MemoryRouter>
        <JobsSection jobs={[]} newJobPath="/jobs/new?repository_id=7" prefix="/app-shell" />
      </MemoryRouter>
    )
    const link = screen.getByRole("link", { name: "+ Add Job" })
    expect(link).toHaveAttribute("href", "/app-shell/jobs/new?repository_id=7")
  })

  it("renders a state pill for each job row", () => {
    const jobs = [job("queued"), job("merged"), job("approved")]
    render(
      <MemoryRouter>
        <JobsSection jobs={jobs} newJobPath="/jobs/new" prefix="" />
      </MemoryRouter>
    )
    expect(screen.getByText("Queued")).toBeInTheDocument()
    expect(screen.getByText("Merged")).toBeInTheDocument()
    expect(screen.getByText("Approved")).toBeInTheDocument()
  })

  it("shows the empty state when there are no jobs", () => {
    render(
      <MemoryRouter>
        <JobsSection jobs={[]} newJobPath="/jobs/new" prefix="" />
      </MemoryRouter>
    )
    expect(screen.getByText("No Jobs in this Epic.")).toBeInTheDocument()
  })

  it("renders the job slug as a copyable button", () => {
    const jobs = [job("open", { id: 42, slug: "JOB-42" })]
    render(
      <MemoryRouter>
        <JobsSection jobs={jobs} newJobPath="/jobs/new" prefix="" />
      </MemoryRouter>
    )
    expect(screen.getByRole("button", { name: /JOB-42/ })).toBeInTheDocument()
  })

  it("renders a PR link when pr_number and pr_url are present", () => {
    const jobs = [job("open", { id: 7, slug: "JOB-7", pr_number: 99, pr_url: "https://github.com/acme/repo/pull/99" })]
    render(
      <MemoryRouter>
        <JobsSection jobs={jobs} newJobPath="/jobs/new" prefix="" />
      </MemoryRouter>
    )
    const prLink = screen.getByRole("link", { name: "PR #99" })
    expect(prLink).toBeInTheDocument()
    expect(prLink).toHaveAttribute("href", "https://github.com/acme/repo/pull/99")
  })

  it("omits the PR link when pr_number is absent", () => {
    const jobs = [job("open", { pr_number: null, pr_url: null })]
    render(
      <MemoryRouter>
        <JobsSection jobs={jobs} newJobPath="/jobs/new" prefix="" />
      </MemoryRouter>
    )
    expect(screen.queryByText(/PR #/)).not.toBeInTheDocument()
  })

  it("shows the issue label in the second row for issue-sourced jobs", () => {
    const jobs = [job("open", { slug: "JOB-5", label: "#12" })]
    render(
      <MemoryRouter>
        <JobsSection jobs={jobs} newJobPath="/jobs/new" prefix="" />
      </MemoryRouter>
    )
    expect(screen.getByText("#12")).toBeInTheDocument()
  })

  it("omits the second-row label for direct jobs", () => {
    const jobs = [job("open", { slug: "JOB-5", label: "Direct" })]
    render(
      <MemoryRouter>
        <JobsSection jobs={jobs} newJobPath="/jobs/new" prefix="" />
      </MemoryRouter>
    )
    expect(screen.queryByText("Direct")).not.toBeInTheDocument()
  })

  it("does not render owner email addresses", () => {
    const owner = { id: 1, email_address: "alice@example.com" }
    const jobs = [job("open", { owner_user_id: 1, owner_user: owner })]
    render(
      <MemoryRouter>
        <JobsSection jobs={jobs} newJobPath="/jobs/new" prefix="" />
      </MemoryRouter>
    )
    expect(screen.queryByText("alice@example.com")).not.toBeInTheDocument()
  })

  it("renders a plain job list regardless of per-job deployment stage data", () => {
    const jobs = [
      job("closed", {
        landed: true,
        deployment_stages: [
          { name: "staging", label: "Staging", reached: true, reached_at: "2026-07-30T12:00:00Z", tag_sha: "abc123" },
          { name: "production", label: "Production", reached: false, reached_at: null, tag_sha: null }
        ]
      })
    ]
    render(
      <MemoryRouter>
        <JobsSection jobs={jobs} newJobPath="/jobs/new" prefix="" />
      </MemoryRouter>
    )

    expect(screen.queryByRole("columnheader")).not.toBeInTheDocument()
    expect(screen.getByText("Closed")).toBeInTheDocument()
    expect(screen.queryByText("Staging")).not.toBeInTheDocument()
  })
})

describe("EpicDetail deployment stages panel", () => {
  it("renders the aggregate deployment stage pipeline as the first item in Details", () => {
    const payload = detailPayload()
    payload.deployment_stages = [
      { name: "staging", label: "On Staging", reached_count: 3, total: 3, reached_at: "2026-07-30T12:00:00Z" },
      { name: "production", label: "In Production", reached_count: 1, total: 3, reached_at: null },
      { name: "public", label: "Released to Public", reached_count: 0, total: 3, reached_at: null }
    ]

    renderDetail(payload)

    const details = screen.getByRole("heading", { name: "Details" }).closest("section")!
    const pipeline = screen.getByTestId("epic-deployment-stage-pipeline")
    expect(details).toContainElement(pipeline)
    expect(details.children[0]).toHaveTextContent("Details")
    expect(details.children[1]).toContainElement(pipeline)

    expect(pipeline.querySelector("li[data-state='reached']")).not.toBeNull()
    const partialStage = pipeline.querySelector("li[data-state='partial']")
    expect(partialStage).not.toBeNull()
    expect(partialStage!.querySelector(".w-1\\/2")).not.toBeNull()
    expect(pipeline.querySelector("li[data-state='pending']")).not.toBeNull()

    const owner = screen.getByText("Owner")
    expect(pipeline.compareDocumentPosition(owner) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
  })

  it("omits the Jobs table's stage columns now that stages live in the Details panel", () => {
    const payload = detailPayload()
    payload.deployment_stages = [{ name: "staging", label: "On Staging", reached_count: 1, total: 1, reached_at: "2026-07-30T12:00:00Z" }]
    payload.jobs = [job("closed", { landed: true })]

    renderDetail(payload)

    expect(screen.queryByRole("columnheader")).not.toBeInTheDocument()
  })

  it("omits the pipeline entirely when the epic has no aggregate deployment stages", () => {
    renderDetail(detailPayload())

    expect(screen.queryByTestId("epic-deployment-stage-pipeline")).not.toBeInTheDocument()
  })
})
