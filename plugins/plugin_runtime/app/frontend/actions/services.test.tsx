import { expect, it, onTestFinished, vi } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { postJson } from "@app/api/client"
import provider from "./services"

vi.mock("@app/api/client", async (original) => ({ ...(await original<typeof import("@app/api/client")>()), postJson: vi.fn() }))

const keys = "start stop restart logs remove".split(" ")
function setup() {
  const harness = actionHarness(provider)
  onTestFinished(harness.dispose)
  vi.mocked(postJson)
    .mockReset()
    .mockResolvedValue({ rows: keys.map((key) => ({ key })), failed: false })
  return harness
}

it("maps the owner inventory to server-approved commands and retires rows on disable", async () => {
  const { client, search, context } = setup()
  const rows = await search()
  expect(Object.fromEntries(rows.map((row) => [row.key, row.inventory]))).toEqual(Object.fromEntries(keys.map((key, index) => [key, [602 + index]])))
  expect(rows.every((row) => row.label && row.group && !row.label.includes("."))).toBe(true)
  context.update({ ...scope, plugins: [] })
  expect(client.prepare(rows[0])).toBeUndefined()
  expect(await search()).toEqual([])
})

it("withdraws commands after server denial", async () => {
  const { search } = setup()
  vi.mocked(postJson).mockResolvedValue({ rows: [], failed: false })
  expect(await search()).toEqual([])
})

it.each(["start", "stop", "restart"])("requires confirmation and submits the selected service revision for %s", async (key) => {
  const { client, search, signal } = setup()
  const row = (await search()).find((item) => item.key === key)!
  const target = { type: "service", id: "worker", revision: "original", label: "Worker" }
  vi.mocked(postJson).mockResolvedValueOnce({ rows: [target], failed: false })
  const [choice] = await client.lookup(row, "worker", signal)
  const prepared = client.prepare(row, undefined, choice)!
  expect(await prepared.execute()).toBeUndefined()
  expect(await prepared.execute(true)).toMatchObject({ status: "completed" })
  expect(postJson).toHaveBeenLastCalledWith(`/api/v1/app/admin/plugin_services/worker/${key}`, { account: 1, revision: "original" })
})
