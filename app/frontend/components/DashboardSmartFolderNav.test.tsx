import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { useState } from "react"
import { MemoryRouter, useLocation } from "react-router-dom"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import type { DashboardPayload, DashboardSmartFolder } from "../api/dashboard"
import { jsonResponse } from "../testSupport"
import { DashboardSmartFolderNav } from "./DashboardSmartFolderNav"

function trackFolderWrites() {
  const updates = new Map<number, { name: string; position: number }>()
  const deletions: number[] = []
  vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    const match = String(input).match(/^\/api\/v1\/app\/smart_folders\/(\d+)$/)
    if (match && init?.method === "PATCH") updates.set(Number(match[1]), JSON.parse(String(init.body)).smart_folder)
    if (match && init?.method === "DELETE") deletions.push(Number(match[1]))
    return jsonResponse({})
  })
  return { updates, deletions }
}

function renderNav(folders: DashboardSmartFolder[], options: { payload?: Partial<DashboardPayload>; search?: string } = {}) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } })
  const renderedPayload = payload({ smart_folders: folders, ...options.payload })
  let currentLocation = ""

  function LocationProbe() {
    const location = useLocation()
    currentLocation = `${location.pathname}${location.search}`
    return null
  }

  const result = render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={[`/dashboard/jobs${options.search || ""}`]}>
        <LocationProbe />
        <DashboardSmartFolderNav payload={renderedPayload} prefix="" search={options.search || ""} />
      </MemoryRouter>
    </QueryClientProvider>
  )

  return { ...result, currentLocation: () => currentLocation }
}

function payload(overrides: Partial<DashboardPayload> = {}): DashboardPayload {
  return {
    subject: "job",
    view: "list",
    page: 1,
    per_page: 25,
    total: 0,
    total_pages: 1,
    counts: { jobs: 0, epics: 0, workflows: 0 },
    preferences: {
      sort: { column: "created_at", direction: "desc" },
      visible_columns: [],
      kanban_lanes: [],
      ownership_scope: "team",
      owner_user_id: null,
      owner_id: null
    },
    controls: {
      views: ["list"],
      ownership_scopes: [],
      owners: [],
      sort_columns: [],
      sort_directions: [],
      columns: { required: [], optional: [] },
      kanban_lanes: [],
      filter_suggestions: [],
      filter_schema: []
    },
    filter: { and: [] },
    landing_queue: { visible: false, paused: false, toggle_path: "/api/v1/app/landing_queue/pause" },
    ownership_scope: { scope: "team", owner_user_id: null, owner_user: null },
    ownership: { scope: "team", owner_id: null, team_user_count: 1, badges_visible: false },
    smart_folders: [],
    active_smart_folder_id: null,
    items: [],
    lanes: [],
    kanban_limit: null,
    setup: null,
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
  } as DashboardPayload
}

function folder(values: Partial<DashboardSmartFolder>): DashboardSmartFolder {
  return {
    id: 101,
    name: "Saved work",
    key: null,
    kind: "user_defined",
    subject_type: "job",
    visibility: "always",
    position: 4,
    count: 3,
    active: false,
    attention_preset: null,
    path: "/dashboard/jobs?smart_folder_id=101",
    ...values
  }
}

const savedFilter = {
  and: [{ field: "repository", op: "is", value: "tkadauke/syrus" }]
}

const changedFilter = {
  and: [{ field: "repository", op: "is", value: "tkadauke/raytracer" }]
}

function showFolderActions(name = "Saved work", count = 3) {
  fireEvent.mouseEnter(screen.getByRole("link", { name: `${name} ${count}` }))
}

function dragSavedFolder(sourceName: string, targetName: string) {
  const savedNav = screen.getByRole("navigation", { name: "Saved smart folders" })
  const source = within(savedNav).getByRole("link", { name: `${sourceName} 0` })
  const target = within(savedNav).getByRole("link", { name: `${targetName} 0` })
  const dataTransfer = { dropEffect: "", effectAllowed: "", setData: vi.fn(), getData: vi.fn() }

  fireEvent.dragStart(source, { dataTransfer })
  fireEvent.dragOver(target, { dataTransfer })

  return { dataTransfer, target }
}

function savedFolderLabels() {
  const savedNav = screen.getByRole("navigation", { name: "Saved smart folders" })
  return within(savedNav)
    .getAllByRole("link")
    .map((link) => link.textContent)
}

