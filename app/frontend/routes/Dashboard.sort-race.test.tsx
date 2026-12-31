import { act, render, screen, waitFor } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { jsonResponse } from "../testSupport"
import type { DashboardPayload } from "../api/dashboard"
import { DashboardTable } from "./Dashboard"
import { registerPluginContribution } from "../pluginContributionRegistry"

registerPluginContribution("ui_slot", "test_dashboard", "Notice", async () => ({
  default: () => <div role="status">Test dashboard notice</div>
}))

// Simulates the stale-chrome / fresh-rows race that corrupts the landing queue
// sort preference. Chrome still reports landing_queue as the active smart folder,
// but the rows response (for the newly-selected folder) returns
// landing_queue.visible = false. The buggy check (!landing_queue.visible) fired a
// reset mutation that stamped sort_column = "created_at" onto the LQ folder slot.
// The fix derives "are we on the LQ?" from chrome-only fields (smart_folders +
// active_smart_folder_id), which are always in sync, so the reset never fires
// during the mixed-payload window.

const LQ_FOLDER_ID = 42

function buildPayload(overrides: Partial<DashboardPayload> = {}): DashboardPayload {
  return {
    subject: "job",
    view: "list",
    page: 1,
    per_page: 25,
    total: 0,
    total_pages: 1,
    counts: { jobs: 0, epics: 0, workflows: 0 },
    ownership_scope: { scope: "mine", owner_user_id: null, owner_user: null },
    preferences: {
      sort: { column: "landing_queue_position", direction: "asc" },
      visible_columns: [],
      kanban_lanes: [],
      ownership_scope: "mine",
      owner_user_id: null,
      owner_id: null
    },
    filter: null,
    controls: {
      views: ["list", "kanban"],
      ownership_scopes: [],
      owners: [],
      sort_columns: ["landing_queue_position", "created_at"],
      sort_directions: ["asc", "desc"],
      columns: { required: [], optional: [] },
      kanban_lanes: [],
      filter_schema: [],
      filter_suggestions: []
    },
    landing_queue: {
      visible: false,
      paused: false,
      toggle_path: "/api/v1/app/landing_queue/toggle",
      entries: []
    },
    ownership: { scope: "mine", owner_id: null, team_user_count: 1, badges_visible: false },
    smart_folders: [
      {
        id: LQ_FOLDER_ID,
        name: "Landing queue",
        kind: "builtin",
        position: 6,
        subject_type: "job",
        visibility: "when_present",
        count: 2,
        active: true,
        attention_preset: "landing_queue",
        path: `/dashboard/jobs?smart_folder_id=${LQ_FOLDER_ID}`
      }
    ],
    active_smart_folder_id: LQ_FOLDER_ID,
    active_smart_folder_filter: { and: [{ field: "attention", op: "is", value: "landing_queue" }] },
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
    },
    ...overrides
  }
}

function preferenceUpdates(calls: Parameters<typeof fetch>[]) {
  return calls.flatMap(([input, init]) => {
    const url = new URL(input instanceof Request ? input.url : String(input), window.location.origin)
    if (url.pathname !== "/api/v1/app/dashboard/preferences" || init?.method !== "PATCH") return []
    return [JSON.parse(String(init.body))]
  })
}

function renderTable(payload: DashboardPayload) {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={queryClient}>
      <MemoryRouter>
        <DashboardTable payload={payload} prefix="" setupStatus={null} />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("DashboardTable landing queue sort race condition", () => {
  afterEach(() => {
    vi.restoreAllMocks()
  })

  it("does not reset the sort preference when chrome shows we are on the landing queue folder", async () => {
    // This simulates the race: rows returned landing_queue.visible = false (fresh,
    // navigated to another folder), but chrome still reports active_smart_folder_id
    // pointing to the LQ folder (stale). The bug fired a sort reset targeting the
    // LQ folder ID, corrupting its sort preference.
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "ok", dashboard_preferences: {} }))

    const payload = buildPayload({
      // landing_queue.visible = false: rows response for the NEW folder
      landing_queue: { visible: false, paused: false, toggle_path: "", entries: [] },
      // active_smart_folder_id = LQ_FOLDER_ID: chrome response still stale (on LQ)
      active_smart_folder_id: LQ_FOLDER_ID
    })

    await act(async () => {
      renderTable(payload)
    })

    expect(preferenceUpdates(fetchSpy.mock.calls)).toEqual([])
  })

  it("does reset the sort preference when we are genuinely outside the landing queue folder", async () => {
    // This confirms the normal reset path: stored sort is landing_queue_position but the
    // active folder (from chrome) is a different one — no LQ folder in smart_folders
    // matches active_smart_folder_id.
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "ok", dashboard_preferences: {} }))

    const payload = buildPayload({
      smart_folders: [
        {
          id: 99,
          name: "Inbox",
          kind: "builtin",
          position: 5,
          subject_type: "job",
          visibility: "always",
          count: 3,
          active: true,
          attention_preset: "inbox",
          path: "/dashboard/jobs?smart_folder_id=99"
        }
      ],
      active_smart_folder_id: 99,
      active_smart_folder_filter: {},
      landing_queue: { visible: false, paused: false, toggle_path: "", entries: [] }
    })

    renderTable(payload)

    await waitFor(() => {
      expect(preferenceUpdates(fetchSpy.mock.calls)).toMatchObject([{ active_smart_folder_id: 99, sort_column: "created_at", sort_direction: "desc" }])
    })
  })

  it("shows loading instead of an empty result while rows are still from the previous folder", () => {
    const payload = buildPayload({
      rows_current_for_search: false,
      total: 0,
      counts: { jobs: 3, epics: 0, workflows: 0 },
      items: []
    })

    renderTable(payload)

    expect(screen.getByText("Loading...")).toBeInTheDocument()
    expect(screen.queryByText("No Jobs match this view.")).not.toBeInTheDocument()
  })

  it("shows job notice panels when the job dashboard is otherwise empty", async () => {
    renderTable(
      buildPayload({
        ui_panels: [{ id: "test_dashboard.notice", component: "test_dashboard/Notice", order: 10 }],
        total: 0,
        counts: { jobs: 0, epics: 0, workflows: 0 },
        items: []
      })
    )

    expect(await screen.findByRole("region", { name: "Dashboard notices" })).toBeInTheDocument()
    expect(await screen.findByText("Test dashboard notice")).toBeInTheDocument()
  })

  it("shows job notice panels when filters leave no matching job rows", async () => {
    renderTable(
      buildPayload({
        ui_panels: [{ id: "test_dashboard.notice", component: "test_dashboard/Notice", order: 10 }],
        total: 3,
        counts: { jobs: 3, epics: 0, workflows: 0 },
        items: []
      })
    )

    expect(await screen.findByRole("region", { name: "Dashboard notices" })).toBeInTheDocument()
    expect(await screen.findByText("Test dashboard notice")).toBeInTheDocument()
    expect(screen.getByText("No jobs match this view.")).toBeInTheDocument()
  })
})
