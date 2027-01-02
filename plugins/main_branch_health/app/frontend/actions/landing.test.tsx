import { expect, it, vi, onTestFinished } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { postJson } from "@app/api/client"
import provider from "./landing"

vi.mock("@app/api/client", async (original) => ({ ...(await original<typeof import("@app/api/client")>()), postJson: vi.fn() }))

it("binds repository resume to a live health plugin and renewed pause check", async () => {
  const { client, context, search, dispose } = actionHarness(provider)
  onTestFinished(dispose)
  vi.mocked(postJson).mockImplementation(async (path, body) => ({
    rows: path.endsWith("/discover") && (body as { provider: string }).provider === "action_library.loans" ? [{ key: "resume" }] : []
  }))
  context.update({ ...scope, plugins: [...scope.plugins, "main_branch_health"] })
  context.publish({ current: { type: "repository", id: "7", revision: "r1|0" } })
  const [row] = await search()
  expect(row.inventory).toEqual([243])
  const prepared = client.prepare(row)!
  expect(prepared.confirmation).toBe(true)
  expect(await prepared.execute(true)).toMatchObject({ status: "cancelled" })
  context.update(scope)
  expect(await search()).toEqual([])
})
