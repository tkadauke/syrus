import { expect, it, vi, onTestFinished } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { postJson } from "@app/api/client"
import provider from "./cache"

vi.mock("@app/api/client", async (original) => ({ ...(await original<typeof import("@app/api/client")>()), postJson: vi.fn() }))

const choice = { type: "cache_clear", id: "7", revision: "v1", label: "Selected" }
const inventory = [
  [580, "request", "form"],
  [581, "confirm", "protected"],
  [582, "cancel", "confirmation"],
  [583, "settings", "form"]
] as const

function setup() {
  const h = actionHarness(provider)
  const assign = vi.fn()
  vi.stubGlobal("window", Object.create(window, { location: { value: { assign } } }))
  onTestFinished(() => {
    h.dispose()
    vi.unstubAllGlobals()
    vi.clearAllMocks()
  })
  vi.mocked(postJson).mockImplementation(async (path, body) => {
    if (path.endsWith("/discover")) return { rows: inventory.map(([, key]) => ({ key, disabled: null })), failed: false }
    if (path.endsWith("/lookup"))
      return { rows: [(body as { command: string }).command === "settings" ? { ...choice, type: "cache_repository" } : choice], failed: false }
    return { success: true }
  })
  return { ...h, assign }
}

it("exposes the inventory flows and retires them on plugin disablement", async () => {
  const h = setup()

  const rows = await h.search()
  expect(rows).toContainEqual(expect.objectContaining({ group: "Cache", label: "Request cache clear" }))
  for (const [id, key, flow] of inventory) expect(rows).toContainEqual(expect.objectContaining({ key, inventory: [id], flow }))
  const ready = h.client.prepare(rows.find((row) => row.target === "global")!)!
  h.context.update({ ...scope, plugins: [] })
  expect(await ready.execute(true)).toBeUndefined()
  expect(await h.search()).toEqual([])
})

it("requires confirmation and rejects a replaced pending request", async () => {
  const h = setup()
  h.context.publish({ current: choice })
  const review = h.client.prepare((await h.search()).find((item) => item.key === "cancel")!)!
  expect(await review.execute()).toBeUndefined()
  h.context.publish({ current: { ...choice, id: "8" } })
  expect(await review.execute(true)).toBeUndefined()
  expect(postJson).not.toHaveBeenCalledWith(expect.stringContaining("/cancel"), expect.anything())
  await h.client.prepare((await h.search()).find((item) => item.key === "cancel")!)!.execute(true)
  expect(postJson).toHaveBeenCalledWith("/api/v1/app/admin/build_cache/clear_requests/8/cancel", { account: 1, revision: "v1" })
})
it.each(["request", "confirm", "settings"])("opens the scoped %s workflow", async (key) => {
  const h = setup()
  const row = (await h.search()).find((item) => item.key === key)!
  const [target] = await h.client.lookup(row, "", h.signal)
  await h.client.prepare(row, undefined, target)!.execute()
  expect(h.assign).toHaveBeenCalledWith("/admin/build_cache?operation=" + key + "&account=1" + (key === "request" ? "" : "&target=7&revision=v1"))
})
