import { expect, it, onTestFinished, vi } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { postJson } from "@app/api/client"
import provider from "./vault"

vi.mock("@app/api/client", async (original) => ({ ...(await original<typeof import("@app/api/client")>()), postJson: vi.fn() }))

const keys = "probe inspect confirm create edit rotate revoke".split(" ")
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
  expect(Object.fromEntries(rows.map((row) => [row.key, row.inventory]))).toEqual(Object.fromEntries(keys.map((key, index) => [key, [607 + index]])))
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

it("binds confirmation to the current enrollment and discards a stale candidate", async () => {
  const { client, context, search } = setup()
  expect((await search("Confirm host key"))[0].disabled).toBeTruthy()
  const close = context.publish({ focus: { type: "ssh_enrollment", id: "form", revision: "candidate" } })
  const row = (await search("Confirm host key"))[0]
  const review = client.prepare(row)!
  close()
  expect(await review.execute()).toBeUndefined()
})
