import type { ActionTarget } from "@app/pluginSdk"
import { ActionScope, useActionContext } from "@app/actions/ActionScope"
import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import RepositoryIssuesTab from "./RepositoryIssues"
import type { RepositoryIssue, RepositoryIssuesPayload } from "../api/issues"
import type { RepositoryDetailRecord } from "@app/api/repositories"
import { mockViewportWidth } from "@app/test/app/viewport"

let restoreViewport: (() => void) | undefined

function repository() {
  return { id: 1, slug: "acme/widgets", github_url: "https://github.com/acme/widgets", trigger_label: "syrus" } as unknown as RepositoryDetailRecord
}

function tabs() {
  return [
    { key: "overview", label: "Overview", path: "/repositories/1" },
    { key: "github_source.issues", label: "GitHub Issues", path: "/repositories/1/plugin/issues" }
  ]
}

function issue(overrides: Partial<RepositoryIssue> = {}): RepositoryIssue {
  return {
    action_target: { type: "githubIssue", id: "1:" + (overrides.number ?? 7), revision: "v1" },
    number: 7,
    title: "Fix the forum",
    state: "open",
    html_url: "https://github.com/acme/widgets/issues/7",
    body_excerpt: "Line one Line two",
    user_login: "alice",
    created_at: "2026-01-01T00:00:00Z",
    labels: [{ name: "bug", color: "d73a4a" }],
    delegated: false,
    linked_pull_request: null,
    ...overrides
  }
}

function paths() {
  return {
    github_issues_path: "https://github.com/acme/widgets/issues",
    app_close_issue_path: "/api/v1/app/repositories/1/issues/close",
    app_delegate_issue_path: "/api/v1/app/repositories/1/issues/delegate",
    app_bulk_issues_path: "/api/v1/app/repositories/1/issues/bulk"
  }
}

function folderPaths() {
  return {
    all: "/repositories/1?tab=github_issues&folder=all",
    inbox: "/repositories/1?tab=github_issues&folder=inbox",
    delegated: "/repositories/1?tab=github_issues&folder=delegated",
    open: "/repositories/1?tab=github_issues&folder=open",
    closed: "/repositories/1?tab=github_issues&folder=closed"
  }
}

const ISSUE_FILTER_SCHEMA = [
  {
    field: "preset",
    label: "Preset",
    bucket: "preset",
    operators: ["is"],
    values: [
      { value: "inbox", label: "Inbox" },
      { value: "delegated", label: "Delegated" },
      { value: "open", label: "Open" },
      { value: "closed", label: "Closed" }
    ]
  },
  { field: "query", label: "Search", bucket: "string", operators: ["contains"], values: [], free_text_search: true }
]

function issuesPayload(overrides: Partial<RepositoryIssuesPayload> = {}): RepositoryIssuesPayload {
  return {
    action_account: 1,
    can_write: true,
    repository: repository(),
    folder: "inbox",
    query: null,
    filter: { and: [] },
    filter_schema: ISSUE_FILTER_SCHEMA,
    untouched_preset: true,
    sort: { column: "created_at", direction: "desc" },
    issue_count: 1,
    issues: [issue()],
    folder_counts: { all: 1, inbox: 1, delegated: 0, open: 1, closed: 0 },
    folder_paths: folderPaths(),
    paths: paths(),
    ...overrides
  }
}

function decodeFilterTree(q: string): { and?: Array<{ field: string; op: string; value?: unknown }> } {
  const normalized = q.replace(/-/g, "+").replace(/_/g, "/")
  const base64 = normalized.padEnd(Math.ceil(normalized.length / 4) * 4, "=")
  const bytes = Uint8Array.from(atob(base64), (character) => character.charCodeAt(0))
  return JSON.parse(new TextDecoder().decode(bytes))
}

function encodeFilterTree(tree: Record<string, unknown>): string {
  const bytes = new TextEncoder().encode(JSON.stringify(tree))
  const binary = Array.from(bytes, (byte) => String.fromCharCode(byte)).join("")
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
}

