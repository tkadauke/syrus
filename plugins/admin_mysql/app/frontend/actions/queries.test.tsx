import { expect, it, onTestFinished, vi } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { postJson } from "@app/api/client"
import provider from "./queries"

vi.mock("@app/api/client", async (original) => ({ ...(await original<typeof import("@app/api/client")>()), postJson: vi.fn() }))

const keys = ["terminate"]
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
  expect(Object.fromEntries(rows.map((row) => [row.key, row.inventory]))).toEqual(Object.fromEntries(keys.map((key, index) => [key, [601 + index]])))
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
