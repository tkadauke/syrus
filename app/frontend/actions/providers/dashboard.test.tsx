import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, within, waitFor } from "@testing-library/react"
import { MemoryRouter, useLocation } from "react-router-dom"
import { afterEach, expect, it, vi } from "vitest"
import { ActionScope, useActionContext } from "../ActionScope"
import { actionHarness } from "../testing"
import type { ActionContext } from "../context"
import { DashboardActions } from "../../routes/dashboard/DashboardActions"
import { DashboardTable } from "../../routes/Dashboard"
import { dashboardJobItem, dashboardPayload } from "../../test/app/dashboardPayloads"
import type { DashboardPayload } from "../../api/dashboard"
import * as api from "../../api/client"
import jobs from "./dashboard_jobs"
import view from "./dashboard"
import "../../i18n"

afterEach(() => vi.restoreAllMocks())
const path = "/dashboard/jobs"
function setup() {
  const payload = dashboardPayload({
    items: [9, 4].map((id) => dashboardJobItem({ id, action_revision: "revision" + id })),
    active_smart_folder_id: 12,
    smart_folders: [{ id: 12, kind: "user_defined", name: "Mine", position: 1 }],
    filter: { and: [{ field: "state", op: "eq", value: "running" }] }
  }) as unknown as DashboardPayload
  payload.controls.priorities = [{ value: "high", label: "High" }]
  let store!: ActionContext
  function List({ data }: { data: DashboardPayload }) {
    store = useActionContext()!
    const { search } = useLocation()
    return (
      <>
        <output data-testid="query">{search}</output>
        <DashboardActions payload={data} pathname={path} search={search} />
        <DashboardTable payload={data} pathname={path} search={search} prefix="" setupStatus={null} />
      </>
    )
  }
  const cache = new QueryClient()
  const content = (data: DashboardPayload) => (
    <QueryClientProvider client={cache}>
      <MemoryRouter initialEntries={[path]}>
        <ActionScope bootstrap={{ current_user: { id: 1, role: "user", locale: "en", admin: false }, app: { enabled_plugins: [] } }}>
          <List data={data} />
        </ActionScope>
      </MemoryRouter>
    </QueryClientProvider>
  )
  const result = render(content(payload))
  return { store, cache, change: (data: Partial<DashboardPayload>) => result.rerender(content({ ...payload, ...data })) }
}
async function choose(label: RegExp) {
  fireEvent.click(screen.getByRole("button", { name: "Actions" }))
  fireEvent.click(await within(screen.getByRole("dialog")).findByRole("button", { name: label }))
  if (label.test("Select all visible rows")) await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
}
it("covers all inventory IDs only in a mounted list and requires two visible Jobs", async () => {
  const { store, change } = setup()
  const before = store.snapshot()
  expect(jobs.commands(before)).toEqual([])
  await choose(/Select all visible rows/)
  const selection = store.snapshot()
  expect(selection.selection.map((row) => row.id)).toEqual(["9", "4"])
  expect(jobs.commands(selection).flatMap((row) => row.inventory)).toEqual(Array.from({ length: 19 }, (_, i) => 199 + i))
  expect(view.commands(selection).flatMap((row) => row.inventory)).toEqual(Array.from({ length: 14 }, (_, i) => 19 + i))
  change({ items: [dashboardJobItem({ id: 4, action_revision: "revision4" })] as unknown as DashboardPayload["items"] })
  expect(store.snapshot().selection.map((row) => row.id)).toEqual(["4"])
  expect(jobs.commands(store.snapshot())).toEqual([])
  expect(jobs.commands(selection)).toEqual([])
})
it("puts eligible selection actions first and shows the shared priority before choosing", async () => {
  setup()
  vi.spyOn(api, "postJson").mockResolvedValue({ rows: [{ key: "retry", disabled: "Busy" }, { key: "set_priority" }, { key: "claim" }] })
  await choose(/Select all visible rows/)
  fireEvent.click(screen.getByRole("button", { name: "Actions" }))
  const menu = within(screen.getByRole("dialog"))
  const priority = await menu.findByRole("button", { name: /Change priority/ })
  expect(menu.getAllByRole("button")[0]).toBe(priority)
  expect(priority).toHaveTextContent("Currently High")
  expect(menu.getByRole("button", { name: /Retry selected/ })).toBeDisabled()
  const search = menu.getByRole("textbox")
  fireEvent.keyDown(search, { key: "Enter", isComposing: true })
  expect(priority).toBeVisible()
  fireEvent.keyDown(search, { key: "Enter", repeat: true })
  expect(priority).toBeVisible()
  fireEvent.keyDown(search, { key: "Enter" })
  expect(screen.getByRole("dialog", { name: "Change priority" })).toHaveTextContent("Currently High")
})