function renderRoute(initialEntry = "/repositories/1/plugin/issues", inspect?: (selection: readonly ActionTarget[]) => void) {
  function SelectionProbe() {
    const context = useActionContext()!
    return <button onClick={() => inspect?.(context.snapshot().selection)}>Inspect selection</button>
  }
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  client.setQueryData(["repositories", "1", "plugin_tabs"], {
    tabs: tabs().map((tab, order) => ({ ...tab, id: tab.key, paths: [tab.path], order }))
  })
  return render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={[initialEntry]}>
        <ActionScope>
          {inspect && <SelectionProbe />}
          <Routes>
            <Route element={<RepositoryIssuesTab />} path="/repositories/:repositoryId/plugin/issues" />
          </Routes>
        </ActionScope>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function dataTransfer() {
  const data = new Map<string, string>()
  return {
    dropEffect: "move",
    effectAllowed: "move",
    getData(format: string) {
      return data.get(format) || ""
    },
    setData(format: string, value: string) {
      data.set(format, value)
    }
  }
}

function issuePosts(calls: Parameters<typeof fetch>[], action: string) {
  return calls.flatMap(([input, init]) => {
    const url = new URL(String(input), "http://test.host")
    if (url.pathname !== `/api/v1/app/repositories/1/issues/${action}` || init?.method !== "POST") return []
    return [JSON.parse(String(init.body))]
  })
}

function findRowContaining(text: string) {
  const rows = screen.getAllByRole("row")
  const match = rows.find((row) => row.textContent?.includes(text))
  if (!match) throw new Error(`No row found containing "${text}"`)
  return match
}

function approveDelegation() {
  const dialog = within(screen.getByRole("dialog"))
  fireEvent.change(dialog.getByRole("textbox"), { target: { value: "syrus" } })
  fireEvent.click(dialog.getByRole("button", { name: "Review" }))
  fireEvent.click(within(screen.getByRole("dialog")).getByRole("button", { name: /Delegate/ }))
}

describe("RepositoryIssuesTab", () => {
  afterEach(() => {
    restoreViewport?.()
    restoreViewport = undefined
    window.localStorage.removeItem("syrus.github_source.repository_issues.visible_columns")
    vi.restoreAllMocks()
  })

  it.each([320, 375, 402])("renders mobile issue cards without the desktop table at %ipx", async (width) => {
    restoreViewport = mockViewportWidth(width)
    const longLabel = "a-label-that-must-remain-inside-the-mobile-card"
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        issuesPayload({
          issues: [issue({ labels: [{ name: longLabel, color: "d73a4a" }], title: "A very long issue title that must remain inside the viewport" })]
        })
      )
    )
    renderRoute()

    const card = await screen.findByRole("article")
    expect(within(card).getByRole("link", { name: /A very long issue title/ })).toBeVisible()
    expect(within(card).getByText(longLabel)).toBeVisible()
    expect(screen.queryByRole("table")).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Select issues" })).toBeInTheDocument()
  })

  it("supports individual, select-all, and bulk actions in mobile selection mode", async () => {
    restoreViewport = mockViewportWidth(375)
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input).includes("/issues/bulk") && init?.method === "POST") {
        return Promise.resolve(jsonResponse(issuesPayload({ issues: [], issue_count: 0, message: "2 issues delegated to Syrus." })))
      }
      return Promise.resolve(jsonResponse(issuesPayload({ issues: [issue(), issue({ number: 8, title: "Second issue" })], issue_count: 2 })))
    })
    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Select issues" }))
    fireEvent.click(screen.getByRole("checkbox", { name: "Select issue #7" }))
    expect(screen.getByRole("button", { name: "Close selected" })).toBeInTheDocument()
    fireEvent.click(screen.getByRole("checkbox", { name: "Select all issues" }))
    fireEvent.click(screen.getByRole("button", { name: "Delegate selected" }))
    approveDelegation()

    await screen.findByText("2 issues delegated to Syrus.")
    expect(issuePosts(fetchSpy.mock.calls, "bulk")).toContainEqual(expect.objectContaining({ issue_numbers: [7, 8], bulk_action: "delegate" }))
  })

  it("summarizes the mobile folder, count, and active filter state", async () => {
    restoreViewport = mockViewportWidth(402)
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        issuesPayload({ folder: "open", issue_count: 12, untouched_preset: false, filter: { and: [{ field: "query", op: "contains", value: "bug" }] } })
      )
    )
    renderRoute("/repositories/1/plugin/issues?folder=open")

    expect(await screen.findByText("Open · 12 issues · Filters active")).toBeInTheDocument()
  })

  it("shows pagination status and controls on mobile", async () => {
    restoreViewport = mockViewportWidth(320)
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(issuesPayload({ issue_count: 120, page: 1, per_page: 50, total_pages: 3 })))
    renderRoute()

    expect(await screen.findByText("Showing 1–50 of 120")).toBeVisible()
    expect(screen.getByText("Previous")).toBeVisible()
    expect(screen.getByRole("button", { name: "Next" })).toBeInTheDocument()
  })

  it("keeps the configurable desktop table at the medium breakpoint", async () => {
    restoreViewport = mockViewportWidth(768)
    const longLabel = "a-label-that-must-not-force-the-desktop-issue-column-to-collapse"
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(issuesPayload({ issues: [issue({ labels: [{ name: longLabel, color: "d73a4a" }] })] })))
    renderRoute()

    const table = await screen.findByRole("table")
    expect(within(table).getByText(longLabel)).toBeVisible()
    expect(screen.getByRole("button", { name: "Columns" })).toBeInTheDocument()
    expect(screen.queryByRole("article")).not.toBeInTheDocument()
  })

  it("links the GitHub Issues tab to the plugin route", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(issuesPayload({ issues: [], issue_count: 0 })))
    renderRoute()

    const issuesLink = await screen.findByRole("link", { name: "GitHub Issues" })
    expect(issuesLink).toHaveAttribute("href", "/repositories/1/plugin/issues")
  })

  it("renders the standard smart folder navigation with counts and highlights the active folder", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        issuesPayload({
          folder: "inbox",
          folder_counts: { all: 13, inbox: 3, delegated: 2, open: 5, closed: 8 }
        })
      )
    )
    renderRoute()

    const inboxLink = await screen.findByRole("link", { name: /Inbox/ })
    expect(screen.getByRole("heading", { name: "Inbox" })).toBeVisible()
    expect(inboxLink).toHaveTextContent("3")

    const delegatedLink = screen.getByRole("link", { name: /Delegated/ })
    expect(screen.queryByRole("heading", { name: "Delegated" })).not.toBeInTheDocument()
    expect(delegatedLink).toHaveTextContent("2")
    expect(screen.getByRole("link", { name: /Open/ })).toHaveTextContent("5")
    expect(screen.getByRole("link", { name: /Closed/ })).toHaveTextContent("8")
  })

  it("renders issue rows in the shared data table with labels, author, and delegated state", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        issuesPayload({
          issues: [issue({ number: 7, title: "Fix the forum", delegated: true, labels: [{ name: "bug", color: "d73a4a" }] })]
        })
      )
    )
    renderRoute()

    expect(await screen.findByRole("link", { name: "#7" })).toHaveAttribute("href", "https://github.com/acme/widgets/issues/7")
    expect(screen.getByRole("link", { name: "Fix the forum" })).toBeInTheDocument()

    const row = findRowContaining("Fix the forum")
    expect(within(row).getByText("bug")).toBeInTheDocument()
    expect(row).toHaveTextContent("alice")
    expect(within(row).getByText("Delegated")).toBeInTheDocument()
    expect(within(row).queryByRole("button", { name: "Delegate" })).not.toBeInTheDocument()
  })

  it("shows the active folder and issue count with the column controls", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        issuesPayload({
          folder: "open",
          issue_count: 1,
          issues: [issue({ number: 7, title: "Fix the forum" })]
        })
      )
    )
    renderRoute("/repositories/1/plugin/issues?folder=open")

    expect(await screen.findByRole("button", { name: "Columns" })).toBeVisible()
    expect(screen.getByRole("heading", { name: "Open" })).toBeVisible()
    expect(screen.getByText("1 issue")).toBeVisible()
  })

  it("renders connected pull requests on issue rows", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        issuesPayload({
          issues: [
            issue({
              number: 274,
              title: "Alert logbook too verbose",
              linked_pull_request: { number: 411, url: "https://github.com/acme/widgets/pull/411" }
            })
          ]
        })
      )
    )
    renderRoute()

    await screen.findByText("Alert logbook too verbose")
    const row = findRowContaining("Alert logbook too verbose")
    expect(within(row).getByRole("link", { name: "PR #411" })).toHaveAttribute("href", "https://github.com/acme/widgets/pull/411")
  })

  it("closes an issue from the row action and refreshes the list", async () => {
    let closed = false
    const openPreset = { and: [{ field: "preset", op: "is", value: "open" }] }
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url.includes("/issues/close") && init?.method === "POST") {
        closed = true
        return Promise.resolve(jsonResponse(issuesPayload({ folder: "open", filter: openPreset, issues: [], issue_count: 0, message: "Issue #7 closed." })))
      }
      return Promise.resolve(jsonResponse(issuesPayload({ folder: "open", filter: openPreset, ...(closed ? { issues: [], issue_count: 0 } : {}) })))
    })
    renderRoute("/repositories/1/plugin/issues?folder=open")

    fireEvent.click(await screen.findByRole("button", { name: "Close" }))

    await screen.findByText("Issue #7 closed.")
    await screen.findByRole("heading", { name: "No issues in Open" })
    expect(screen.getByRole("button", { name: "Preset is Open" })).toBeInTheDocument()
    expect(issuePosts(fetchSpy.mock.calls, "close")).toContainEqual(
      expect.objectContaining({ issue_number: 7, folder: "open", sort: "created_at", direction: "desc" })
    )
  })

  it("delegates an issue from the row action", async () => {
    const inboxPreset = { and: [{ field: "preset", op: "is", value: "inbox" }] }
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url.includes("/issues/delegate") && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse(issuesPayload({ filter: inboxPreset, issues: [issue({ delegated: true })], message: "Issue #7 delegated to Syrus." }))
        )
      }
      return Promise.resolve(jsonResponse(issuesPayload({ filter: inboxPreset })))
    })
    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Delegate" }))

    await screen.findByText("Issue #7 delegated to Syrus.")
    expect(screen.getByRole("button", { name: "Preset is Inbox" })).toBeInTheDocument()
    expect(issuePosts(fetchSpy.mock.calls, "delegate")).toContainEqual(
      expect.objectContaining({ issue_number: 7, folder: "inbox", sort: "created_at", direction: "desc" })
    )
  })

  it("preserves an explicitly encoded empty filter through issue actions", async () => {
    const explicitEmpty = encodeFilterTree({ and: [] })
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input).includes("/issues/close") && init?.method === "POST") {
        return Promise.resolve(jsonResponse(issuesPayload({ folder: "all", filter: { and: [] }, issues: [], issue_count: 0, untouched_preset: false })))
      }
      return Promise.resolve(jsonResponse(issuesPayload({ folder: "all", filter: { and: [] } })))
    })
    renderRoute(`/repositories/1/plugin/issues?folder=all&q=${explicitEmpty}`)

    fireEvent.click(await screen.findByRole("button", { name: "Close" }))

    await waitFor(() =>
      expect(issuePosts(fetchSpy.mock.calls, "close")).toContainEqual(
        expect.objectContaining({ issue_number: 7, folder: "all", q: explicitEmpty, sort: "created_at", direction: "desc" })
      )
    )
  })

  it("does not render the removed issue comment action", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(issuesPayload()))
    renderRoute()

    await screen.findByRole("link", { name: "Fix the forum" })

    expect(screen.queryByRole("button", { name: "Comment" })).not.toBeInTheDocument()
    expect(screen.queryByRole("textbox")).not.toBeInTheDocument()
  })

  it.each([40, 41, 50])("reviews all %i selected issues without splitting the write", async (count) => {
    const issues = Array.from({ length: count }, (_, index) => issue({ number: index + 1, title: "Task " + (index + 1) }))
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse(issuesPayload({ issues, issue_count: count })))
    let published: readonly ActionTarget[] = []
    renderRoute("/repositories/1/plugin/issues", (selection) => {
      published = selection
    })
    fireEvent.click(await screen.findByRole("checkbox", { name: "Select all issues" }))
    const probe = screen.getByRole("button", { name: "Inspect selection" })
    fireEvent.click(probe)
    expect(published.length).toBeLessThanOrEqual(40)
    if (count === 40) expect(published).toEqual(issues.map((item) => item.action_target))
    else expect(published).toEqual([expect.objectContaining({ type: "githubIssuePage" })])
    expect(Boolean(screen.queryByText(/Actions accepts/))).toBe(count > 40)
    fireEvent.click(screen.getByRole("button", { name: "Close selected" }))
    const dialog = within(screen.getByRole("dialog"))
    expect(dialog.getAllByRole("listitem").map((item) => item.textContent)).toEqual(issues.map((item) => "#" + item.number + " " + item.title))
    fireEvent.click(dialog.getByRole("button", { name: "Cancel" }))
    expect(issuePosts(fetchSpy.mock.calls, "bulk")).toEqual([])
    fireEvent.click(screen.getByRole("button", { name: "Delegate selected" }))
    approveDelegation()
    await waitFor(() =>
      expect(issuePosts(fetchSpy.mock.calls, "bulk")).toEqual([
        expect.objectContaining({
          issue_numbers: issues.map((item) => item.number),
          action_targets: issues.map((item) => item.action_target),
          trigger_label: "syrus"
        })
      ])
    )
  })

  it("selects issues and performs a bulk delegate, disabling the button while pending", async () => {
    let resolveBulk: ((response: Response) => void) | null = null
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url.includes("/issues/bulk") && init?.method === "POST") {
        return new Promise<Response>((resolve) => {
          resolveBulk = resolve
        })
      }
      return Promise.resolve(
        jsonResponse(
          issuesPayload({
            folder: "open",
            issues: [issue({ number: 7 }), issue({ number: 8, title: "Second issue" })],
            issue_count: 2
          })
        )
      )
    })
    renderRoute("/repositories/1/plugin/issues?folder=open")

    fireEvent.click(await screen.findByRole("checkbox", { name: "Select all issues" }))
    const delegateSelected = screen.getByRole("button", { name: "Delegate selected" })
    fireEvent.click(delegateSelected)
    approveDelegation()

    await waitFor(() => {
      expect(delegateSelected).toBeDisabled()
      expect(resolveBulk).toBeTypeOf("function")
    })

    resolveBulk!(jsonResponse(issuesPayload({ folder: "open", issues: [], issue_count: 0, message: "2 issues delegated to Syrus." })))

    await screen.findByText("2 issues delegated to Syrus.")
    expect(issuePosts(fetchSpy.mock.calls, "bulk")).toContainEqual(
      expect.objectContaining({ issue_numbers: [7, 8], bulk_action: "delegate", folder: "open", sort: "created_at", direction: "desc" })
    )
  })

  it("selects the currently visible issues after a same-folder refresh", async () => {
    let currentIssue = issue({ number: 7, title: "Old issue" })
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url.includes("/issues/bulk") && init?.method === "POST") {
        return Promise.resolve(jsonResponse(issuesPayload({ folder: "open", issues: [], issue_count: 0, message: "1 issue delegated to Syrus." })))
      }

      return Promise.resolve(
        jsonResponse(
          issuesPayload({
            folder: "open",
            issues: [currentIssue],
            issue_count: 1
          })
        )
      )
    })
    renderRoute("/repositories/1/plugin/issues?folder=open")

    await screen.findByText("Old issue")
    currentIssue = issue({ number: 8, title: "Fresh issue" })
    fireEvent.click(screen.getByRole("button", { name: "Refresh" }))
    await screen.findByText("Fresh issue")

    fireEvent.click(screen.getByRole("checkbox", { name: "Select all issues" }))
    fireEvent.click(screen.getByRole("button", { name: "Delegate selected" }))
    approveDelegation()

    await screen.findByText("1 issue delegated to Syrus.")
    expect(issuePosts(fetchSpy.mock.calls, "bulk")).toContainEqual(
      expect.objectContaining({ issue_numbers: [8], bulk_action: "delegate", folder: "open", sort: "created_at", direction: "desc" })
    )
  })

  it("hides Close selected and the per-row Close action in the closed folder", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        issuesPayload({
          folder: "closed",
          issues: [issue({ state: "closed" })]
        })
      )
    )
    renderRoute("/repositories/1/plugin/issues?folder=closed")

    fireEvent.click(await screen.findByRole("checkbox", { name: "Select all issues" }))

    expect(screen.queryByRole("button", { name: "Close selected" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Delegate selected" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Close" })).not.toBeInTheDocument()
  })

  it("renders folder-specific empty states", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        issuesPayload({
          folder: "delegated",
          issues: [],
          issue_count: 0,
          folder_counts: { all: 0, inbox: 0, delegated: 0, open: 0, closed: 0 }
        })
      )
    )
    renderRoute("/repositories/1/plugin/issues?folder=delegated")

    expect(await screen.findByText("No issues in Delegated")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "View inbox" })).toBeInTheDocument()
  })

  it("renders the applied search as a FilterBar chip with a working clear-filters link", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        issuesPayload({
          folder: "open",
          query: "forum",
          filter: { and: [{ field: "query", op: "contains", value: "forum" }] },
          issue_count: 1
        })
      )
    )
    renderRoute("/repositories/1/plugin/issues?folder=open")

    expect(await screen.findByRole("button", { name: "Search contains forum" })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Clear filters" })).toBeInTheDocument()
  })

  it("shows folder presets as editable chips and moves edited filters to All", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const url = new URL(String(input), "http://test.host")
      const q = url.searchParams.get("q")
      const requestedFolder = url.searchParams.get("folder") || "open"
      return Promise.resolve(
        jsonResponse(
          issuesPayload({
            folder: requestedFolder === "delegated" ? "delegated" : "all",
            filter: requestedFolder === "delegated" ? { and: [{ field: "preset", op: "is", value: "delegated" }] } : q ? decodeFilterTree(q) : { and: [] },
            filter_schema: [
              { field: "preset", label: "Preset", bucket: "preset", operators: ["is"], values: [{ value: "delegated", label: "Delegated" }] },
              { field: "delegated", label: "Delegated", bucket: "enum", operators: ["is"], values: [{ value: "false", label: "Not delegated" }] }
            ],
            issues: [],
            issue_count: 0,
            untouched_preset: requestedFolder === "delegated"
          })
        )
      )
    })
    renderRoute("/repositories/1/plugin/issues?folder=delegated")

    expect(await screen.findByRole("button", { name: "Preset is Delegated" })).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Remove Preset filter" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith(expect.stringContaining("folder=all"), expect.anything()))
    expect(await screen.findByText("No issues match these filters")).toBeInTheDocument()
  })

  it("filters the issue list through the FilterBar's free-text search chip", async () => {
    const matching = issue({ number: 1, title: "Fix the forum" })
    const other = issue({ number: 2, title: "Unrelated bug" })
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const url = new URL(String(input), "http://test.host")
      const q = url.searchParams.get("q")
      const tree = q ? decodeFilterTree(q) : { and: [] }
      const query = tree.and?.find((chip) => chip.field === "query")?.value
      const issues =
        typeof query === "string" ? [matching, other].filter((candidate) => candidate.title.toLowerCase().includes(query.toLowerCase())) : [matching, other]

      return Promise.resolve(
        jsonResponse(
          issuesPayload({
            folder: "open",
            filter: tree,
            query: typeof query === "string" ? query : null,
            issues,
            issue_count: issues.length
          })
        )
      )
    })
    renderRoute("/repositories/1/plugin/issues?folder=open")

    await screen.findByText("Unrelated bug")

    fireEvent.click(screen.getByRole("button", { name: "+ Add filter" }))
    fireEvent.change(screen.getByPlaceholderText("Search filters..."), { target: { value: "forum" } })
    fireEvent.click(screen.getByText("Search for forum"))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith(expect.stringContaining("q="), expect.anything()))
    expect(await screen.findByRole("button", { name: "Search contains forum" })).toBeInTheDocument()
    expect(screen.getByText("Fix the forum")).toBeInTheDocument()
    expect(screen.queryByText("Unrelated bug")).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("link", { name: "Clear filters" }))
    await screen.findByText("Unrelated bug")
  })

  it("sorts through shared DataTable sortable headers and preserves plugin tab routing", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const url = new URL(String(input), "http://test.host")
      const sort = url.searchParams.get("sort") || "created_at"
      const direction = url.searchParams.get("direction") === "asc" ? "asc" : "desc"
      const rows = [issue({ number: 1, title: "Older" }), issue({ number: 2, title: "Newer" })]
      return Promise.resolve(
        jsonResponse(
          issuesPayload({
            folder: "open",
            sort: { column: sort, direction },
            issues: rows,
            issue_count: rows.length
          })
        )
      )
    })
    renderRoute("/repositories/1/plugin/issues?folder=open")

    await screen.findByText("Older")
    fireEvent.click(screen.getByRole("button", { name: /Created/ }))

    await waitFor(() => {
      const requests = fetchSpy.mock.calls.map(([input]) => new URL(String(input), "http://test.host"))
      expect(requests.filter((url) => url.pathname === "/api/v1/app/repositories/1/issues").map((url) => Object.fromEntries(url.searchParams))).toContainEqual(
        expect.objectContaining({ folder: "open", sort: "created_at", direction: "asc" })
      )
    })
  })

  it("hides optional issue columns through the shared column selector", async () => {
    vi.spyOn(window, "fetch").mockImplementation(async () =>
      jsonResponse(
        issuesPayload({
          folder: "open",
          issues: [issue({ number: 7, title: "Fix the forum" })]
        })
      )
    )
    const view = renderRoute("/repositories/1/plugin/issues?folder=open")

    expect(await screen.findByRole("columnheader", { name: /Author/ })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Columns" }))
    const menu = await screen.findByRole("menu")
    fireEvent.click(within(menu).getByRole("checkbox", { name: "Author" }))

    await waitFor(() => {
      expect(screen.queryByRole("columnheader", { name: /Author/ })).not.toBeInTheDocument()
    })
    expect(screen.getByRole("columnheader", { name: /Issue/ })).toBeInTheDocument()
    view.unmount()
    renderRoute("/repositories/1/plugin/issues?folder=open")
    await screen.findByRole("columnheader", { name: /Issue/ })
    expect(screen.queryByRole("columnheader", { name: /Author/ })).not.toBeInTheDocument()
    for (const name of [/Number/, /State/, /Status/, /Created/]) {
      expect(screen.getByRole("columnheader", { name })).toBeInTheDocument()
    }
  })

  it("reorders issue columns through header drag and keeps body cells aligned", async () => {
    vi.spyOn(window, "fetch").mockImplementation(async () =>
      jsonResponse(
        issuesPayload({
          folder: "open",
          issues: [issue({ number: 7, title: "Fix the forum", delegated: true, user_login: "ada" })]
        })
      )
    )
    const view = renderRoute("/repositories/1/plugin/issues?folder=open")

    const statusHeader = await screen.findByRole("columnheader", { name: /Status/ })
    const authorHeader = screen.getByRole("columnheader", { name: /Author/ })
    const transfer = dataTransfer()
    fireEvent.dragStart(authorHeader, { dataTransfer: transfer })
    fireEvent.dragOver(statusHeader, { dataTransfer: transfer })
    fireEvent.drop(statusHeader, { dataTransfer: transfer })

    const headers = screen.getAllByRole("columnheader").map((header) => header.textContent || "")
    expect(headers.join(" | ")).toMatch(/Issue.*Number.*State.*Author.*Status.*Created.*Actions/)
    const row = findRowContaining("Fix the forum")
    expect(row.textContent).toMatch(/Fix the forum.*#7.*open.*ada.*Delegated/)
    view.unmount()
    renderRoute("/repositories/1/plugin/issues?folder=open")
    await screen.findByRole("columnheader", { name: /Author/ })
    expect(
      screen
        .getAllByRole("columnheader")
        .map((header) => header.textContent)
        .join(" | ")
    ).toMatch(/Issue.*Number.*State.*Author.*Status.*Created.*Actions/)
  })
})
