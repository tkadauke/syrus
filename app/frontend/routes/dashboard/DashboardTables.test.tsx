import { ActionScope, useActionContext } from "../../actions/ActionScope"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import type { ReactNode } from "react"
import { afterEach, beforeAll, describe, expect, it, vi } from "vitest"
import { MemoryRouter } from "react-router-dom"
import { EpicsTable, WorkflowsTable } from "./EpicWorkflowTables"
import { JobsDashboardTable } from "./JobsTable"
import type { DashboardEpicItem, DashboardJobItem, DashboardPayload, DashboardRepository, DashboardWorkflowItem } from "../../api/dashboard"
import type { DashboardSortState } from "./helpers"

import { registerPluginContribution } from "../../pluginContributionRegistry"
import { jsonResponse } from "../../testSupport"

// jsdom does not load the Tailwind utility sheet.
beforeAll(() => {
  const style = document.createElement("style")
  style.textContent = ".hidden { display: none }"
  document.head.append(style)
  return () => style.remove()
})

registerPluginContribution("ui_slot", "test", "Notice", {
  default: ({ message }: { message: string }) => <div role="status">{message}</div>
})
registerPluginContribution("ui_slot", "test", "HiddenNotice", { default: () => null })

const repository: DashboardRepository = {
  id: 1,
  repository_path: "/repositories/1",
  slug: "acme/widgets",
  multiple_members: false
}

const controls = {
  views: [],
  ownership_scopes: [],
  owners: [],
  priorities: [
    { value: "urgent", label: "Urgent" },
    { value: "medium", label: "Medium" }
  ],
  sort_columns: [],
  sort_directions: [],
  columns: { required: [], optional: [] },
  kanban_lanes: [],
  filter_schema: [],
  filter_suggestions: []
} satisfies DashboardPayload["controls"]

// A jobs `controls` fixture with a real required/optional split, for the
// column drag-reorder tests below -- required columns (checkbox, issue)
// must stay pinned and undraggable regardless of where they sit in the
// `columns` prop the parent passes.
const jobControls = {
  ...controls,
  columns: {
    required: [
      { key: "checkbox", title: "Checkbox" },
      { key: "issue", title: "Issue" }
    ],
    optional: [
      { key: "state", title: "State" },
      { key: "repository", title: "Repository" }
    ]
  }
} satisfies DashboardPayload["controls"]

function dataTransfer() {
  return { dropEffect: "", effectAllowed: "", getData: vi.fn(), setData: vi.fn() }
}

function renderWithProviders(children: ReactNode) {
  return render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter>{children}</MemoryRouter>
    </QueryClientProvider>
  )
}

function sortState(overrides: Partial<DashboardSortState> = {}): DashboardSortState {
  return {
    column: "title",
    direction: "asc",
    onSort: vi.fn(),
    pending: false,
    sortableColumns: ["title", "state", "landing_queue_position", "started_at", "finished_at"],
    ...overrides
  }
}

function job(overrides: Partial<DashboardJobItem> = {}): DashboardJobItem {
  return {
    type: "job",
    id: 1,
    kind: "issue",
    title: "Fix widgets",
    state: "open",
    summary_state: "running",
    closure_reason: null,
    validity: "valid",
    priority: "medium",
    agent_provider: "codex",
    total_cost_usd: null,
    issue_number: 12,
    issue_url: "https://github.com/acme/widgets/issues/12",
    branch_name: "syrus/job-1",
    pr_number: null,
    active_workflow_trigger_kind: "initial",
    latest_workflow_id: 4,
    latest_workflow_trigger_kind: "initial",
    pr_url: null,
    latest_workflow_state: "running",
    landing_queue_position: null,
    landing_queue_blocked_reason: null,
    landing_queue_wait_reason: null,
    landing_queue_entry_key: null,
    blocked_reason: null,
    created_at: "2026-01-01T00:00:00Z",
    updated_at: "2026-01-02T00:00:00Z",
    started_at: "2026-01-01T01:00:00Z",
    finished_at: null,
    approved_at: null,
    owner_user_id: null,
    owner_user: null,
    claimed_at: null,
    claimed_by_user: null,
    claimed_by_current_user: false,
    dependencies_overridden_at: null,
    unsatisfied_dependency_count: 0,
    last_feedback_addressed_at: null,
    last_seen_comment_at: null,
    pr_mergeable_checked_at: null,
    commits_behind_base: null,
    workflows_count: 1,
    repository,
    epic: null,
    owner_badge: null,
    tags: [],
    source_chat: null,
    needs_attention: false,
    needs_attention_reason: null,
    start_blocked_reason: null,
    start_blocked_at: null,
    paths: { job_path: `/jobs/${overrides.id ?? 1}` },
    ...overrides
  }
}

