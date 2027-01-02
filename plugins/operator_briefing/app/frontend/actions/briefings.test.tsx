import { expect, it, vi, onTestFinished } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { jsonResponse } from "@app/testSupport"
import provider from "./briefings"

const keys = ["regenerate", "dive", "discuss", "feedback", "sources", "confirm", "subscription"]
function setup() {
  const harness = actionHarness(provider)
  onTestFinished(harness.dispose)
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (path, init) => {
    const command = init?.body && JSON.parse(String(init.body)).command
    if (String(path).endsWith("/discover")) return jsonResponse({ rows: keys.map((key) => ({ key, disabled: null })), failed: false })
    if (String(path).endsWith("/lookup"))
      return jsonResponse({
        rows: [
          {
            id: "8",
            type: command === "confirm" ? "briefing_source" : command === "regenerate" ? "briefing_repository" : "briefing",
            revision: "7",
            label: "Target"
          }
        ],
        failed: false
      })
    return jsonResponse({ message: "Saved", started: true, status: "created" })
  })
  return { ...harness, fetch }
}

it("exposes the owned inventory through the shared client and retires choices on disablement", async () => {
  const { search, client, signal, context } = setup()
  const rows = await search()
  expect(rows.flatMap((row) => row.inventory)).toEqual([402, 403, 404, 405, 406, 407, 408])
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
  const row = (await search()).find((row) => row.key === "regenerate")!
  const [choice] = await client.lookup(row, "", signal)
  const prepared = client.prepare(row, undefined, choice)!
  if (prepared.confirmation) expect(await prepared.execute()).toBeUndefined()
  fetch.mockResolvedValueOnce(jsonResponse({ rows: [], failed: false }))
  expect(await prepared.execute(true)).toMatchObject({ status: "cancelled" })
  expect(fetch.mock.calls.every(([path]) => String(path).includes("/actions/"))).toBe(true)
})

it.each([
  [402, "POST", "/api/v1/app/briefing/repositories/8/regenerate"],
  [407, "POST", "/api/v1/app/briefing/source_preferences/8/confirm"]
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

it.each([
  [403, "/briefing?reading=8&revision=7&account=1&action=dive#dive"],
  [404, "/briefing?reading=8&revision=7&account=1&action=discuss#discuss"],
  [405, "/briefing?reading=8&revision=7&account=1&action=feedback#feedback"],
  [406, "/briefing#sources"],
  [408, "/briefing?settings=subscription"]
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