describe("DashboardSmartFolderNav", () => {
  let writes: ReturnType<typeof trackFolderWrites>
  beforeEach(() => {
    writes = trackFolderWrites()
  })
  afterEach(() => vi.restoreAllMocks())

  it("renames a user-defined folder on Enter", async () => {
    renderNav([folder({})])

    showFolderActions()
    fireEvent.click(screen.getByRole("button", { name: "Actions for Saved work" }))
    fireEvent.click(screen.getByRole("menuitem", { name: "Rename" }))
    fireEvent.change(screen.getByRole("textbox", { name: "Rename Saved work" }), { target: { value: "Renamed work" } })
    fireEvent.keyDown(screen.getByRole("textbox", { name: "Rename Saved work" }), { key: "Enter" })

    await waitFor(() => {
      expect(writes.updates.get(101)).toMatchObject({ name: "Renamed work", position: 4 })
    })
  })

  it("cancels rename on Escape", () => {
    renderNav([folder({})])

    showFolderActions()
    fireEvent.click(screen.getByRole("button", { name: "Actions for Saved work" }))
    fireEvent.click(screen.getByRole("menuitem", { name: "Rename" }))
    fireEvent.change(screen.getByRole("textbox", { name: "Rename Saved work" }), { target: { value: "Renamed work" } })
    fireEvent.keyDown(screen.getByRole("textbox", { name: "Rename Saved work" }), { key: "Escape" })

    expect(writes.updates.has(101)).toBe(false)
    expect(screen.queryByRole("textbox", { name: "Rename Saved work" })).not.toBeInTheDocument()
    expect(screen.getByText("Saved work")).toBeInTheDocument()
  })

  it("deletes a user-defined folder after two clicks", async () => {
    renderNav([folder({})])

    showFolderActions()
    fireEvent.click(screen.getByRole("button", { name: "Actions for Saved work" }))
    fireEvent.click(screen.getByRole("menuitem", { name: "Delete" }))

    expect(writes.deletions).not.toContain(101)

    fireEvent.click(screen.getByRole("menuitem", { name: "Confirm delete" }))

    await waitFor(() => {
      expect(writes.deletions).toContain(101)
    })
  })

  it("renders the action menu through a body portal", () => {
    renderNav([folder({})])

    const savedNav = screen.getByRole("navigation", { name: "Saved smart folders" })
    showFolderActions()
    fireEvent.click(screen.getByRole("button", { name: "Actions for Saved work" }))

    const menu = screen.getByRole("menu")
    expect(menu.parentElement).toBe(document.body)
    expect(savedNav).not.toContainElement(menu)
  })

  it("keeps saved folder text aligned while floating the drag handle inside the row target", () => {
    renderNav([folder({})])

    const savedLink = screen.getByRole("link", { name: "Saved work 3" })
    const savedRow = savedLink.parentElement

    expect(savedRow).not.toBeNull()
    expect(savedLink.querySelector("svg")).toBeNull()
    expect(savedRow).toHaveClass("-ml-4", "pl-4")
    expect(savedRow).toHaveClass("rounded")
    expect(savedLink).toHaveClass("px-2", "py-1.5", "text-sm")
    expect(savedRow!.querySelector("svg")).toHaveClass("absolute", "left-0")
  })

  it("uses the shared compact spacing contract for saved folders", () => {
    renderNav([folder({ active: true })], {
      payload: { active_smart_folder_id: 101 },
      search: "?smart_folder_id=101"
    })

    const panel = screen.getByLabelText("Dashboard smart folders panel")
    const savedHeading = screen.getByRole("heading", { name: "Saved" })
    const savedNav = screen.getByRole("navigation", { name: "Saved smart folders" })
    const savedLink = within(savedNav).getByRole("link", { name: "Saved work 3" })
    const countBadge = within(savedLink.parentElement!).getByText("3")

    expect(panel.firstElementChild).toHaveClass("space-y-2")
    expect(savedHeading.parentElement).toHaveClass("space-y-1", "pt-3")
    expect(savedHeading).toHaveClass("px-2", "text-xs", "font-semibold", "uppercase")
    expect(savedNav).toHaveClass("space-y-1")
    expect(savedLink).toHaveClass("px-2", "py-1.5", "text-sm")
    expect(savedLink.parentElement).toHaveClass("-ml-4", "pl-4", "bg-brand/10", "font-medium", "text-brand")
    expect(countBadge).toHaveClass("min-w-6", "px-1.5", "py-0.5", "text-xs")
  })

  it("omits the count badge when a folder count was intentionally skipped", () => {
    renderNav([folder({ count: null })])

    const savedLink = screen.getByRole("link", { name: "Saved work" })
    expect(savedLink).toBeInTheDocument()
    expect(screen.queryByText("3")).not.toBeInTheDocument()
  })

  it("renders 999+ instead of the raw count when the folder count is capped", () => {
    renderNav([folder({ count: 1000, count_capped: true })])

    expect(screen.getByRole("link", { name: "Saved work 999+" })).toBeInTheDocument()
    expect(screen.queryByText("1000")).not.toBeInTheDocument()
  })

  it("patches saved folder positions after drag reordering", async () => {
    renderNav([
      folder({ id: 1, name: "Review", position: 0, count: 0 }),
      folder({ id: 2, name: "Blocked", position: 1, count: 0 }),
      folder({ id: 3, name: "Landing", position: 2, count: 0 })
    ])

    const { target } = dragSavedFolder("Review", "Landing")
    fireEvent.drop(target)

    await waitFor(() => {
      expect(writes.updates.get(2)).toMatchObject({ name: "Blocked", position: 0 })
      expect(writes.updates.get(3)).toMatchObject({ name: "Landing", position: 1 })
      expect(writes.updates.get(1)).toMatchObject({ name: "Review", position: 2 })
    })
  })

  it("keeps the reordered saved folder as a valid drop target", () => {
    renderNav([
      folder({ id: 1, name: "Review", position: 0, count: 0 }),
      folder({ id: 2, name: "Blocked", position: 1, count: 0 }),
      folder({ id: 3, name: "Landing", position: 2, count: 0 })
    ])

    const { dataTransfer, target } = dragSavedFolder("Review", "Landing")

    expect(fireEvent.dragOver(target, { dataTransfer })).toBe(false)
    expect(dataTransfer.dropEffect).toBe("move")
  })

  it("keeps in-progress saved folder ordering across equivalent parent rerenders", () => {
    const folders = [
      folder({ id: 1, name: "Review", position: 0, count: 0 }),
      folder({ id: 2, name: "Blocked", position: 1, count: 0 }),
      folder({ id: 3, name: "Landing", position: 2, count: 0 })
    ]
    const client = new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } })

    function RerenderingNav() {
      const [renderCount, setRenderCount] = useState(0)
      const clonedFolders = folders.map((item) => ({ ...item }))

      return (
        <>
          <button onClick={() => setRenderCount((count) => count + 1)} type="button">
            Rerender {renderCount}
          </button>
          <DashboardSmartFolderNav payload={payload({ smart_folders: clonedFolders })} prefix="" search="" />
        </>
      )
    }

    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/dashboard/jobs"]}>
          <RerenderingNav />
        </MemoryRouter>
      </QueryClientProvider>
    )

    dragSavedFolder("Review", "Landing")
    expect(savedFolderLabels()).toEqual(["Blocked", "Landing", "Review"])

    fireEvent.click(screen.getByRole("button", { name: "Rerender 0" }))

    expect(savedFolderLabels()).toEqual(["Blocked", "Landing", "Review"])
  })

  it("does not render menu controls for builtin folders", () => {
    renderNav([folder({ id: 7, name: "Inbox", key: "inbox", kind: "builtin", position: 0, path: "/dashboard/jobs?smart_folder_id=7" })])

    expect(screen.getByRole("link", { name: "Inbox 3" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Actions for Inbox" })).not.toBeInTheDocument()
  })

  it("keeps normal built-in folders as full-row links", () => {
    renderNav([folder({ id: 7, name: "Inbox", key: "inbox", kind: "builtin", position: 0, path: "/dashboard/jobs?smart_folder_id=7" })])

    const inboxLink = screen.getByRole("link", { name: "Inbox 3" })

    expect(inboxLink.tagName).toBe("A")
    expect(inboxLink).toHaveClass("flex", "min-w-0", "items-center", "justify-between", "gap-2", "rounded", "px-2", "py-1.5", "text-sm")
    expect(inboxLink).toHaveAttribute("href", "/dashboard/jobs?smart_folder_id=7")
  })

  it("links the queued blocked count to the blocked queued subset", () => {
    const { currentLocation } = renderNav([
      folder({ id: 7, name: "Queued", key: "queued", kind: "builtin", position: 0, count: 4, blocked_count: 2, path: "/dashboard/jobs?smart_folder_id=7" })
    ])

    fireEvent.click(screen.getByRole("button", { name: "Show 2 blocked queued jobs" }))

    expect(currentLocation()).toBe("/dashboard/jobs?smart_folder_id=7&start_blocked=1")
  })

  it("leaves keyboard activation of the blocked-count badge to the badge", () => {
    const { currentLocation } = renderNav([
      folder({ id: 7, name: "Queued", key: "queued", kind: "builtin", position: 0, count: 4, blocked_count: 2, path: "/dashboard/jobs?smart_folder_id=7" })
    ])

    expect(fireEvent.keyDown(screen.getByRole("button", { name: "Show 2 blocked queued jobs" }), { key: "Enter" })).toBe(true)
    expect(fireEvent.keyDown(screen.getByRole("button", { name: "Show 2 blocked queued jobs" }), { key: " " })).toBe(true)
    expect(currentLocation()).toBe("/dashboard/jobs")
  })

  it("keeps the dashboard blocked-count built-in row clickable outside the blocked badge", () => {
    const { currentLocation } = renderNav([
      folder({ id: 7, name: "Queued", key: "queued", kind: "builtin", position: 0, count: 4, blocked_count: 2, path: "/dashboard/jobs?smart_folder_id=7" })
    ])

    fireEvent.click(screen.getByRole("link", { name: "Queued 4" }))

    expect(currentLocation()).toBe("/dashboard/jobs?smart_folder_id=7")
  })

  it("uses the folder name as fallback when no translation key is set on a builtin folder", () => {
    renderNav([folder({ id: 7, name: "Custom Builtin", key: null, kind: "builtin", position: 0, path: "/dashboard/jobs?smart_folder_id=7" })])

    expect(screen.getByRole("link", { name: "Custom Builtin 3" })).toBeInTheDocument()
  })

  it("does not make builtin folders draggable", () => {
    renderNav([
      folder({ id: 1, name: "Inbox", key: "inbox", kind: "builtin", visibility: "always", count: null }),
      folder({ id: 2, name: "Saved review", kind: "user_defined", visibility: "user_defined", position: 0, count: 0 })
    ])

    const foldersNav = screen.getByRole("navigation", { name: "Dashboard smart folders" })
    expect(within(foldersNav).getByRole("link", { name: "Inbox" })).toHaveAttribute("draggable", "false")
    expect(screen.getByRole("link", { name: "Saved review 0" }).parentElement).toHaveAttribute("draggable", "true")
  })

  it("hides folder save controls when the selected user-defined folder has not changed", () => {
    renderNav([folder({ active: true })], {
      payload: { active_smart_folder_id: 101, active_smart_folder_filter: savedFilter, filter: savedFilter },
      search: "?smart_folder_id=101"
    })

    expect(screen.queryByRole("button", { name: "Update Saved work" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Save folder" })).not.toBeInTheDocument()
  })

  it("shows update and save controls when a selected user-defined folder filter changes", () => {
    renderNav([folder({ active: true })], {
      payload: { active_smart_folder_id: 101, active_smart_folder_filter: savedFilter, filter: changedFilter },
      search: "?smart_folder_id=101&q=changed"
    })

    expect(screen.getByRole("button", { name: "Update Saved work" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Save folder" })).toBeInTheDocument()
  })

  it("hides save controls while user-defined folder navigation is waiting for current rows", () => {
    renderNav(
      [
        folder({ id: 101, name: "Review", active: false, path: "/dashboard/jobs?smart_folder_id=101" }),
        folder({ id: 102, name: "Blocked", active: true, path: "/dashboard/jobs?smart_folder_id=102" })
      ],
      {
        payload: {
          active_smart_folder_id: 102,
          active_smart_folder_filter: changedFilter,
          filter: savedFilter,
          rows_current_for_search: false
        },
        search: "?smart_folder_id=102"
      }
    )

    expect(screen.queryByRole("button", { name: "Update Blocked" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Save folder" })).not.toBeInTheDocument()
  })

  it("shows only save controls when a selected builtin folder filter changes", () => {
    renderNav([folder({ id: 7, name: "Inbox", key: "inbox", kind: "builtin", active: true, path: "/dashboard/jobs?smart_folder_id=7" })], {
      payload: { active_smart_folder_id: 7, active_smart_folder_filter: savedFilter, filter: changedFilter },
      search: "?smart_folder_id=7&q=changed"
    })

    expect(screen.queryByRole("button", { name: "Update Inbox" })).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Save folder" })).toBeInTheDocument()
  })

  it("hides save controls while builtin folder navigation is waiting for current rows", () => {
    renderNav(
      [
        folder({ id: 7, name: "Inbox", key: "inbox", kind: "builtin", active: false, path: "/dashboard/jobs?smart_folder_id=7" }),
        folder({ id: 8, name: "Queued", key: "queued", kind: "builtin", active: true, path: "/dashboard/jobs?smart_folder_id=8" })
      ],
      {
        payload: {
          active_smart_folder_id: 8,
          active_smart_folder_filter: changedFilter,
          filter: savedFilter,
          rows_current_for_search: false
        },
        search: "?smart_folder_id=8"
      }
    )

    expect(screen.queryByRole("button", { name: "Update Queued" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Save folder" })).not.toBeInTheDocument()
  })

  it("shows save controls when filters are applied without a selected folder", () => {
    renderNav([folder({})], {
      payload: { active_smart_folder_id: null, filter: changedFilter },
      search: "?q=changed"
    })

    expect(screen.getByLabelText("Folder name")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Save folder" })).toBeInTheDocument()
  })

  it("shows the All epics link for the epic subject when there are multiple users", () => {
    renderNav([], {
      payload: { subject: "epic", ownership: { scope: "team", owner_id: null, team_user_count: 2, badges_visible: true } }
    })

    expect(screen.getByRole("link", { name: "All epics" })).toBeInTheDocument()
  })

  it("hides the All epics link for the epic subject on a single-user instance", () => {
    renderNav([], {
      payload: { subject: "epic", ownership: { scope: "team", owner_id: null, team_user_count: 1, badges_visible: false } }
    })

    expect(screen.queryByRole("link", { name: "All epics" })).not.toBeInTheDocument()
  })

  it("does not affect the All jobs/All workflows links on a single-user instance", () => {
    renderNav([], {
      payload: { subject: "workflow", ownership: { scope: "team", owner_id: null, team_user_count: 1, badges_visible: false } }
    })

    expect(screen.getByRole("link", { name: "All workflows" })).toBeInTheDocument()
  })

  it("renders a when_present builtin folder like Backlog outside the More disclosure", () => {
    renderNav([
      folder({
        id: 7,
        name: "Backlog",
        key: "backlogged_jobs",
        kind: "builtin",
        visibility: "when_present",
        position: 0,
        count: 2,
        path: "/dashboard/jobs?smart_folder_id=7"
      }),
      folder({ id: 8, name: "Stale", key: "stale", kind: "builtin", visibility: "on_demand", position: 1, count: 1, path: "/dashboard/jobs?smart_folder_id=8" })
    ])

    const foldersNav = screen.getByRole("navigation", { name: "Dashboard smart folders" })
    expect(within(foldersNav).getByRole("link", { name: "Backlog 2" })).toBeInTheDocument()
    expect(screen.getByText("More")).toBeInTheDocument()

    const moreDisclosure = screen.getByText("More").closest("details")!
    expect(within(moreDisclosure).queryByRole("link", { name: "Backlog 2" })).not.toBeInTheDocument()
    expect(within(moreDisclosure).getByRole("link", { name: "Stale 1" })).toBeInTheDocument()
  })

  it("navigates to the backlog-filtered Job list when the Backlog folder is followed", () => {
    const { currentLocation } = renderNav([
      folder({
        id: 7,
        name: "Backlog",
        key: "backlogged_jobs",
        kind: "builtin",
        visibility: "when_present",
        position: 0,
        count: 1,
        path: "/dashboard/jobs?smart_folder_id=7"
      })
    ])

    fireEvent.click(screen.getByRole("link", { name: "Backlog 1" }))

    expect(currentLocation()).toBe("/dashboard/jobs?smart_folder_id=7")
  })

  it("compares selected folder filters independent of object key order", () => {
    renderNav([folder({ active: true })], {
      payload: {
        active_smart_folder_id: 101,
        active_smart_folder_filter: { and: [{ value: "open", op: "is", field: "state" }] },
        filter: { and: [{ field: "state", op: "is", value: "open" }] }
      },
      search: "?smart_folder_id=101&q=unchanged"
    })

    expect(screen.queryByRole("button", { name: "Update Saved work" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Save folder" })).not.toBeInTheDocument()
  })
})