function epic(overrides: Partial<DashboardEpicItem> = {}): DashboardEpicItem {
  return {
    type: "epic",
    id: 1,
    number: 1,
    display_number: "EPIC-1",
    title: "Widget reliability",
    description: "Keep widgets steady",
    state: "open",
    landing: false,
    stuck: false,
    all_jobs_closed: false,
    owned_by_current_user: false,
    claimable: true,
    owner_badge: null,
    claimed_at: null,
    auto_approve_mode: "manual",
    owner_user_id: null,
    owner_status: "unclaimed",
    jobs_count: 2,
    landed_jobs_count: 0,
    job_state_counts: { implemented: 1 },
    execution_blocked_on: [],
    max_commits_behind_base: null,
    created_at: "2026-01-01T00:00:00Z",
    updated_at: "2026-01-02T00:00:00Z",
    done_at: null,
    archived_at: null,
    repository,
    paths: {
      app_claim_path: "/api/epics/1/claim",
      app_state_path: "/api/epics/1/state",
      app_unclaim_path: "/api/epics/1/unclaim",
      edit_epic_path: "/epics/1/edit",
      epic_path: "/epics/1"
    },
    ...overrides
  }
}

function workflow(overrides: Partial<DashboardWorkflowItem> = {}): DashboardWorkflowItem {
  return {
    type: "workflow",
    id: 8,
    slug: "WF-8",
    path: "/admin/workflows/8",
    state: "running",
    trigger_kind: "initial",
    agent_provider: "codex",
    created_at: "2026-01-01T00:00:00Z",
    updated_at: "2026-01-01T00:00:00Z",
    started_at: "2026-01-01T00:05:00Z",
    finished_at: null,
    steps_count: 3,
    job: {
      id: 1,
      owner_badge: null,
      owner_user: null,
      path: "/jobs/1",
      repository,
      state: "open",
      title: "Fix widgets"
    },
    ...overrides
  }
}

function setDesktop(matches: boolean) {
  Object.defineProperty(window, "matchMedia", {
    configurable: true,
    value: vi.fn().mockImplementation((query: string) => ({
      addEventListener: vi.fn(),
      addListener: vi.fn(),
      dispatchEvent: vi.fn(),
      matches,
      media: query,
      onchange: null,
      removeEventListener: vi.fn(),
      removeListener: vi.fn()
    }))
  })
}

afterEach(() => {
  vi.restoreAllMocks()
})