it("describes mixed priorities without implying a common value", async () => {
  const { change } = setup()
  change({
    items: ["high", "low"].map((priority, id) =>
      dashboardJobItem({ id: id + 1, priority, action_revision: "revision" + id })
    ) as unknown as DashboardPayload["items"]
  })
  vi.spyOn(api, "postJson").mockResolvedValue({ rows: [{ key: "set_priority" }] })
  await choose(/Select all visible rows/)
  await choose(/Change priority/)
  expect(screen.getByRole("dialog")).toHaveTextContent("Mixed priorities")
})

it("shows exact identifiers and chosen priority, supports cancellation and submits one ordered selection", async () => {
  setup()
  const send = vi
    .spyOn(api, "postJson")
    .mockImplementation(async (path) => (path.endsWith("discover") ? { rows: [{ key: "set_priority" }] } : { message: "Updated" }))
  await choose(/Select all visible rows/)
  await choose(/Change priority/)
  fireEvent.click(screen.getByRole("button", { name: "High" }))
  const confirmation = screen.getByRole("dialog")
  expect(confirmation).toHaveTextContent("JOB-9, JOB-4")
  expect(within(confirmation).getByText("JOB-9,")).toBeVisible()
  expect(within(confirmation).getByText("JOB-4")).toBeVisible()
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  expect(send.mock.calls.some(([path]) => path.endsWith("/bulk"))).toBe(false)
  await choose(/Change priority/)
  fireEvent.click(screen.getByRole("button", { name: "High" }))
  fireEvent.click(screen.getByRole("button", { name: "Confirm" }))
  expect(await screen.findByText("Updated")).toBeVisible()
  expect(send.mock.calls.find(([path]) => path.endsWith("/bulk"))?.[1]).toMatchObject({
    job_ids: [9, 4],
    priority: "high",
    account: 1,
    bulk_action: "set_priority",
    targets: [
      { id: "9", revision: "revision9" },
      { id: "4", revision: "revision4" }
    ]
  })
})
it("retires prepared commands when the visible selection changes and honors server denial", async () => {
  const { store, change } = setup()
  await choose(/Select all visible rows/)
  vi.spyOn(api, "postJson").mockResolvedValue({ rows: [{ key: "close" }, { key: "retry", disabled: "Busy" }] })
  const harness = actionHarness({ source: "browser", commands: () => [] })
  try {
    const snapshot = store.snapshot()
    harness.context.update(snapshot)
    harness.context.publish(snapshot)
    const rows = await harness.search("Jobs")
    expect(rows.map((row) => row.key)).toEqual(["retry", "close"])
    expect(harness.client.prepare(rows[0])).toBeUndefined()
    const prepared = harness.client.prepare(rows[1])!
    change({ items: [] })
    expect(await prepared.execute(true)).toBeUndefined()
  } finally {
    harness.dispose()
  }
})

