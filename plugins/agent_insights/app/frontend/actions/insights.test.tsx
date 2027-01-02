import { screen, fireEvent } from "@testing-library/react"
import { expect, it, vi, onTestFinished } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { jsonResponse } from "@app/testSupport"
import provider from "./insights"

const keys = ["run", "review", "discuss", "preview", "promote", "schedule"]
function setup() {
  const harness = actionHarness(provider)
  onTestFinished(harness.dispose)
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (path, init) => {
    const command = init?.body && JSON.parse(String(init.body)).command
    if (String(path).endsWith("/discover")) return jsonResponse({ rows: keys.map((key) => ({ key, disabled: null })), failed: false })
    if (String(path).endsWith("/lookup"))
      return jsonResponse({
        rows: [{ id: "8", type: ["run", "schedule"].includes(command) ? "insight_repository" : "insight", revision: "7", label: "Target" }],
        failed: false
      })
    if (String(path).endsWith("/insight_schedule_config")) {
      if (init?.method === "PATCH") return jsonResponse({ message: "Saved" })
      return jsonResponse({ enabled: true, min_jobs_since_last_run: 3, max_jobs_since_last_run: 8, schedule_revision: "original" })
    }
    if (String(path).endsWith("/preview"))
      return jsonResponse({
        insight: {
          id: 8,
          display_id: "INSIGHT-8",
          title: "Review",
          summary: "Explanation",
          accessible: true,
          web_path: "/repositories/3/plugin/insights?state=all&page=1#INSIGHT-8"
        }
      })
    if (String(path).endsWith("/discuss")) return jsonResponse({ redirect_to: "/chats/5" })
    if (String(path).endsWith("/insight_suggestions/8"))
      return jsonResponse({ suggestion: { id: 8, action_revision: "7", slug: "INSIGHT-8", memory_suggestion: "Remember the review" } })
    return jsonResponse({ message: "Saved", started: true, status: "created" })
  })
  return { ...harness, fetch }
}

it("exposes the owned inventory through the shared client and retires choices on disablement", async () => {
  const { search, client, signal, context } = setup()
  const rows = await search()
  expect(rows.flatMap((row) => row.inventory)).toEqual([396, 397, 398, 399, 400, 401])
  const row = rows.find((row) => row.target === "explicit")!
  const [choice] = await client.lookup(row, "", signal)
  expect(client.prepare(row)).toBeUndefined()
  const prepared = client.prepare(row, undefined, choice)!
  context.update({ ...scope, plugins: [] })
  expect(await prepared.execute(true)).toBeUndefined()
  expect(await search()).toEqual([])
})

it("rechecks the selected record before applying an action", async () => {
  const { search, client, signal, fetch } = setup()
  const row = (await search()).find((row) => row.key === "run")!
  const [choice] = await client.lookup(row, "", signal)
  const prepared = client.prepare(row, undefined, choice)!
  if (prepared.confirmation) expect(await prepared.execute()).toBeUndefined()
  fetch.mockResolvedValueOnce(jsonResponse({ rows: [], failed: false }))
  expect(await prepared.execute(true)).toMatchObject({ status: "cancelled" })
  expect(fetch.mock.calls.every(([path]) => String(path).includes("/actions/"))).toBe(true)
})

it("executes 396 on the chosen repository", async () => {
  const id = 396,
    method = "POST",
    path = "/api/v1/app/repositories/8/run_insight_analysis"
  const { search, client, signal, fetch } = setup()
  const row = (await search()).find((row) => row.inventory.includes(id))!
  const [choice] = await client.lookup(row, "", signal)
  const prepared = client.prepare(row, undefined, choice)!
  if (prepared.confirmation) expect(await prepared.execute()).toBeUndefined()
  expect(await prepared.execute(true)).toMatchObject({ status: "completed" })
  const [url, init] = fetch.mock.calls.at(-1)!
  expect(String(url).split("?")[0]).toBe(path)
  expect(init?.method).toBe(method)
})