describe("dashboard DataTable migrations", () => {
  it.each([true, false])("updates Latest through grading, repair, replacement and completion (desktop %s)", (desktop) => {
    setDesktop(desktop)
    const client = new QueryClient()
    function table(overrides: Partial<DashboardJobItem>) {
      return (
        <QueryClientProvider client={client}>
          <MemoryRouter>
            <JobsDashboardTable
              columns={["checkbox", "issue", "state", "latest"]}
              controls={controls}
              items={[job({ state: "approved", summary_state: "approved", ...overrides })]}
              landingQueueEntries={[]}
              prefix=""
              sortState={sortState()}
              t={(key) => key}
            />
          </MemoryRouter>
        </QueryClientProvider>
      )
    }
    const grade = { step: "grade_loop", completed: 11, total: 20 }
    const { rerender } = render(table({ latest_workflow_progress: { ...grade, graders: { completed: 87, total: 128 } } }))
    const meter = screen.getByRole("progressbar", { name: "Grade loop" })
    expect(meter).toHaveAttribute("aria-valuenow", "11")
    expect(meter).toHaveAttribute("aria-valuemax", "20")
    expect(meter).toHaveAttribute("aria-valuetext", "11/20 done · 11 completed · 9 remaining including the current step")
    if (desktop) {
      expect(screen.getByTitle("11 completed · 9 remaining including the current step")).toContainElement(meter)
      expect(screen.getByText("87/128 grader steps done")).toBeInTheDocument()
      expect(meter).toHaveTextContent("Grade loop")
      expect(meter.closest(".dashboard-latest")?.querySelector("[data-running-spinner]")).toBeInTheDocument()
    } else {
      const row = screen.getByRole("article")
      expect(within(row).getByRole("progressbar", { name: "Grade loop" })).toBeVisible()
      expect(row).not.toHaveTextContent(/Grade loop|11\/20|grader steps done/)
      expect(row.querySelector("[data-running-spinner]")).toBeInTheDocument()
      const checkbox = within(row).getByRole("checkbox")
      fireEvent.click(checkbox)
      expect(checkbox).toBeChecked()
      fireEvent.click(within(row).getByRole("button", { name: "Details for JOB-1" }))
    }
    expect(meter.querySelector(".dashboard-progress-track > div")).toHaveStyle({ width: "55%" })
    expect(screen.getByText(/^approved$/i)).toBeInTheDocument()
    expect(screen.getAllByText(/^initial$/i)).toHaveLength(1)
    expect(meter.closest(desktop ? "td" : "article")).toBeInTheDocument()

    rerender(table({ latest_workflow_progress: { ...grade, repair_round: 1 } }))
    expect(screen.getByRole("progressbar", { name: "Grade loop" })).toHaveAttribute("aria-valuenow", "11")
    if (desktop) {
      expect(screen.getByText("Fixing failures · Round 1")).toBeInTheDocument()
      expect(screen.getByText("11/20 done")).toBeInTheDocument()
    } else {
      expect(screen.getByRole("article")).not.toHaveTextContent(/Grade loop|11\/20|Fixing failures|Round 1/)
    }
    expect(screen.queryByText(/grader steps done/)).toBeNull()
    rerender(table({ latest_workflow_progress: { step: "summarize", completed: 12, total: 20 } }))
    const next = screen.getByRole("progressbar", { name: "Summarize" })
    expect(next).toHaveAttribute("aria-valuenow", "12")
    if (desktop) expect(next).toHaveTextContent("12/20 done")
    else {
      const row = screen.getByRole("article")
      expect(row).not.toHaveTextContent(/Summarize|12\/20/)
      expect(within(row).getByRole("button", { name: "Details for JOB-1" })).toHaveAttribute("aria-expanded", "true")
      expect(within(row).getByRole("checkbox")).toBeChecked()
    }
    expect(screen.queryByText(/Fixing failures/)).toBeNull()

    rerender(table({ latest_workflow_id: 5, latest_workflow_progress: null }))
    expect(screen.queryByRole("progressbar")).toBeNull()
    rerender(table({ latest_workflow_trigger_kind: null, latest_workflow_progress: grade }))
    expect(screen.queryByText(/^initial$/i)).toBeNull()
    expect(screen.getByRole("progressbar")).toBeInTheDocument()
    rerender(table({ latest_workflow_state: "succeeded", latest_workflow_progress: grade }))
    expect(screen.queryByRole("progressbar")).toBeNull()
    rerender(table({ latest_workflow_id: null, latest_workflow_progress: grade }))
    expect(screen.queryByRole("progressbar")).toBeNull()
    if (!desktop) {
      const row = screen.getByRole("article")
      expect(within(row).getByRole("link", { name: "Fix widgets" })).toBeVisible()
      expect(row.querySelector(".dashboard-progress-track")).toBeNull()
    }
  })

  it("shows top-level counts including an empty track before the first result", () => {
    setDesktop(true)
    const items = [
      { step: "prepare", completed: 0, total: 6 },
      { step: "implement", completed: 3, total: 15 },
      { step: "pr_open", completed: 18, total: 19 },
      { step: "analyze_and_fix", completed: 7, total: 16 },
      { step: "prepare", completed: 0, total: 0 }
    ].map((progress, index) => job({ id: index + 1, latest_workflow_progress: progress }))
    renderWithProviders(
      <JobsDashboardTable
        columns={["issue", "latest"]}
        controls={controls}
        items={items}
        landingQueueEntries={[]}
        prefix=""
        sortState={sortState()}
        t={(key) => key}
      />
    )
    expect(screen.getAllByRole("progressbar")).toHaveLength(4)
    const prepare = screen.getByRole("progressbar", { name: "Prepare" })
    expect(prepare).toHaveTextContent("0/6 done")
    expect(prepare.querySelector(".dashboard-progress-track > div")).toHaveStyle({ width: "0%" })
    expect(screen.getByRole("progressbar", { name: "Implement" })).toHaveTextContent("3/15 done")
    expect(screen.getByRole("progressbar", { name: "Open PR" })).toHaveTextContent("18/19 done")
    expect(screen.getByRole("progressbar", { name: "Repair CI" })).toHaveTextContent("7/16 done")
  })

  it("publishes the checked jobs with their own revisions and withdraws them on deselection", () => {
    setDesktop(true)
    const read = vi.fn()
    function Probe() {
      const context = useActionContext()
      return (
        <button type="button" onClick={() => read(context?.snapshot().selection)}>
          Read selection
        </button>
      )
    }
    const jobs = [1, 2, 3].map((id) => job({ id, updated_at: new Date(id * 1000).toISOString() }))
    renderWithProviders(
      <ActionScope bootstrap={{ current_user: { id: 1, role: "user", admin: false, locale: "en" }, app: {} }}>
        <JobsDashboardTable
          columns={["checkbox", "issue"]}
          controls={controls}
          items={jobs}
          landingQueueEntries={[]}
          prefix=""
          sortState={sortState()}
          t={(key) => key}
        />
        <Probe />
      </ActionScope>
    )
    const all = screen.getByRole("checkbox", { name: "select_all_jobs" })
    fireEvent.click(all)
    fireEvent.click(screen.getByText("Read selection"))
    expect(read).toHaveBeenLastCalledWith(jobs.map((item) => ({ type: "job", id: String(item.id), revision: item.updated_at })))
    fireEvent.click(all)
    fireEvent.click(screen.getByText("Read selection"))
    expect(read).toHaveBeenLastCalledWith([])
  })

  it("preserves job sorting, checkbox selection, and overflow table semantics", () => {
    setDesktop(true)
    const onSort = vi.fn()

    renderWithProviders(
      <JobsDashboardTable
        columns={["checkbox", "issue", "state"]}
        controls={controls}
        items={[job(), job({ id: 2, issue_number: 13, title: "Ship widgets" })]}
        landingQueueEntries={[]}
        prefix=""
        sortState={sortState({ onSort })}
        t={(key, opts) => (key === "selected_count" ? `${opts?.count} selected` : key)}
      />
    )

    const table = screen.getByRole("table")
    expect(table.parentElement).toHaveAttribute("data-data-table-overflow-wrapper", "true")
    expect(screen.getByRole("columnheader", { name: /Issue/ })).toHaveAttribute("aria-sort", "ascending")

    fireEvent.click(screen.getByRole("button", { name: "Sort by Issue descending" }))
    expect(onSort).toHaveBeenCalledWith("issue")

    fireEvent.click(screen.getByRole("checkbox", { name: "select_all_jobs" }))
    expect(screen.getByText("2 selected")).toBeInTheDocument()
  })

  it("keeps active bulk progress visible when the in-flight jobs are deselected", async () => {
    setDesktop(true)
    let resolveRequest: ((response: Response) => void) | undefined
    const request = new Promise<Response>((resolve) => {
      resolveRequest = resolve
    })
    const fetchSpy = vi.spyOn(window, "fetch").mockReturnValue(request)
    renderWithProviders(
      <JobsDashboardTable
        columns={["checkbox", "issue", "state"]}
        controls={controls}
        items={[job({ bulk_actions: { approve: true } }), job({ id: 2, title: "Ship widgets", bulk_actions: { approve: true } })]}
        landingQueueEntries={[]}
        prefix=""
        sortState={sortState()}
        t={(key) => key}
      />
    )

    fireEvent.click(screen.getByRole("checkbox", { name: "select_all_jobs" }))
    fireEvent.click(screen.getByRole("button", { name: "Approve" }))
    await waitFor(() => expect(fetchSpy).toHaveBeenCalledTimes(1))
    fireEvent.click(screen.getByRole("checkbox", { name: "select_all_jobs" }))
    expect(screen.getByText("0 of 2 approved")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Approve" })).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
    expect(screen.getByRole("button", { name: "Canceling…" })).toBeDisabled()

    resolveRequest?.(
      new Response(JSON.stringify({ message: "Approved 1 job.", affected_job_ids: [1], skipped_job_ids: [] }), {
        status: 200,
        headers: { "Content-Type": "application/json" }
      })
    )
    expect(await screen.findByText("Bulk action canceled after 1 of 2 jobs.")).toBeInTheDocument()
    expect(fetchSpy).toHaveBeenCalledTimes(1)
  })

  it("continues after an individual bulk request fails and refreshes the dashboard", async () => {
    setDesktop(true)
    const attempted: number[] = []
    vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
      if (!String(url).endsWith("/api/v1/app/dashboard/jobs/bulk")) return jsonResponse({})
      const { job_ids, bulk_action } = JSON.parse(String(init?.body))
      expect(bulk_action).toBe("approve")
      expect(job_ids).toHaveLength(1)
      const [id] = job_ids
      attempted.push(id)
      if (id === 2) return jsonResponse({ error: { message: "Job changed state." } }, 422)
      return jsonResponse({ message: "Done", affected_job_ids: [id], skipped_job_ids: [] })
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const chrome = ["dashboard", "chrome", "?state=open"]
    queryClient.setQueryData(chrome, {})
    render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter>
          <JobsDashboardTable
            columns={["checkbox", "issue", "state"]}
            controls={controls}
            items={[
              job({ bulk_actions: { approve: true } }),
              job({ id: 2, title: "Ship widgets", bulk_actions: { approve: true } }),
              job({ id: 3, title: "Polish widgets", bulk_actions: { approve: true } })
            ]}
            landingQueueEntries={[]}
            prefix=""
            sortState={sortState()}
            t={(key) => key}
          />
        </MemoryRouter>
      </QueryClientProvider>
    )

    fireEvent.click(screen.getByRole("checkbox", { name: "select_all_jobs" }))
    fireEvent.click(screen.getByRole("button", { name: "Approve" }))
    expect(await screen.findByText("Bulk action completed for 2 of 3 jobs; 1 failed or were skipped.")).toBeInTheDocument()
    expect(attempted).toEqual([1, 2, 3])
    expect(queryClient.getQueryState(chrome)?.isInvalidated).toBe(true)
  })

  it("renders dashboard plugin panels directly above the data table", async () => {
    setDesktop(true)

    renderWithProviders(
      <JobsDashboardTable
        columns={["issue"]}
        controls={controls}
        items={[job()]}
        landingQueueEntries={[]}
        prefix=""
        sortState={sortState()}
        t={(key) => key}
        uiPanels={[{ id: "test.notice", component: "test/Notice", order: 10, props: { message: "plugin notice test.notice" } }]}
      />
    )

    const banner = await screen.findByRole("status")
    expect(banner).toHaveTextContent("plugin notice test.notice")
    expect(banner.compareDocumentPosition(screen.getByRole("table"))).toBe(Node.DOCUMENT_POSITION_FOLLOWING)
  })

  it("cycles multiple dashboard plugin panels in panel order and ignores empty panels", async () => {
    setDesktop(true)

    renderWithProviders(
      <JobsDashboardTable
        columns={["issue"]}
        controls={controls}
        items={[job()]}
        landingQueueEntries={[]}
        prefix=""
        sortState={sortState()}
        t={(key, opts) => (key === "notice_position" ? `Notice ${opts?.index} of ${opts?.count}` : key)}
        uiPanels={[
          { id: "test.second", component: "test/Notice", order: 20, props: { message: "plugin notice test.second" } },
          { id: "test.hidden", component: "test/HiddenNotice", order: 30 },
          { id: "test.first", component: "test/Notice", order: 10, props: { message: "plugin notice test.first" } }
        ]}
      />
    )

    const notices = screen.getByRole("region", { name: "notice_panels" })
    await within(notices).findByText("Notice 1 of 2")
    expect(within(notices).getByText("Notice 1 of 2")).toBeVisible()
    expect(within(notices).getByText("plugin notice test.first")).toBeVisible()
    expect(within(notices).getByText("plugin notice test.second")).not.toBeVisible()
    expect(screen.queryByText("plugin notice test.hidden")).not.toBeInTheDocument()

    fireEvent.click(within(notices).getByRole("button", { name: "next_notice" }))

    expect(within(notices).getByText("Notice 2 of 2")).toBeVisible()
    expect(within(notices).getByText("plugin notice test.second")).toBeVisible()
    expect(within(notices).getByText("plugin notice test.first")).not.toBeVisible()

    fireEvent.click(within(notices).getByRole("button", { name: "previous_notice" }))

    expect(within(notices).getByText("Notice 1 of 2")).toBeVisible()
    expect(within(notices).getByText("plugin notice test.first")).toBeVisible()
  })

  it("orders dashboard plugin notices in the same carousel", async () => {
    setDesktop(true)

    renderWithProviders(
      <JobsDashboardTable
        columns={["issue"]}
        controls={controls}
        items={[job()]}
        landingQueueEntries={[]}
        prefix=""
        sortState={sortState()}
        t={(key, opts) => (key === "notice_position" ? `Notice ${opts?.index} of ${opts?.count}` : key)}
        uiPanels={[
          {
            id: "github_source.untagged_issues",
            component: "github_source/UntaggedIssuesBanner",
            order: 10,
            props: { untagged_issues: { total: 1, repositories: [{ id: 1, slug: "acme/widgets", count: 1, issues_path: "/issues" }] } }
          },
          { id: "test.first_notice", component: "test/Notice", order: 5, props: { message: "plugin notice test.first_notice" } }
        ]}
      />
    )

    const notices = screen.getByRole("region", { name: "notice_panels" })
    await within(notices).findByText("Notice 1 of 2")
    expect(within(notices).getByText("Notice 1 of 2")).toBeVisible()
    expect(within(notices).getByText("plugin notice test.first_notice")).toBeVisible()
    expect(await within(notices).findByText(/1 unlabeled open issue/)).not.toBeVisible()

    fireEvent.click(within(notices).getByRole("button", { name: "next_notice" }))

    expect(within(notices).getByText("Notice 2 of 2")).toBeVisible()
    expect(within(notices).getByText(/1 unlabeled open issue/)).toBeVisible()
    expect(within(notices).getByText("plugin notice test.first_notice")).not.toBeVisible()
  })

  it("omits dashboard plugin panels when none are resolved", () => {
    setDesktop(true)

    renderWithProviders(
      <JobsDashboardTable columns={["issue"]} controls={controls} items={[job()]} landingQueueEntries={[]} prefix="" sortState={sortState()} t={(key) => key} />
    )

    expect(screen.queryByRole("status")).not.toBeInTheDocument()
  })

  it.each([true, false])("preserves landing-queue grouping and expandable blocker rows on desktop=%s", (desktop) => {
    setDesktop(desktop)
    const approved = job({
      state: "approved",
      summary_state: "landing",
      start_blocked_reason: "provider_availability",
      work_status: { state: "approved", effective_state: "landing", active_work: "landing", outcome: null },
      epic: { display_number: "EPIC-1", id: 1, jobs_count: 2, landed_jobs_count: 0, number: 1, path: "/epics/1" },
      landing_queue_entry_key: "epic:1",
      landing_queue_position: 1
    })

    renderWithProviders(
      <JobsDashboardTable
        columns={["landing_queue_position", "issue", "state"]}
        controls={controls}
        items={[approved]}
        landingQueueEntries={[
          {
            blocker_jobs: [
              {
                created_at: "2026-01-01T00:00:00Z",
                id: 9,
                job_path: "/jobs/9",
                latest_workflow_id: null,
                latest_workflow_state: null,
                latest_workflow_trigger_kind: null,
                pr_number: null,
                pr_path: null,
                repository,
                started_at: null,
                state: "failed",
                work_status: { state: "failed", effective_state: "repairing", outcome: null },
                title: "Blocking job"
              },
              {
                created_at: "2026-01-01T00:00:00Z",
                id: 10,
                job_path: "/jobs/10",
                latest_workflow_id: null,
                latest_workflow_state: null,
                latest_workflow_trigger_kind: null,
                pr_number: null,
                pr_path: null,
                repository,
                started_at: null,
                state: "landing",
                work_status: { state: "landing", effective_state: "landing_failed", blocker: "landing_failed", outcome: null },
                landing_failure_reason: "Required checks failed",
                title: "Blocked landing"
              }
            ],
            dependency_edges: [],
            job_ids: [approved.id],
            key: "epic:1",
            position: 1
          }
        ]}
        prefix=""
        sortState={sortState({ column: "landing_queue_position" })}
        t={(key, opts) => (key === "blocker_other" ? `${opts?.count} blockers` : key)}
      />
    )

    expect(screen.getByRole("button", { name: "2 blockers" })).toHaveAttribute("aria-expanded", "false")
    expect(screen.queryByText("Blocking job")).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "2 blockers" }))

    expect(screen.getByRole("button", { name: "2 blockers" })).toHaveAttribute("aria-expanded", "true")
    expect(screen.getByText("Blocking job")).toBeInTheDocument()
    expect(screen.getByText("Repairing")).toBeInTheDocument()
    const blocked = screen.getByText("Blocked landing").closest<HTMLElement>("article, tr")!
    expect(within(blocked).getByText("Required checks failed")).toBeInTheDocument()
    expect(within(blocked).getByText("Landing failed").closest("[data-work-tone]")).toHaveAttribute("data-work-tone", "danger")
    expect(blocked.querySelector("[data-work-motion]")).toBeNull()
    expect(screen.getByText("Landing")).toBeInTheDocument()
  })

  it("preserves epic checkbox selection and sortable headers", () => {
    setDesktop(true)
    const onSort = vi.fn()

    renderWithProviders(<EpicsTable columns={["checkbox", "epic", "state"]} items={[epic()]} prefix="" sortState={sortState({ onSort })} />)

    fireEvent.click(screen.getByRole("button", { name: "Sort by Epic descending" }))
    expect(onSort).toHaveBeenCalledWith("epic")

    fireEvent.click(screen.getByRole("checkbox", { name: "Select all Epics" }))
    expect(screen.getByText("1 selected")).toBeInTheDocument()
  })

  it("explains dependency-blocked implementation intent on Epic rows", () => {
    setDesktop(true)

    renderWithProviders(
      <EpicsTable
        columns={["checkbox", "epic", "state"]}
        items={[epic({ state: "in_progress", execution_blocked_on: ["Pave the road first"] })]}
        prefix=""
        sortState={sortState()}
      />
    )

    expect(screen.getByText("Implementation started; child Jobs are waiting on Pave the road first")).toBeInTheDocument()
  })

  it("reports epic bulk progress and allows cancellation between epics", async () => {
    setDesktop(true)
    let resolveRequest: ((response: Response) => void) | undefined
    const request = new Promise<Response>((resolve) => {
      resolveRequest = resolve
    })
    const fetchSpy = vi.spyOn(window, "fetch").mockReturnValue(request)

    renderWithProviders(
      <EpicsTable
        columns={["checkbox", "epic", "state"]}
        items={[epic(), epic({ id: 2, number: 2, display_number: "EPIC-2", title: "Widget delivery" })]}
        prefix=""
        sortState={sortState()}
      />
    )

    fireEvent.click(screen.getByRole("checkbox", { name: "Select all Epics" }))
    fireEvent.click(screen.getByRole("button", { name: "Move to In Progress" }))
    await waitFor(() => expect(fetchSpy).toHaveBeenCalledTimes(1))
    expect(screen.getByText("0 of 2 moved to in progress")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
    expect(screen.getByRole("button", { name: "Canceling…" })).toBeDisabled()
    resolveRequest?.(
      new Response(JSON.stringify({ message: "Started 1 epic.", affected_epic_ids: [1], skipped_epic_ids: [] }), {
        status: 200,
        headers: { "Content-Type": "application/json" }
      })
    )

    expect(await screen.findByText("Bulk action canceled after 1 of 2 epics.")).toBeInTheDocument()
    expect(fetchSpy).toHaveBeenCalledTimes(1)
  })

  it("reports success when cancellation is requested during the final epic", async () => {
    setDesktop(true)
    let resolveRequest: ((response: Response) => void) | undefined
    const request = new Promise<Response>((resolve) => {
      resolveRequest = resolve
    })
    vi.spyOn(window, "fetch").mockReturnValue(request)

    renderWithProviders(<EpicsTable columns={["checkbox", "epic", "state"]} items={[epic()]} prefix="" sortState={sortState()} />)

    fireEvent.click(screen.getByRole("checkbox", { name: "Select all Epics" }))
    fireEvent.click(screen.getByRole("button", { name: "Move to In Progress" }))
    await waitFor(() => expect(window.fetch).toHaveBeenCalledTimes(1))
    fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
    resolveRequest?.(
      new Response(JSON.stringify({ message: "Started 1 epic.", affected_epic_ids: [1], skipped_epic_ids: [] }), {
        status: 200,
        headers: { "Content-Type": "application/json" }
      })
    )

    expect(await screen.findByText("Started 1 epic.")).toBeInTheDocument()
    expect(screen.queryByText(/Bulk action canceled/)).not.toBeInTheDocument()
  })

  it("continues epic bulk actions after an individual request fails", async () => {
    setDesktop(true)
    const attempted: number[] = []
    vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
      if (!String(url).endsWith("/api/v1/app/dashboard/epics/bulk")) return jsonResponse({})
      const { epic_ids, bulk_action } = JSON.parse(String(init?.body))
      expect(bulk_action).toBe("start")
      expect(epic_ids).toHaveLength(1)
      const [id] = epic_ids
      attempted.push(id)
      if (id === 2) return jsonResponse({ error: { message: "Epic changed state." } }, 422)
      return jsonResponse({ message: "Done", affected_epic_ids: [id], skipped_epic_ids: [] })
    })

    renderWithProviders(
      <EpicsTable columns={["checkbox", "epic", "state"]} items={[epic(), epic({ id: 2 }), epic({ id: 3 })]} prefix="" sortState={sortState()} />
    )

    fireEvent.click(screen.getByRole("checkbox", { name: "Select all Epics" }))
    fireEvent.click(screen.getByRole("button", { name: "Move to In Progress" }))

    expect(await screen.findByText("Bulk action completed for 2 of 3 epics; 1 failed or were skipped.")).toBeInTheDocument()
    expect(attempted).toEqual([1, 2, 3])
  })

  it("preserves workflow mobile fallback while desktop uses DataTable", () => {
    setDesktop(false)

    renderWithProviders(<WorkflowsTable columns={["workflow", "job", "state"]} items={[workflow()]} prefix="" sortState={sortState()} />)

    expect(screen.queryByRole("table")).not.toBeInTheDocument()
    expect(screen.getByRole("link", { name: /WF-8 Fix widgets/ })).toHaveAttribute("href", "/admin/workflows/8")
    expect(screen.getByRole("link", { name: "WF-8" })).toHaveAttribute("href", "/admin/workflows/8")
    expect(screen.getByRole("button", { name: "Copy WF-8 to clipboard" })).toBeInTheDocument()
  })
})