it("uses the effective view, filter and ordering when copying a link and keeps pinned columns out of reset", async () => {
  setup()
  const writeText = vi.fn().mockResolvedValue(undefined)
  const original = Object.getOwnPropertyDescriptor(navigator, "clipboard")
  Object.defineProperty(navigator, "clipboard", { configurable: true, value: { writeText } })
  try {
    await choose(/Copy filtered link/)
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
    const link = new URL(writeText.mock.calls[0][0])
    expect(link.pathname).toBe(path)
    expect(Object.fromEntries(link.searchParams)).toMatchObject({ view: "list", smart_folder_id: "12", sort_column: "created_at", sort_direction: "desc" })
    expect(JSON.parse(atob(link.searchParams.get("q")!))).toMatchObject({ and: [{ field: "state", value: "running" }] })
    const save = vi.spyOn(api, "patchJson").mockResolvedValue({})
    await choose(/Reset column order/)
    await waitFor(() =>
      expect(save).toHaveBeenCalledWith("/api/v1/app/dashboard/preferences", {
        subject: "job",
        visible_columns: ["state", "repository", "latest", "workflows_count", "started"]
      })
    )
  } finally {
    if (original) Object.defineProperty(navigator, "clipboard", original)
    else Reflect.deleteProperty(navigator, "clipboard")
  }
})

it("does not offer folder mutations for a built-in or actions for placeholder rows", async () => {
  const { store, change } = setup()
  change({ smart_folders: [], active_smart_folder_id: null, filter: { and: [] } })
  const context = store.snapshot()
  const visible = view
    .commands(context)
    .filter((command) => command.eligible(context))
    .flatMap((command) => command.inventory)
  for (const id of [29, 30, 31, 32]) expect(visible).not.toContain(id)
  change({ rows_current_for_search: false })
  expect(view.commands(store.snapshot())).toEqual([])
})

it("confirms Approve reviews before opening the screen and cancels without a vote", async () => {
  setup()
  const send = vi.spyOn(api, "postJson").mockImplementation(async (path) => {
    if (path.endsWith("discover")) return { rows: [{ key: "review_approve" }] }
    return {
      review_jobs: [9, 4].map((id) => ({
        id,
        title: "Review",
        diff: "patch " + id,
        head_sha: "head-" + id,
        job_path: "/jobs/" + id,
        repository: { slug: "owner/project" },
        review_revision: "revision" + id
      }))
    }
  })
  await choose(/Select all visible rows/)
  await choose(/Approve reviews/)
  const confirmation = screen.getByRole("dialog")
  expect(confirmation).toHaveTextContent("JOB-9, JOB-4")
  expect(within(confirmation).getByText("JOB-9,")).toBeVisible()
  expect(within(confirmation).getByText("JOB-4")).toBeVisible()
  fireEvent.click(screen.getByRole("button", { name: "Confirm" }))
  expect(await screen.findByText("patch 9")).toBeVisible()
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  expect(send.mock.calls.filter(([url]) => url.endsWith("/bulk")).map(([, body]) => body)).toEqual([expect.objectContaining({ bulk_action: "review_approve" })])
})

it("opens the dedicated review screen with every diff and requires all approvals", async () => {
  setup()
  const reviews = [9, 4].map((id) => ({
    id,
    title: "Review",
    diff: "diff " + id,
    head_sha: "commit-" + id,
    job_path: "/jobs/" + id,
    repository: { slug: "owner/project" },
    review_revision: "review" + id
  }))
  const send = vi.spyOn(api, "postJson").mockImplementation(async (path, body) => {
    if (path.endsWith("discover")) return { rows: [{ key: "commit_review_approval" }] }
    if ((body as { bulk_action: string }).bulk_action === "review_approve") return { review_jobs: reviews }
    return { message: "Approved both" }
  })
  await choose(/Select all visible rows/)
  await choose(/Commit review approvals/)
  expect(await screen.findByText("diff 9")).toBeVisible()
  expect(screen.getByText("diff 4")).toBeVisible()
  expect(screen.getByText("commit-9")).toBeVisible()
  expect(screen.getByText("commit-4")).toBeVisible()
  const dialog = within(screen.getByRole("dialog"))
  const commit = dialog.getByRole("button", { name: "Commit review approvals" })
  fireEvent.click(dialog.getByRole("checkbox", { name: /JOB-4/ }))
  expect(commit).toBeDisabled()
  fireEvent.click(dialog.getByRole("checkbox", { name: /JOB-9/ }))
  fireEvent.click(commit)
  expect(await screen.findByText("Approved both")).toBeVisible()
  expect(send.mock.calls.at(-1)?.[1]).toMatchObject({
    bulk_action: "commit_review_approval",
    review_revisions: { "4": "review4", "9": "review9" },
    approval_choices: { "4": "approve", "9": "approve" }
  })
})

