import { expect, it, vi, onTestFinished } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { jsonResponse } from "@app/testSupport"
import provider from "./memories"

const keys = ["new", "edit", "delete", "publish", "unpublish", "preview", "backup", "search"]
function setup() {
  const harness = actionHarness(provider)
  onTestFinished(harness.dispose)
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (path) => {
    if (String(path).endsWith("/discover")) return jsonResponse({ rows: keys.map((key) => ({ key, disabled: null })), failed: false })
    if (String(path).endsWith("/lookup")) return jsonResponse({ rows: [{ id: "8", type: "memory", revision: "7", label: "Target" }], failed: false })
    return jsonResponse({ message: "Saved", started: true, status: "created" })
  })
  return { ...harness, fetch }
}

it("exposes the owned inventory through the shared client and retires choices on disablement", async () => {
  const { search, client, signal, context } = setup()
  const rows = await search()
  expect(rows.flatMap((row) => row.inventory)).toEqual([389, 390, 391, 392, 393, 394, 395, 707])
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
  const row = (await search()).find((row) => row.key === "publish")!
  const [choice] = await client.lookup(row, "", signal)
  const prepared = client.prepare(row, undefined, choice)!
  if (prepared.confirmation) expect(await prepared.execute()).toBeUndefined()
  fetch.mockResolvedValueOnce(jsonResponse({ rows: [], failed: false }))
  expect(await prepared.execute(true)).toMatchObject({ status: "cancelled" })
  expect(fetch.mock.calls.every(([path]) => String(path).includes("/actions/"))).toBe(true)
})

it.each([
  [391, "DELETE", "/api/v1/app/memories/8"],
  [392, "POST", "/api/v1/app/memories/8/publish"],
  [393, "DELETE", "/api/v1/app/memories/8/publish"]
] as const)("executes %i on the chosen target", async (id, method, path) => {
  const { search, client, signal, fetch } = setup()
  const row = (await search()).find((row) => row.inventory.includes(id))!
  const [choice] = await client.lookup(row, "", signal)
  const prepared = client.prepare(row, undefined, choice)!
  if (prepared.confirmation) expect(await prepared.execute()).toBeUndefined()
  expect(await prepared.execute(true)).toMatchObject({ status: "completed", message: "Saved", invalidate: ["memories"] })
  const [url, init] = fetch.mock.calls.at(-1)!
  const request = new URL(String(url), window.location.origin)
  expect(request.pathname).toBe(path)
  expect(request.searchParams.get("action_account")).toBe(String(scope.account))
  expect(request.searchParams.get("action_revision")).toBe(choice.revision)
  expect(init?.method).toBe(method)
})

it.each([
  [389, "/memories?compose=new"],
  [390, "/memories?compose=8&revision=7"],
  [394, "/memories?tab=backup#backup-file"],
  [395, "/api/v1/app/memories/backup"],
  [707, "/memories?search=review+%26+test"]
] as const)("opens the intended owner workflow for %i", async (id, path) => {
  const assign = vi.fn()
  vi.stubGlobal("location", { ...window.location, assign })
  onTestFinished(() => {
    vi.unstubAllGlobals()
  })
  const { search, client, signal } = setup()
  const row = (await search()).find((row) => row.inventory.includes(id))!
  const [choice] = await client.lookup(row, "", signal)
  const prepared = client.prepare(row, id === 707 ? "review & test" : undefined, choice)!
  if (prepared.confirmation) expect(await prepared.execute()).toBeUndefined()
  expect(await prepared.execute(true)).toMatchObject({ status: "handoff" })
  expect(assign).toHaveBeenCalledWith(path)
})

it("uses the current memory and cancels if the provider disappears during confirmation", async () => {
  const { context, client, search, fetch } = setup()
  context.publish({ current: { type: "memory", id: "9", revision: "8" } })
  const row = (await search()).find((row) => row.inventory.includes(391))!
  expect(row.target).toBe("current")
  const review = client.prepare(row)!
  expect(review.targets).toEqual([{ type: "memory", id: "9", revision: "8" }])
  fetch.mockResolvedValueOnce(new Response(null, { status: 409 }))
  expect(await review.execute(true)).toMatchObject({ status: "cancelled" })
  expect(fetch.mock.calls.some(([, init]) => init?.method === "DELETE")).toBe(false)
})
