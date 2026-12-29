import { render, screen } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import type { DashboardJobItem, DashboardPayload } from "../api/dashboard"
import { DashboardTable } from "./Dashboard"
import { PRIORITY_TONE } from "./dashboard/JobsTable"
import i18n from "../i18n"

// Only `id`, `priority`, `type`, `epic`, and `landing_queue_entry_key` are
// read by the priority cell path.
function jobItem(id: number, priority: string): DashboardJobItem {
  return { id, priority, type: "job", epic: null, landing_queue_entry_key: null } as unknown as DashboardJobItem
}

// Richer fixture for Kanban cards, which access title, repository, paths, etc.
function kanbanJobItem(id: number, priority: string): DashboardJobItem {
  return {
    id,
    priority,
    type: "job",
    epic: null,
    landing_queue_entry_key: null,
    title: `Job ${id}`,
    title_pending: false,
    needs_attention: false,
    owner_badge: null,
    pr_number: null,
    pr_url: null,
    summary_state: "running",
    active_workflow_trigger_kind: null,
    repository: { id: 1, slug: "owner/repo", repository_path: "/repos/1" },
    paths: { job_path: `/jobs/${id}`, source_path: `/jobs/${id}` }
  } as unknown as DashboardJobItem
}

function mobileJobItem(id: number, priority: string): DashboardJobItem {
  return {
    ...kanbanJobItem(id, priority),
    approved_at: "2026-07-31T12:00:00Z",
    created_at: "2026-07-31T12:00:00Z",
    started_at: "2026-07-31T12:00:00Z",
    kind: "direct",
    source_chat: null,
    state: "running",
    summary_state: "succeeded",
    tags: [],
    total_cost_usd: null,
    workflows_count: 1
  } as unknown as DashboardJobItem
}

function buildPayload(items: DashboardJobItem[]): DashboardPayload {
  return {
    subject: "job",
    view: "list",
    page: 1,
    per_page: 25,
    total: items.length,
    total_pages: 1,
    counts: { jobs: items.length, epics: 0, workflows: 0 },
    ownership_scope: { scope: "mine", owner_user_id: null, owner_user: null },
    preferences: {
      sort: { column: "priority", direction: "asc" },
      visible_columns: [],
      kanban_lanes: [],
      ownership_scope: "mine",
      owner_user_id: null,
      owner_id: null
    },
    filter: null,
    controls: {
      views: ["list"],
      ownership_scopes: [],
      owners: [],
      sort_columns: ["priority", "created_at"],
      sort_directions: ["asc", "desc"],
      columns: {
        required: [{ key: "priority", title: "Priority" }],
        optional: []
      },
      kanban_lanes: [],
      filter_schema: [],
      filter_suggestions: []
    },
    landing_queue: { visible: false, paused: false, toggle_path: "", entries: [] },
    ownership: { scope: "mine", owner_id: null, team_user_count: 1, badges_visible: false },
    smart_folders: [],
    active_smart_folder_id: null,
    items,
    lanes: [],
    kanban_limit: null,
    paths: {
      dashboard_path: "/dashboard",
      dashboard_jobs_path: "/dashboard/jobs",
      dashboard_epics_path: "/dashboard/epics",
      dashboard_workflows_path: "/dashboard/workflows",
      new_epic_path: "/epics/new",
      new_job_path: "/jobs/new",
      app_dashboard_path: "/api/v1/app/dashboard"
    }
  }
}