it("dispatches confirmed actions to the dashboard workflow with every target in display order", async () => {
  const { store } = setup()
  await choose(/Select all visible rows/)
  const snapshot = store.snapshot()
  const actions = jobs.commands(snapshot)
  const send = vi
    .spyOn(api, "postJson")
    .mockImplementation(async (path) => (path.endsWith("discover") ? { rows: actions.map(({ key }) => ({ key })) } : { message: "Done" }))
  const harness = actionHarness({ source: "browser", commands: () => [] })
  const cases: [number, string, string?, Record<string, string>?][] = [
    [199, "retry"],
    [200, "retry:codex", "codex"],
    [201, "close"],
    [202, "approve"],
    [203, "accept_triage"],
    [204, "claim"],
    [205, "release_claim"],
    [206, "release_from_backlog"],
    [207, "move_to_backlog"],
    [208, "assign_owner", "2", { owner_user_id: "2" }],
    [209, "set_priority", "high", { priority: "high" }],
    [210, "pause"],
    [211, "unpause"],
    [214, "apply_tag", "Ready", { tag_name: "Ready" }],
    [216, "add_to_epic", "7", { epic_id: "7" }]
  ]
  try {
    harness.context.update(snapshot)
    harness.context.publish(snapshot)
    for (const [id, key, input, values] of cases) {
      const row = (await harness.search("Jobs")).find((item) => item.inventory.includes(id))!
      const prepared = harness.client.prepare(row, input)!
      expect(prepared.targets).toEqual(snapshot.selection)
      expect(await prepared.execute()).toBeUndefined()
      expect(await prepared.execute(true)).toMatchObject({ status: "completed" })
      expect(send.mock.calls.at(-1)?.[1]).toMatchObject({ bulk_action: key, job_ids: [9, 4], ...values })
    }
  } finally {
    harness.dispose()
  }
})

it("copies and exports only the selected records in the order shown", async () => {
  setup()
  await choose(/Select all visible rows/)
  vi.spyOn(api, "postJson").mockResolvedValue({ rows: [{ key: "copy_identifiers" }, { key: "export_selection" }] })
  const writeText = vi.fn().mockResolvedValue(undefined)
  const original = Object.getOwnPropertyDescriptor(navigator, "clipboard")
  Object.defineProperty(navigator, "clipboard", { configurable: true, value: { writeText } })
  const download = vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => {})
  const create = vi.fn(() => "blob:export")
  class DownloadURL extends URL {
    static createObjectURL = create
    static revokeObjectURL = vi.fn()
  }
  vi.stubGlobal("URL", DownloadURL)
  try {
    await choose(/Copy identifiers/)
    await waitFor(() => expect(writeText).toHaveBeenCalledWith("JOB-9, JOB-4"))
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
    await choose(/Export selection/)
    fireEvent.click(screen.getByRole("button", { name: "JSON" }))
    await waitFor(() => expect(download).toHaveBeenCalled())
    const blob = vi.mocked(URL.createObjectURL).mock.calls[0][0] as Blob
    const text = await new Promise<string>((resolve) => {
      const reader = new FileReader()
      reader.onload = () => resolve(String(reader.result))
      reader.readAsText(blob)
    })
    expect(JSON.parse(text).map((record: { id: string }) => record.id)).toEqual(["JOB-9", "JOB-4"])
  } finally {
    vi.unstubAllGlobals()
    if (original) Object.defineProperty(navigator, "clipboard", original)
    else Reflect.deleteProperty(navigator, "clipboard")
  }
})