describe("job subtitle attention row", () => {
  function attentionRows(title: string) {
    const cell = screen.getByText(title).closest("td")
    return cell!.querySelectorAll('div[class*="gap-x-1.5"]')
  }

  it("renders a single structural metadata line when nothing needs attention", () => {
    setDesktop(true)

    renderWithProviders(
      <JobsDashboardTable columns={["issue"]} controls={controls} items={[job()]} landingQueueEntries={[]} prefix="" sortState={sortState()} t={(key) => key} />
    )

    expect(attentionRows("Fix widgets")).toHaveLength(1)
  })

  it("does not add a second line for a desktop row's own blocked_reason (it has its own column)", () => {
    setDesktop(true)

    renderWithProviders(
      <JobsDashboardTable
        columns={["issue"]}
        controls={controls}
        items={[job({ blocked_reason: { key: "landing_paused" } })]}
        landingQueueEntries={[]}
        prefix=""
        sortState={sortState()}
        t={(key) => key}
      />
    )

    expect(attentionRows("Fix widgets")).toHaveLength(1)
  })

  it("renders a second attention line with the provider-mismatch pill", () => {
    setDesktop(true)

    renderWithProviders(
      <JobsDashboardTable
        columns={["issue"]}
        controls={controls}
        items={[
          job({
            provider_mismatch: {
              job_provider: "codex",
              job_provider_label: "Codex",
              repository_provider: "claude",
              repository_provider_label: "Claude"
            }
          })
        ]}
        landingQueueEntries={[]}
        prefix=""
        sortState={sortState()}
        t={(key) => key}
      />
    )

    const rows = attentionRows("Fix widgets")
    expect(rows).toHaveLength(2)
    expect(rows[1]).toHaveTextContent("Codex")
  })

  it("renders a second attention line for a manually paused job", () => {
    setDesktop(true)

    renderWithProviders(
      <JobsDashboardTable
        columns={["issue"]}
        controls={controls}
        items={[job({ manual_paused: true })]}
        landingQueueEntries={[]}
        prefix=""
        sortState={sortState()}
        t={(key) => key}
      />
    )

    const rows = attentionRows("Fix widgets")
    expect(rows).toHaveLength(2)
    expect(rows[1]).toHaveTextContent("Manually paused")
  })
})