function renderTable(items: DashboardJobItem[]) {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={queryClient}>
      <MemoryRouter>
        <DashboardTable payload={buildPayload(items)} prefix="" setupStatus={null} />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function renderPayload(payload: DashboardPayload) {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={queryClient}>
      <MemoryRouter>
        <DashboardTable payload={payload} prefix="" setupStatus={null} />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

const originalMatchMedia = Object.getOwnPropertyDescriptor(window, "matchMedia")

afterEach(() => {
  vi.restoreAllMocks()
  if (originalMatchMedia) {
    Object.defineProperty(window, "matchMedia", originalMatchMedia)
  } else {
    Reflect.deleteProperty(window, "matchMedia")
  }
})

function mockMediaQuery(matches: boolean) {
  Object.defineProperty(window, "matchMedia", {
    configurable: true,
    writable: true,
    value: vi.fn((query: string) => ({
      matches,
      media: query,
      onchange: null,
      addEventListener: vi.fn(),
      removeEventListener: vi.fn(),
      addListener: vi.fn(),
      removeListener: vi.fn(),
      dispatchEvent: vi.fn()
    }))
  })
}

describe("PRIORITY_TONE", () => {
  it("maps urgent to red", () => {
    expect(PRIORITY_TONE["urgent"]).toBe("red")
  })

  it("maps high to amber", () => {
    expect(PRIORITY_TONE["high"]).toBe("amber")
  })

  it("maps low to blue", () => {
    expect(PRIORITY_TONE["low"]).toBe("blue")
  })

  it("has no entry for medium (empty cell for medium)", () => {
    expect(PRIORITY_TONE["medium"]).toBeUndefined()
  })
})

describe("urgent row highlight", () => {
  it("shows a red usage-limit warning on affected job rows", () => {
    const payload = buildPayload([
      {
        ...kanbanJobItem(1, "medium"),
        kind: "direct",
        state: "running",
        tags: [],
        workflows_count: 1,
        total_cost_usd: null,
        provider_availability: {
          provider: "codex",
          label: "Codex",
          model: null,
          state: "exhausted",
          open: true,
          usage_exhausted: true,
          retry_after: null,
          reason: "Provider usage limit exhausted.",
          message: "Codex usage limit reached. This item uses Codex until usage resets."
        }
      } as DashboardJobItem
    ])
    payload.preferences.visible_columns = ["title"]
    payload.controls.columns.required = [{ key: "title", title: "Title" }]

    renderPayload(payload)

    expect(screen.getByRole("img", { name: /Codex usage limit reached/ })).toBeInTheDocument()
  })

  it("shows a red provider mismatch pill next to the job slug", () => {
    const payload = buildPayload([
      {
        ...kanbanJobItem(1, "medium"),
        kind: "direct",
        state: "running",
        tags: [],
        workflows_count: 1,
        total_cost_usd: null,
        provider_mismatch: {
          job_provider: "codex",
          job_provider_label: "Codex",
          repository_provider: "claude",
          repository_provider_label: "Claude Code"
        }
      } as DashboardJobItem
    ])
    payload.preferences.visible_columns = ["title"]
    payload.controls.columns.required = [{ key: "title", title: "Title" }]

    renderPayload(payload)

    expect(screen.getByTitle("Job runs on Codex; repository default is Claude Code.")).toHaveTextContent("Codex")
  })

  it("shows no provider mismatch pill when the job has no mismatch", () => {
    const payload = buildPayload([
      {
        ...kanbanJobItem(1, "medium"),
        kind: "direct",
        state: "running",
        tags: [],
        workflows_count: 1,
        total_cost_usd: null,
        provider_mismatch: null
      } as DashboardJobItem
    ])
    payload.preferences.visible_columns = ["title"]
    payload.controls.columns.required = [{ key: "title", title: "Title" }]

    renderPayload(payload)

    expect(screen.queryByText("Codex")).not.toBeInTheDocument()
  })

  it("shows an availability warning for transient provider circuits", () => {
    const payload = buildPayload([
      {
        ...kanbanJobItem(1, "medium"),
        kind: "direct",
        state: "running",
        tags: [],
        workflows_count: 1,
        total_cost_usd: null,
        provider_availability: {
          provider: "codex",
          label: "Codex",
          model: null,
          state: "open",
          open: true,
          usage_exhausted: false,
          retry_after: null,
          reason: "Provider transient failures.",
          message: "Codex appears temporarily unavailable."
        }
      } as DashboardJobItem
    ])
    payload.preferences.visible_columns = ["title"]
    payload.controls.columns.required = [{ key: "title", title: "Title" }]

    renderPayload(payload)

    expect(screen.getByRole("img", { name: /temporarily unavailable/ })).toBeInTheDocument()
  })

  it("applies a red background to the desktop table row for urgent jobs", () => {
    renderTable([jobItem(1, "urgent")])
    const pill = screen.getByText("Urgent")
    const row = pill.closest("tr")
    expect(row?.className).toContain("bg-danger-surface")
  })

  it("does not apply a red background to high-priority rows", () => {
    renderTable([jobItem(2, "high")])
    const pill = screen.getByText("High")
    const row = pill.closest("tr")
    expect(row?.className ?? "").not.toContain("bg-danger-surface")
  })

  it("does not apply a red background to medium-priority rows", () => {
    const { container } = renderTable([jobItem(3, "medium")])
    const tbody = container.querySelector("tbody")
    const row = tbody?.querySelector("tr")
    expect(row?.className ?? "").not.toContain("bg-danger-surface")
  })

  it("renders the mobile jobs list edge-to-edge without a boxed card margin", () => {
    mockMediaQuery(false)
    renderTable([mobileJobItem(3, "medium")])

    const row = screen.getByRole("article", { name: "Job 3" })
    const list = row.parentElement?.parentElement

    expect(list?.className).toContain("border-y")
    expect(list?.className).toContain("sm:rounded")
    expect(list?.className).toContain("sm:border")
    expect(list?.className).not.toContain("rounded border")
  })
})

describe.each(["desktop", "mobile", "kanban"])("%s effective Job state", (view) => {
  function renderJob(overrides: Partial<DashboardJobItem>) {
    mockMediaQuery(view !== "mobile")
    const item = { ...mobileJobItem(1, "urgent"), ...overrides }
    const payload = buildPayload([item])
    payload.controls.columns.required.push({ key: "state", title: "State" })
    if (view === "kanban") {
      payload.view = "kanban"
      payload.lanes = [{ key: item.state, title: "Jobs", count: 1, items: [item] }]
    }
    return renderPayload(payload).container
  }

  it("keeps urgency separate from the single info spinner", () => {
    const container = renderJob({ state: "queued", summary_state: "running" })
    expect(screen.getByText("Running").closest("[data-work-tone]")).toHaveAttribute("data-work-tone", "info")
    expect(screen.getByText("Urgent")).toBeInTheDocument()
    expect(container.querySelectorAll("[data-work-motion=spin]")).toHaveLength(1)
    expect(container.querySelector("article, tbody tr")).toHaveClass("bg-danger-surface")
  })

  it.each(["running", "repairing"] as const)("keeps live %s work visible during a provider block", (effective_state) => {
    renderJob({
      state: "queued",
      summary_state: effective_state,
      start_blocked_reason: "provider_availability",
      work_status: { state: "queued", effective_state, active_work: effective_state, outcome: null }
    })
    expect(screen.getByText(effective_state === "running" ? "Running" : "Repairing").closest("[data-work-tone]")).toHaveAttribute("data-work-tone", "info")
    expect(screen.queryByText("Paused")).not.toBeInTheDocument()
    if (view === "kanban") expect(screen.getByText("Provider availability paused")).toBeInTheDocument()
  })

  it.each([
    ["cancelled", "Cancelled", "neutral"],
    ["external_pr_merged", "Merged", "success"],
    ["external_pr_closed", "Closed", "neutral"]
  ])("resolves %s before stale summary evidence", (closure_reason, label, tone) => {
    const container = renderJob({ state: "closed", summary_state: "preempted", closure_reason })
    expect(screen.getByText(label).closest("[data-work-tone]")).toHaveAttribute("data-work-tone", tone)
    expect(container.querySelector("[data-work-motion]")).toBeNull()
  })

  it("uses exactly one landing animation for an approved Job holding the lane", () => {
    const container = renderJob({ state: "approved", summary_state: "landing" })
    expect(screen.getByText("Landing")).toBeInTheDocument()
    expect(container.querySelectorAll("[data-work-motion=dock], [data-work-motion=fade]")).toHaveLength(1)
  })

  it("shows the landing failure instead of active landing", () => {
    const container = renderJob({ state: "landing", summary_state: "landing", landing_failure_reason: "Required checks failed" })
    expect(screen.getByText("Landing failed").closest("[data-work-tone]")).toHaveAttribute("data-work-tone", "danger")
    expect(screen.getByText("Required checks failed")).toBeInTheDocument()
    expect(container.querySelector("[data-work-motion]")).toBeNull()
  })
})

describe("urgent kanban card highlight", () => {
  function kanbanPayload(item: DashboardJobItem): DashboardPayload {
    return { ...buildPayload([item]), view: "kanban", lanes: [{ key: "running", title: "Running", count: 1, items: [item] }] }
  }

  it("applies a red background to the kanban card for urgent jobs", () => {
    const { container } = renderPayload(kanbanPayload(kanbanJobItem(1, "urgent")))
    const article = container.querySelector("article")
    expect(article?.className).toContain("bg-danger-surface")
  })

  it("does not apply a red background to the kanban card for high-priority jobs", () => {
    const { container } = renderPayload(kanbanPayload(kanbanJobItem(2, "high")))
    const article = container.querySelector("article")
    expect(article?.className ?? "").not.toContain("bg-danger-surface")
  })

  it("translates priority and dependency summaries into German", async () => {
    await i18n.changeLanguage("de")
    try {
      const item = {
        ...kanbanJobItem(3, "high"),
        active_workflow_trigger_kind: "initial",
        unsatisfied_dependency_count: 1,
        dependencies: [
          { id: 1, slug: "JOB-1", state: "closed", pending: false, succeeded: true },
          { id: 2, slug: "JOB-2", state: "closed", pending: false, succeeded: true }
        ]
      } as unknown as DashboardJobItem

      renderPayload(kanbanPayload(item))
      expect(screen.getByText("Hoch")).toBeInTheDocument()
      expect(screen.getByText("Läuft")).toBeInTheDocument()
      expect(screen.getByText("1/2 Abhängigkeiten blockiert")).toBeInTheDocument()
      expect(screen.getByLabelText("Auslöser des aktiven Workflows: Initial")).toBeInTheDocument()
    } finally {
      await i18n.changeLanguage("en")
    }
  })
})

describe("priority column rendering", () => {
  it("renders a red pill for urgent jobs", () => {
    renderTable([jobItem(1, "urgent")])
    const pill = screen.getByText("Urgent")
    expect(pill.closest("[data-status-pill]")).not.toBeNull()
    expect(pill.closest("[data-status-pill]")?.className).toContain("bg-danger-surface")
  })

  it("renders an amber pill for high-priority jobs", () => {
    renderTable([jobItem(2, "high")])
    const pill = screen.getByText("High")
    expect(pill.closest("[data-status-pill]")).not.toBeNull()
    expect(pill.closest("[data-status-pill]")?.className).toContain("bg-warning-surface")
  })

  it("renders an info pill for low-priority jobs", () => {
    renderTable([jobItem(3, "low")])
    const pill = screen.getByText("Low")
    expect(pill.closest("[data-status-pill]")).not.toBeNull()
    expect(pill.closest("[data-status-pill]")?.className).toContain("text-info")
  })

  it("renders no pill for medium-priority jobs", () => {
    renderTable([jobItem(4, "medium")])
    expect(screen.queryByText("medium")).toBeNull()
  })

  it("translates desktop priority pills into German", async () => {
    await i18n.changeLanguage("de")
    try {
      renderTable([jobItem(5, "urgent")])
      expect(screen.getByText("Dringend")).toBeInTheDocument()
      expect(screen.queryByText("urgent")).toBeNull()
    } finally {
      await i18n.changeLanguage("en")
    }
  })
})