it("applies optional columns and confirms the current folder by name and ID before deletion", async () => {
  setup()
  const save = vi.spyOn(api, "patchJson").mockResolvedValue({})
  const remove = vi.spyOn(api, "deleteJson").mockResolvedValue({})
  await choose(/Configure columns/)
  fireEvent.click(within(screen.getByRole("dialog")).getByLabelText("Owner"))
  fireEvent.click(screen.getByRole("button", { name: "Apply" }))
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  expect(save.mock.calls[0][1]).toMatchObject({ visible_columns: expect.arrayContaining(["owner"]) })
  await choose(/Delete smart folder/)
  expect(screen.getByText("Mine · #12")).toBeVisible()
  expect(remove).not.toHaveBeenCalled()
  fireEvent.click(screen.getByRole("button", { name: "Confirm" }))
  await waitFor(() => expect(remove).toHaveBeenCalledWith("/api/v1/app/smart_folders/12"))
})

it("switches views using folder preferences and updates the URL", async () => {
  const { change } = setup()
  const save = vi.spyOn(api, "patchJson").mockResolvedValue({})
  await choose(/Switch to Kanban/)
  await waitFor(() => expect(screen.getByTestId("query")).toHaveTextContent("view=kanban"))
  expect(save.mock.calls[0][1]).toMatchObject({ view: "kanban", active_smart_folder_id: 12 })
  change({ view: "kanban", lanes: [] })
  await choose(/Switch to table/)
  await waitFor(() => expect(screen.getByTestId("query")).toHaveTextContent("view=list"))
  expect(save.mock.calls.at(-1)?.[1]).toMatchObject({ view: "list", active_smart_folder_id: 12 })
})

it("groups, sorts and refreshes the current list", async () => {
  const { cache } = setup()
  const save = vi.spyOn(api, "patchJson").mockResolvedValue({})
  await choose(/Group by/)
  fireEvent.click(within(screen.getByRole("dialog")).getByRole("button", { name: "Priority" }))
  await waitFor(() => expect(screen.getByTestId("query")).toHaveTextContent("group_by=priority"))
  await choose(/Sort by/)
  fireEvent.click(within(screen.getByRole("dialog")).getByRole("button", { name: /State ↑/ }))
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  expect(save.mock.calls[0][1]).toMatchObject({ sort_column: "state", sort_direction: "asc", active_smart_folder_id: 12 })
  cache.setQueryData(["dashboard", "rows"], {})
  await choose(/Refresh results/)
  await waitFor(() => expect(cache.getQueryState(["dashboard", "rows"])?.isInvalidated).toBe(true))
})

it("clears selected Jobs and resets the effective filter without losing the editable folder", async () => {
  const { store } = setup()
  await choose(/Select all visible rows/)
  vi.spyOn(api, "postJson").mockResolvedValue({ rows: [] })
  await choose(/Clear selection/)
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  expect(store.snapshot().selection).toEqual([])
  await choose(/Clear filters/)
  await waitFor(() => expect(screen.getByTestId("query")).toHaveTextContent("smart_folder_id=12"))
  const q = new URLSearchParams(screen.getByTestId("query").textContent ?? "").get("q")
  expect(JSON.parse(atob(q!))).toEqual({ and: [] })
})

it("saves the current filter and edits only the active smart folder", async () => {
  setup()
  const update = vi.spyOn(api, "patchJson").mockResolvedValue({})
  const create = vi.spyOn(api, "postJson").mockResolvedValue({ smart_folder: { id: 17 } })
  await choose(/Edit smart folder/)
  fireEvent.change(screen.getByRole("textbox"), { target: { value: "Updated" } })
  fireEvent.click(screen.getByRole("button", { name: "Apply" }))
  await waitFor(() => expect(screen.getByTestId("query")).toHaveTextContent("smart_folder_id=12"))
  expect(update.mock.calls[0][0]).toBe("/api/v1/app/smart_folders/12")
  expect(update.mock.calls[0][1]).toMatchObject({ smart_folder: { name: "Updated" } })
  await choose(/Save as smart folder/)
  fireEvent.change(screen.getByRole("textbox"), { target: { value: "Saved" } })
  fireEvent.click(screen.getByRole("button", { name: "Apply" }))
  await waitFor(() => expect(screen.getByTestId("query")).toHaveTextContent("smart_folder_id=17"))
  expect(create.mock.calls[0][1]).toMatchObject({
    subject_type: "job",
    smart_folder: { name: "Saved" },
    filter: JSON.stringify({ and: [{ field: "state", op: "eq", value: "running" }] })
  })
})
