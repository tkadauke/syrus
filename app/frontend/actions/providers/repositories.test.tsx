import { vi, expect, it, onTestFinished } from "vitest"
import { actionHarness, scope } from "../testing"
import { postJson } from "../../api/client"
import provider from "./repositories"

vi.mock("../../api/client", async (original) => ({ ...(await original<typeof import("../../api/client")>()), postJson: vi.fn() }))
const repo = { type: "repository", id: "9", revision: "r1|0", label: "acme/widgets" }
function setup(key: string) {
  const harness = actionHarness({ source: "browser", commands: () => [] })
  onTestFinished(harness.dispose)
  vi.mocked(postJson)
    .mockReset()
    .mockImplementation(async (path, body) => {
      if (path.endsWith("/discover")) return { rows: [{ key }] }
      if (path.endsWith("/lookup")) return { rows: [repo] }
      return { message: "ok", body }
    })
  return harness
}

it("maps every core repository, access and queue command to its inventory number", () => {
  const ids = provider.commands({ ...scope, selection: [] }).flatMap((c) => c.inventory)
  expect(ids.sort()).toEqual(Array.from({ length: 35 }, (_, i) => 236 + i).filter((id) => ![238, 241, 243, 247].includes(id)))
})

it("requires approval, rechecks the chosen repository, then archives that exact revision", async () => {
  const { search, client, signal } = setup("archive")
  const [row] = await search()
  const [choice] = await client.lookup(row, "widgets", signal)
  const prepared = client.prepare(row, null, choice)!
  expect(await prepared.execute()).toBeUndefined()
  expect(postJson).not.toHaveBeenCalledWith(expect.stringMatching(/archive$/), expect.anything(), expect.anything())
  expect(await prepared.execute(true)).toMatchObject({ status: "completed" })
  expect(postJson).toHaveBeenCalledWith("/api/v1/app/repositories/9/archive", { account: 1, action_revision: "r1|0" }, expect.anything())
})

it("refuses a replacement current target without offering a different repository", async () => {
  const { search, client, context } = setup("archive")
  context.publish({ current: { ...repo, revision: "old" } })
  const [row] = await search()
  expect(row.target).toBe("current")
  expect(await client.prepare(row)?.execute(true)).toMatchObject({ status: "cancelled" })
  expect(postJson).not.toHaveBeenCalledWith(expect.stringMatching(/archive$/), expect.anything(), expect.anything())
})

it("copies the verified current repository link", async () => {
  const { search, client, context } = setup("copyLink")
  context.publish({ current: repo })
  const writeText = vi.fn()
  Object.defineProperty(navigator, "clipboard", { configurable: true, value: { writeText } })
  onTestFinished(() => {
    Reflect.deleteProperty(navigator, "clipboard")
  })
  expect(await client.prepare((await search())[0])?.execute()).toMatchObject({ status: "completed" })
  expect(writeText).toHaveBeenCalledWith(location.origin + "/repositories/9")
})

it.each([
  ["pauseQueue", false],
  ["resumeQueue", true]
] as const)("binds %s to the actor and expected queue state", async (key, expected_paused) => {
  const { client, search } = setup(key)
  const prepared = client.prepare((await search())[0])!
  expect(prepared.confirmation).toBe(true)
  expect(await prepared.execute(true)).toMatchObject({ status: "completed" })
  expect(postJson).toHaveBeenCalledWith("/api/v1/app/dashboard/landing_pause", { account: scope.account, confirmed: true, expected_paused }, expect.anything())
})