it.each([
  [397, "/repositories/3/plugin/insights?state=all&page=1#INSIGHT-8"],
  [398, "/chats/5"]
] as const)("opens the intended owner workflow for %i", async (id, path) => {
  const assign = vi.fn()
  vi.stubGlobal("location", { ...window.location, assign })
  onTestFinished(() => {
    vi.unstubAllGlobals()
  })
  const { search, client, signal } = setup()
  const row = (await search()).find((row) => row.inventory.includes(id))!
  const [choice] = await client.lookup(row, "", signal)
  const prepared = client.prepare(row, undefined, choice)!
  if (prepared.confirmation) expect(await prepared.execute()).toBeUndefined()
  expect(await prepared.execute(true)).toMatchObject({ status: "handoff" })
  expect(assign).toHaveBeenCalledWith(path)
})

it("shows the authorized preview for 399", async () => {
  const { search, client, signal } = setup()
  const row = (await search()).find((row) => row.inventory.includes(399))!
  const [choice] = await client.lookup(row, "", signal)
  expect(await client.prepare(row, undefined, choice)!.execute()).toMatchObject({ status: "completed", message: expect.stringContaining("Explanation") })
})

it("reviews the memory text before promoting with 400", async () => {
  const { search, client, signal, fetch } = setup()
  const row = (await search()).find((row) => row.inventory.includes(400))!
  const [choice] = await client.lookup(row, "", signal)
  const result = client.prepare(row, undefined, choice)!.execute()
  expect(await screen.findByRole("dialog")).toHaveTextContent("Remember the review")
  fireEvent.click(screen.getByRole("button", { name: "Promote to repository memory" }))
  expect(await result).toMatchObject({ status: "completed" })
  expect(fetch.mock.calls.at(-1)?.[0]).toBe("/api/v1/app/admin/insights/8/promote_memory")
})

async function openSchedule() {
  const harness = setup()
  const row = (await harness.search()).find((row) => row.inventory.includes(401))!
  const [choice] = await harness.client.lookup(row, "", harness.signal)
  const result = harness.client.prepare(row, undefined, choice)!.execute()
  const dialog = await screen.findByRole("dialog", { name: "Edit analysis schedule" })
  expect(dialog).toHaveTextContent(choice.revision)
  return { ...harness, result }
}

it("401 edits the selected repository's schedule and validates the thresholds", async () => {
  const { result, fetch } = await openSchedule()
  const min = screen.getByRole("spinbutton", { name: "Minimum jobs" })
  expect(min).toHaveValue(3)
  fireEvent.change(min, { target: { value: "9" } })
  fireEvent.click(screen.getByRole("button", { name: "Save" }))
  expect(await screen.findByRole("alert")).toHaveTextContent(/minimum/i)
  fireEvent.change(min, { target: { value: "4" } })
  fireEvent.click(screen.getByRole("button", { name: "Save" }))
  expect(await result).toMatchObject({ status: "completed" })
  const [url, init] = fetch.mock.calls.find(([, init]) => init?.method === "PATCH")!
  expect(url).toBe("/api/v1/app/repositories/8/insight_schedule_config")
  expect(JSON.parse(String(init?.body))).toMatchObject({
    enabled: true,
    min_jobs_since_last_run: 4,
    max_jobs_since_last_run: 8,
    action_account: scope.account,
    action_revision: "7",
    schedule_revision: "original"
  })
  expect(screen.queryByRole("dialog")).toBeNull()
})

it.each(["cancel", "disable"])("401 discards unsaved changes on %s", async (mode) => {
  const { result, fetch, context } = await openSchedule()
  fireEvent.click(screen.getByRole("checkbox"))
  if (mode === "cancel") fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  else context.update({ ...scope, plugins: [] })
  await result
  expect(screen.queryByRole("dialog")).toBeNull()
  expect(fetch.mock.calls.some(([, init]) => init?.method === "PATCH")).toBe(false)
})

it("401 retains the draft and explains a conflicting schedule update", async () => {
  const { result, fetch } = await openSchedule()
  const min = screen.getByRole("spinbutton", { name: "Minimum jobs" })
  fireEvent.change(min, { target: { value: "4" } })
  fetch.mockResolvedValueOnce(jsonResponse({}, 409))
  fireEvent.click(screen.getByRole("button", { name: "Save" }))
  expect(await screen.findByRole("alert")).toHaveTextContent(/refresh/i)
  expect(min).toHaveValue(4)
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  expect(await result).toMatchObject({ status: "cancelled" })
})
