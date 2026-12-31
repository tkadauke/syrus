import { render, screen, waitFor } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import type { DashboardPayload } from "../api/dashboard"
import * as dashboardApi from "../api/dashboard"
import { DashboardContent, DashboardDependencyView, DashboardToolbar, graphSearchWithSmartFolder } from "./Dashboard"
import { mockMediaQuery } from "../test/app/viewport"
import { jsonResponse } from "../testSupport"

function serveGraph(nodes: ReturnType<typeof graphNode>[] = [], edges: { from_id: string; to_id: string }[] = []) {
  const requests: URL[] = []
  vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    const url = new URL(String(input), window.location.origin)
    if (url.pathname.endsWith("/graph")) requests.push(url)
    return jsonResponse({ nodes, edges, pagination: { has_more: false } })
  })
  return requests
}

afterEach(() => {
  vi.restoreAllMocks()
})

function buildJobPayload(): DashboardPayload {
  return {
    subject: "job",
    view: "dependencies",
    page: 1,
    per_page: 25,
    total: 0,
    total_pages: 1,
    counts: { jobs: 3, epics: 0, workflows: 0 },
    ownership_scope: { scope: "team", owner_user_id: null, owner_user: null },
    preferences: {
      sort: { column: "title", direction: "desc" },
      visible_columns: [],
      kanban_lanes: [],
      ownership_scope: "team",
      owner_user_id: null,
      owner_id: null
    },
    filter: null,
    controls: {
      views: ["list", "kanban", "dependencies"],
      ownership_scopes: [],
      owners: [],
      sort_columns: ["title"],
      sort_directions: ["asc", "desc"],
      columns: { required: [], optional: [] },
      kanban_lanes: [],
      filter_schema: [],
      filter_suggestions: []
    },
    landing_queue: { visible: false, paused: false, toggle_path: "", entries: [] },
    ownership: { scope: "team", owner_id: null, team_user_count: 0, badges_visible: false },
    smart_folders: [],
    active_smart_folder_id: null,
    items: [],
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

function buildEpicPayload(): DashboardPayload {
  return { ...buildJobPayload(), subject: "epic", counts: { jobs: 0, epics: 2, workflows: 0 } }
}

function graphNode(id: string, kind: "job" | "epic" = "job", label?: string) {
  return { id, kind, label: label ?? `${id} Label`, state: "open", epic_id: null, url: `/${id}`, is_focal: false }
}

function renderDependencyView(payload: DashboardPayload, graphSearch = "") {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={queryClient}>
      <MemoryRouter>
        <DashboardDependencyView payload={payload} graphSearch={graphSearch} />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("DashboardDependencyView", () => {
  it("shows no match message when nodes array is empty", async () => {
    serveGraph()

    renderDependencyView(buildJobPayload())

    await waitFor(() => {
      expect(screen.getByText("No jobs match this view.")).toBeInTheDocument()
    })
  })

  it("shows no match message for epics subject when nodes are empty", async () => {
    serveGraph()

    renderDependencyView(buildEpicPayload())

    await waitFor(() => {
      expect(screen.getByText("No epics match this view.")).toBeInTheDocument()
    })
  })

  it("renders graph nodes with caption hint when nodes exist but edges array is empty", async () => {
    const nodes = [graphNode("job_1", "job", "JOB-1 First job"), graphNode("job_2", "job", "JOB-2 Second job")]
    serveGraph(nodes)

    renderDependencyView(buildJobPayload())

    await waitFor(() => {
      expect(screen.getByText("No dependency relationships in the current view.")).toBeInTheDocument()
      expect(screen.getByText("JOB-1")).toBeInTheDocument()
      expect(screen.getByText("JOB-2")).toBeInTheDocument()
    })
    expect(screen.queryByText("No jobs match this view.")).not.toBeInTheDocument()
  })

  it("renders the graph when edges are present for jobs", async () => {
    // JobCompactCard parses "slug title" format — the ID becomes the slug rendered in the card
    const nodes = [graphNode("job_1", "job", "JOB-1 First job"), graphNode("job_2", "job", "JOB-2 Second job")]
    const edges = [{ from_id: "job_2", to_id: "job_1" }]
    serveGraph(nodes, edges)

    renderDependencyView(buildJobPayload())

    await waitFor(() => {
      expect(screen.getByText("JOB-1")).toBeInTheDocument()
      expect(screen.getByText("JOB-2")).toBeInTheDocument()
    })
  })

  it("requests only the epic graph for the epic subject", async () => {
    const requests = serveGraph()

    renderDependencyView(buildEpicPayload())

    await screen.findByText("No epics match this view.")
    expect(requests.map((url) => url.pathname)).toContain("/api/v1/app/epics/graph")
    expect(requests.map((url) => url.pathname)).not.toContain("/api/v1/app/jobs/graph")
  })

  it("requests only the job graph for the job subject", async () => {
    const requests = serveGraph()

    renderDependencyView(buildJobPayload())

    await screen.findByText("No jobs match this view.")
    expect(requests.map((url) => url.pathname)).toContain("/api/v1/app/jobs/graph")
    expect(requests.map((url) => url.pathname)).not.toContain("/api/v1/app/epics/graph")
  })

  it("shows load error when fetch fails", async () => {
    vi.spyOn(window, "fetch").mockRejectedValue(new Error("Network error"))

    renderDependencyView(buildJobPayload())

    await waitFor(() => {
      expect(screen.getByText("Unable to load dashboard.")).toBeInTheDocument()
    })
  })

  it("includes the repository and state filters in the graph request", async () => {
    const requests = serveGraph()

    renderDependencyView(buildJobPayload(), "?repo=acme%2Fwidgets&state=open")

    await screen.findByText("No jobs match this view.")
    const graph = requests.find((url) => url.pathname === "/api/v1/app/jobs/graph")
    expect(graph?.searchParams.get("repo")).toBe("acme/widgets")
    expect(graph?.searchParams.get("state")).toBe("open")
  })

  it("renders nothing for workflow subject", async () => {
    const payload = { ...buildJobPayload(), subject: "workflow" as const, counts: { jobs: 0, epics: 0, workflows: 5 } }

    const requests = serveGraph()
    const { container } = renderDependencyView(payload)

    // workflow subject should render null (no graph, no message)
    await waitFor(() => {
      expect(container.firstChild).toBeNull()
    })
    expect(requests).toEqual([])
  })
})

describe("graphSearchWithSmartFolder", () => {
  it("adds smart_folder_id when absent and no q filter", () => {
    expect(graphSearchWithSmartFolder("?subject=job", 5)).toBe("?subject=job&smart_folder_id=5")
  })

  it("does not add smart_folder_id when already present in search", () => {
    expect(graphSearchWithSmartFolder("?smart_folder_id=3&subject=job", 5)).toBe("?smart_folder_id=3&subject=job")
  })

  it("does not add smart_folder_id when q filter is active", () => {
    expect(graphSearchWithSmartFolder("?q=abc123&subject=job", 5)).toBe("?q=abc123&subject=job")
  })

  it("does not add smart_folder_id when activeSfId is null", () => {
    expect(graphSearchWithSmartFolder("?subject=job", null)).toBe("?subject=job")
  })

  it("handles empty raw search and adds smart_folder_id", () => {
    expect(graphSearchWithSmartFolder("", 7)).toBe("?smart_folder_id=7")
  })

  it("returns empty string when search is empty and activeSfId is null", () => {
    expect(graphSearchWithSmartFolder("", null)).toBe("")
  })
})

describe("dashboardChromeSearch", () => {
  it("keys chrome by smart folder while ignoring page changes", () => {
    expect(dashboardApi.dashboardChromeSearch("/dashboard/jobs", "?smart_folder_id=8&page=3&view=list&ownership_scope=team")).toBe(
      "?smart_folder_id=8&view=list&ownership_scope=team&subject=job"
    )
  })

  it("keeps filter params because they change filter chrome", () => {
    expect(dashboardApi.dashboardChromeSearch("/dashboard/jobs", "?smart_folder_id=8&q=abc123&view=list")).toBe(
      "?smart_folder_id=8&q=abc123&view=list&subject=job"
    )
  })
})

function buildToolbarPayload(view: DashboardPayload["view"] = "list"): DashboardPayload {
  return {
    subject: "job",
    view,
    page: 1,
    per_page: 25,
    total: 0,
    total_pages: 1,
    counts: { jobs: 0, epics: 0, workflows: 0 },
    ownership_scope: { scope: "team", owner_user_id: null, owner_user: null },
    preferences: {
      sort: { column: "title", direction: "desc" },
      visible_columns: [],
      kanban_lanes: [],
      ownership_scope: "team",
      owner_user_id: null,
      owner_id: null
    },
    filter: null,
    controls: {
      views: ["list", "kanban", "dependencies"],
      ownership_scopes: [],
      owners: [],
      sort_columns: ["title"],
      sort_directions: ["asc", "desc"],
      columns: { required: [], optional: [{ key: "owner", title: "Owner" }] },
      kanban_lanes: [{ key: "open", title: "Open" }],
      filter_schema: [],
      filter_suggestions: []
    },
    landing_queue: { visible: false, paused: false, toggle_path: "", entries: [] },
    ownership: { scope: "team", owner_id: null, team_user_count: 0, badges_visible: false },
    smart_folders: [],
    active_smart_folder_id: null,
    items: [],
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

function renderToolbar(payload: DashboardPayload, options: { isDesktop?: boolean } = {}) {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={queryClient}>
      <MemoryRouter>
        <DashboardToolbar payload={payload} pathname="/dashboard/jobs" search="" isDesktop={options.isDesktop} />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("DashboardToolbar", () => {
  it("renders column selector before the view tabs nav when in list view", () => {
    renderToolbar(buildToolbarPayload("list"))

    const nav = screen.getByRole("navigation", { name: "Dashboard view" })
    const columnsButton = screen.getByRole("button", { name: "Columns" })

    expect(columnsButton).toAppearBefore(nav)
  })

  it("renders kanban lanes selector before the view tabs nav when in kanban view", () => {
    renderToolbar(buildToolbarPayload("kanban"))

    const nav = screen.getByRole("navigation", { name: "Dashboard view" })
    const lanesButton = screen.getByRole("button", { name: "Kanban lanes" })

    expect(lanesButton).toAppearBefore(nav)
  })

  it("renders only the view tabs nav (no selector) when in dependencies view", () => {
    renderToolbar(buildToolbarPayload("dependencies"))

    expect(screen.getByRole("navigation", { name: "Dashboard view" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Columns" })).toBeNull()
    expect(screen.queryByRole("button", { name: "Kanban lanes" })).toBeNull()
  })

  it("renders dependencies tab on desktop", () => {
    renderToolbar(buildToolbarPayload("list"), { isDesktop: true })

    expect(screen.getByRole("link", { name: "dependencies" })).toBeInTheDocument()
  })

  it("hides dependencies tab on mobile", () => {
    renderToolbar(buildToolbarPayload("list"), { isDesktop: false })

    expect(screen.getByRole("link", { name: "List" })).toHaveAttribute("aria-current", "page")
    expect(screen.getByRole("link", { name: "Kanban" })).toHaveAttribute("href", expect.stringContaining("view=kanban"))
    expect(screen.queryByRole("link", { name: "dependencies" })).not.toBeInTheDocument()
  })
})

describe("DashboardContent — dependencies view on mobile", () => {
  it("shows unavailable message instead of graph on mobile", ({ onTestFinished }) => {
    onTestFinished(mockMediaQuery(false))
    const requests = serveGraph()

    const payload = buildToolbarPayload("dependencies")
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter>
          <DashboardContent payload={payload} pathname="/dashboard/jobs" prefix="" search="" />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(screen.getByText("The dependencies view is not available on mobile.")).toBeInTheDocument()
    expect(requests).toEqual([])
  })

  it("renders the graph (not the mobile message) on desktop", async ({ onTestFinished }) => {
    onTestFinished(mockMediaQuery(true))
    const requests = serveGraph()

    const payload = buildToolbarPayload("dependencies")
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter>
          <DashboardContent payload={payload} pathname="/dashboard/jobs" prefix="" search="" />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(screen.queryByText("The dependencies view is not available on mobile.")).not.toBeInTheDocument()
    expect(await screen.findByText("No jobs match this view.")).toBeVisible()
    expect(requests.map((url) => url.pathname)).toContain("/api/v1/app/jobs/graph")
  })
})
