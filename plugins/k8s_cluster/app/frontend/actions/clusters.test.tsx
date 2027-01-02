import { expect, it, vi, onTestFinished } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { postJson } from "@app/api/client"
import provider from "./clusters"

vi.mock("@app/api/client", async (original) => ({ ...(await original<typeof import("@app/api/client")>()), postJson: vi.fn() }))

const choice = { type: "cluster", id: "7", revision: "v1", label: "Selected" }
const inventory = [
  [584, "add", "protected"],
  [585, "edit", "protected"],
  [586, "remove", "protected"],
  [587, "test", "direct"],
  [588, "namespace", "picker"],
  [589, "pods", "picker"],
  [590, "logs", "picker"],
  [591, "events", "picker"],
  [592, "copy", "direct"]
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
  h.context.publish({ current: choice, focus: { type: "cluster_resource", id: "api", revision: "7/pod/qa" } })
  const rows = await h.search()
  expect(rows).toContainEqual(expect.objectContaining({ group: "Cluster", label: "Add cluster" }))
  for (const [id, key, flow] of inventory) expect(rows).toContainEqual(expect.objectContaining({ key, inventory: [id], flow }))
  const ready = h.client.prepare(rows.find((row) => row.target === "global")!)!
  h.context.update({ ...scope, plugins: [] })
  expect(await ready.execute(true)).toBeUndefined()
  expect(await h.search()).toEqual([])
})

it.each(["add", "edit", "remove", "namespace", "pods", "events", "logs"])("opens %s without losing the current namespace", async (key) => {
  const h = setup()
  h.context.publish({ current: choice, focus: { type: "cluster_resource", id: "worker", revision: "7/pod/qa" } })
  const row = (await h.search()).find((item) => item.key === key)!
  const input = { namespace: key === "namespace" ? "prod" : "qa", pod: "worker", filter: "api" }
  await h.client.prepare(row, input)!.execute()
  const url = new URL(h.assign.mock.calls[0][0], "https://example.org")
  expect(url.searchParams.get("operation")).toBe(key)
  if (key !== "add") expect(url.searchParams.get("target")).toBe("7")
  if (row.flow === "picker") expect(url.searchParams.get("namespace")).toBe(input.namespace)
  if (key === "pods" || key === "events") expect(url.searchParams.get("filter")).toBe("api")
  if (key === "logs") expect(url.searchParams.get("pod")).toBe("worker")
})
it.each(["namespace", "pods", "events", "logs"])("cancels %s without a choice", async (key) => {
  const h = setup()
  h.context.publish({ current: choice })
  const row = (await h.search()).find((item) => item.key === key)!
  expect(await h.client.prepare(row)!.execute()).toMatchObject({ status: "cancelled" })
  expect(h.assign).not.toHaveBeenCalled()
})

it.each(["events", "pods"])("carries a namespace and filter for explicit %s targets", async (key) => {
  const h = setup()
  const row = (await h.search()).find((item) => item.key === key)!
  const [target] = await h.client.lookup(row, "", h.signal)
  await h.client.prepare(row, { namespace: "east", filter: "worker" }, target)!.execute()
  const url = new URL(h.assign.mock.calls[0][0], "https://example.org")
  expect(Object.fromEntries(url.searchParams)).toMatchObject({ target: "7", revision: "v1", namespace: "east", filter: "worker" })
})

it("does not substitute a same-named pod from a different namespace", async () => {
  const h = setup()
  h.context.publish({ current: choice, focus: { type: "cluster_resource", id: "worker", revision: "7/pod/qa" } })
  const row = (await h.search()).find((item) => item.key === "logs")!
  expect(await h.client.prepare(row, { namespace: "prod", pod: "worker" })!.execute()).toMatchObject({ status: "cancelled" })
  expect(h.assign).not.toHaveBeenCalled()
})

it("tests an explicit cluster and withholds copy without a focused resource", async () => {
  const h = setup()
  const rows = await h.search()
  expect(rows.some((item) => item.key === "copy")).toBe(false)
  const row = rows.find((item) => item.key === "test")!
  const [target] = await h.client.lookup(row, "", h.signal)
  expect(await h.client.prepare(row, undefined, target)!.execute()).toMatchObject({ status: "completed" })
  expect(postJson).toHaveBeenCalledWith("/api/v1/app/admin/kubernetes_clusters/7/test", { account: 1, revision: "v1" })
})
it("copies only the name and invalidates a prepared copy when the drawer changes", async () => {
  const h = setup()
  const writeText = vi.fn()
  vi.stubGlobal("navigator", { clipboard: { writeText } })
  const focus = { type: "cluster_resource", id: "api", revision: "7/pod/qa" }
  h.context.publish({ current: choice, focus })
  const prepare = async () => h.client.prepare((await h.search()).find((item) => item.key === "copy")!)!
  const stale = await prepare()
  h.context.publish({ focus: { ...focus, id: "web" } })
  await stale.execute()
  expect(writeText).not.toHaveBeenCalled()
  await (await prepare()).execute()
  expect(writeText).toHaveBeenCalledWith("web")
})
