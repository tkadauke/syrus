import { expect, it, vi, onTestFinished } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { postJson, deleteJson } from "@app/api/client"
import provider from "./backups"

vi.mock("@app/api/client", async (original) => ({ ...(await original<typeof import("@app/api/client")>()), postJson: vi.fn(), deleteJson: vi.fn() }))

const choice = { type: "backup", id: "b1", revision: "v1", label: "Selected" }
const inventory = [
  [574, "create", "confirmation"],
  [575, "validate", "direct"],
  [576, "pin", "direct"],
  [577, "unpin", "direct"],
  [578, "delete", "protected"],
  [579, "download", "protected"]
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
  vi.mocked(postJson).mockImplementation(async (path) => {
    if (path.endsWith("/discover")) return { rows: inventory.map(([, key]) => ({ key, disabled: null })), failed: false }
    if (path.endsWith("/lookup")) return { rows: [choice], failed: false }
    return { success: true }
  })
  return { ...h, assign }
}

it("exposes the inventory flows and retires them on plugin disablement", async () => {
  const h = setup()

  const rows = await h.search()
  expect(rows).toContainEqual(expect.objectContaining({ group: "Backup", label: "Create backup" }))
  for (const [id, key, flow] of inventory) expect(rows).toContainEqual(expect.objectContaining({ key, inventory: [id], flow }))
  const ready = h.client.prepare(rows.find((row) => row.target === "global")!)!
  h.context.update({ ...scope, plugins: [] })
  expect(await ready.execute(true)).toBeUndefined()
  expect(await h.search()).toEqual([])
})

it.each(["validate", "pin", "unpin"])("uses the chosen version for %s", async (key) => {
  const h = setup()
  const row = (await h.search()).find((item) => item.key === key)!
  const [choice] = await h.client.lookup(row, "", h.signal)
  expect(h.client.prepare(row, undefined, { ...choice })).toBeUndefined()
  expect(await h.client.prepare(row, undefined, choice)!.execute()).toMatchObject({ status: "completed" })
  const api = key === "unpin" ? deleteJson : postJson
  expect(vi.mocked(api).mock.calls.at(-1)?.[0]).toBe(
    "/api/v1/app/admin/local_backups/b1/" + (key === "validate" ? "validate" : "pin") + "?account=1&revision=v1"
  )
})
it("requires confirmation to queue creation", async () => {
  const h = setup()
  const row = (await h.search()).find((item) => item.key === "create")!
  const review = h.client.prepare(row)!
  expect(await review.execute()).toBeUndefined()
  expect(postJson).not.toHaveBeenCalledWith("/api/v1/app/admin/local_backups", expect.anything())
  expect(await review.execute(true)).toMatchObject({ status: "completed" })
  expect(postJson).toHaveBeenCalledWith("/api/v1/app/admin/local_backups", { account: 1 })
})
it.each(["delete", "download"])("hands off %s to the exact backup without mutating", async (key) => {
  const h = setup()
  h.context.publish({ current: choice })
  const row = (await h.search()).find((item) => item.key === key)!
  await h.client.prepare(row)!.execute()
  expect(h.assign).toHaveBeenCalledWith("/admin/local_backups?backup=b1&revision=v1&operation=" + key + "&account=1")
  expect(deleteJson).not.toHaveBeenCalled()
})
