import { expect, it, onTestFinished, vi } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { ApiError, postJson } from "@app/api/client"
import provider from "./connections"

vi.mock("@app/api/client", async (original) => ({ ...(await original<typeof import("@app/api/client")>()), postJson: vi.fn() }))

const keys = "create edit remove test choose_database choose_table build execute".split(" ")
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
  expect(Object.fromEntries(rows.map((row) => [row.key, row.inventory]))).toEqual(Object.fromEntries(keys.map((key, index) => [key, [593 + index]])))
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

it("tests only the current saved profile, with no search or form input", async () => {
  const { context, search, client } = setup()
  context.publish({ current: { type: "mysql", id: "7", revision: "current" } })
  const stale = client.prepare((await search("Test connection"))[0])!
  vi.mocked(postJson).mockRejectedValueOnce(new ApiError("stale", { status: 409 }))
  expect(await stale.execute()).toMatchObject({ status: "cancelled" })
  const run = client.prepare((await search("Test connection"))[0], { password: "ignored" })!
  vi.mocked(postJson).mockResolvedValueOnce({ success: true })
  expect(await run.execute()).toMatchObject({ status: "completed", message: "Connection succeeded." })
  expect(postJson).toHaveBeenLastCalledWith("/api/v1/app/admin/mysql_connections/7/test", {
    mysql_connection: { engine: "mysql" },
    account: 1,
    revision: "current"
  })
})
