import { expect, it, vi, onTestFinished } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { jsonResponse } from "@app/testSupport"
import provider from "./health"

const keys = ["graders", "repair", "ci"]
function setup() {
  const harness = actionHarness(provider)
  onTestFinished(harness.dispose)
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (path) => {
    if (String(path).endsWith("/discover")) return jsonResponse({ rows: keys.map((key) => ({ key, disabled: null })), failed: false })
    if (String(path).endsWith("/lookup")) return jsonResponse({ rows: [{ id: "8", type: "health", revision: "7", label: "Target" }], failed: false })
    return jsonResponse({ message: "Saved", started: true, status: "created" })
  })
  return { ...harness, fetch }
}

it("exposes the owned inventory through the shared client and retires choices on disablement", async () => {
  const { search, client, signal, context } = setup()
  const rows = await search()
  expect(rows.flatMap((row) => row.inventory)).toEqual([412, 413, 414])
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
  const row = (await search()).find((row) => row.key === "graders")!
  const [choice] = await client.lookup(row, "", signal)
  const prepared = client.prepare(row, undefined, choice)!
  if (prepared.confirmation) expect(await prepared.execute()).toBeUndefined()
  fetch.mockResolvedValueOnce(jsonResponse({ rows: [], failed: false }))
  expect(await prepared.execute(true)).toMatchObject({ status: "cancelled" })
  expect(fetch.mock.calls.every(([path]) => String(path).includes("/actions/"))).toBe(true)
})

it.each([
  [412, "POST", "/api/v1/app/repositories/8/run_main_branch_graders"],
  [414, "POST", "/api/v1/app/repositories/8/check_ci_now"]
] as const)("executes %i on the chosen target", async (id, method, path) => {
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

it.each([[413, "/repositories/8/plugin/health"]] as const)("opens the intended owner workflow for %i", async (id, path) => {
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