describe("dashboard table header drag reordering", () => {
  it("reorders job header and body cells together while dragging, and commits once on drop", () => {
    setDesktop(true)
    const onReorderColumns = vi.fn()

    renderWithProviders(
      <JobsDashboardTable
        columns={["checkbox", "issue", "state", "repository"]}
        controls={jobControls}
        items={[job()]}
        landingQueueEntries={[]}
        onReorderColumns={onReorderColumns}
        prefix=""
        sortState={sortState()}
        t={(key) => key}
      />
    )

    const stateHeader = screen.getByRole("columnheader", { name: /State/ })
    const repositoryHeader = screen.getByRole("columnheader", { name: /Repository/ })
    const transfer = dataTransfer()

    fireEvent.dragStart(stateHeader, { dataTransfer: transfer })
    fireEvent.dragOver(repositoryHeader, { dataTransfer: transfer })

    const headersDuringDrag = screen.getAllByRole("columnheader").map((cell) => cell.textContent)
    expect(headersDuringDrag).toEqual(["", "Issue↑", "Repository", "State"])
    expect(onReorderColumns).not.toHaveBeenCalled()

    fireEvent.drop(repositoryHeader, { dataTransfer: transfer })
    expect(onReorderColumns).toHaveBeenCalledTimes(1)
    expect(onReorderColumns).toHaveBeenCalledWith(["repository", "state"])
  })

  it("never attaches drag handlers to a job table's required columns", () => {
    setDesktop(true)

    renderWithProviders(
      <JobsDashboardTable
        columns={["checkbox", "issue", "state"]}
        controls={jobControls}
        items={[job()]}
        landingQueueEntries={[]}
        onReorderColumns={vi.fn()}
        prefix=""
        sortState={sortState()}
        t={(key) => key}
      />
    )

    expect(screen.getByRole("columnheader", { name: /Issue/ })).not.toHaveAttribute("draggable")
  })

  it("dragging a job header does not trigger a sort, but a plain click still does", () => {
    setDesktop(true)
    const onSort = vi.fn()

    renderWithProviders(
      <JobsDashboardTable
        columns={["checkbox", "issue", "state"]}
        controls={jobControls}
        items={[job()]}
        landingQueueEntries={[]}
        onReorderColumns={vi.fn()}
        prefix=""
        sortState={sortState({ onSort })}
        t={(key) => key}
      />
    )

    const issueHeader = screen.getByRole("columnheader", { name: /Issue/ })
    const stateHeader = screen.getByRole("columnheader", { name: /State/ })
    const transfer = dataTransfer()

    fireEvent.dragStart(stateHeader, { dataTransfer: transfer })
    fireEvent.dragOver(issueHeader, { dataTransfer: transfer })
    fireEvent.drop(issueHeader, { dataTransfer: transfer })
    expect(onSort).not.toHaveBeenCalled()

    fireEvent.click(screen.getByRole("button", { name: "Sort by Issue descending" }))
    expect(onSort).toHaveBeenCalledWith("issue")
  })

  it("does not allow dragging when no reorder handler is wired up", () => {
    setDesktop(true)

    renderWithProviders(
      <JobsDashboardTable
        columns={["checkbox", "issue", "state"]}
        controls={jobControls}
        items={[job()]}
        landingQueueEntries={[]}
        prefix=""
        sortState={sortState()}
        t={(key) => key}
      />
    )

    expect(screen.getByRole("columnheader", { name: /State/ })).not.toHaveAttribute("draggable")
  })

  it("shows proposer attribution beside the owner on Job and Epic rows", () => {
    setDesktop(true)

    renderWithProviders(
      <>
        <JobsDashboardTable
          columns={["checkbox", "issue", "owner"]}
          controls={jobControls}
          items={[job({ proposer: { type: "coworker", id: 7, label: "Adrian", handle: "adrian" } })]}
          landingQueueEntries={[]}
          prefix=""
          sortState={sortState()}
          t={(key, values) => (key === "proposed_by" ? `Proposed by ${values?.name} ${values?.handle}` : key)}
        />
        <EpicsTable
          columns={["checkbox", "epic", "owner"]}
          items={[epic({ proposer: { type: "human", id: 9, label: "Ada", handle: "ada" } })]}
          prefix=""
          sortState={sortState()}
        />
      </>
    )

    expect(screen.getAllByText("Proposed by Adrian @adrian").length).toBeGreaterThan(0)
    expect(screen.getByText("Proposed by Ada @ada")).toBeInTheDocument()
  })

  it("renders no proposer element when a row has no proposer", () => {
    setDesktop(true)

    renderWithProviders(
      <JobsDashboardTable
        columns={["checkbox", "issue", "owner"]}
        controls={jobControls}
        items={[job({ proposer: null })]}
        landingQueueEntries={[]}
        prefix=""
        sortState={sortState()}
        t={(key) => key}
      />
    )

    expect(screen.queryByTestId("proposer-attribution")).not.toBeInTheDocument()
  })

  it("reorders epic header and body cells together, keeping checkbox/epic pinned", () => {
    setDesktop(true)
    const onReorderColumns = vi.fn()

    renderWithProviders(
      <EpicsTable
        columns={["checkbox", "epic", "state", "repository"]}
        items={[epic()]}
        onReorderColumns={onReorderColumns}
        prefix=""
        sortState={sortState()}
      />
    )

    expect(screen.getByRole("columnheader", { name: "Epic" })).not.toHaveAttribute("draggable")

    const stateHeader = screen.getByRole("columnheader", { name: /State/ })
    const repositoryHeader = screen.getByRole("columnheader", { name: /Repository/ })
    const transfer = dataTransfer()

    fireEvent.dragStart(stateHeader, { dataTransfer: transfer })
    fireEvent.dragOver(repositoryHeader, { dataTransfer: transfer })
    fireEvent.drop(repositoryHeader, { dataTransfer: transfer })

    expect(onReorderColumns).toHaveBeenCalledWith(["repository", "state"])
  })

  it("reorders workflow header and body cells together", () => {
    setDesktop(true)
    const onReorderColumns = vi.fn()

    renderWithProviders(
      <WorkflowsTable
        columns={["workflow", "job", "trigger", "agent"]}
        items={[workflow()]}
        onReorderColumns={onReorderColumns}
        prefix=""
        sortState={sortState()}
      />
    )

    expect(screen.getByRole("columnheader", { name: "Workflow" })).not.toHaveAttribute("draggable")

    const triggerHeader = screen.getByRole("columnheader", { name: "Trigger" })
    const agentHeader = screen.getByRole("columnheader", { name: "Agent" })
    const transfer = dataTransfer()

    fireEvent.dragStart(triggerHeader, { dataTransfer: transfer })
    fireEvent.dragOver(agentHeader, { dataTransfer: transfer })
    fireEvent.drop(agentHeader, { dataTransfer: transfer })

    expect(onReorderColumns).toHaveBeenCalledWith(["agent", "trigger"])
  })
})
