import { expect, it, onTestFinished, vi } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import provider from "./chat"

it("offers only live preview targets and retires the picker when Mockups is disabled", async () => {
  const harness = actionHarness(provider)
  onTestFinished(harness.dispose)
  const { client, context, search, signal } = harness
  const active = { ...scope, plugins: [...scope.plugins, "mockups"] }
  context.update(active)
  context.publish({ current: { type: "chat", id: "8", revision: "2" } })
  const opened = vi.fn()
  const listener = (event: Event) => {
    const { receive, tab } = (event as CustomEvent).detail
    receive(["preview:5", "preview:7"], { "preview:5": "Overview", "preview:7": "Detail" })
    if (tab) opened(tab)
  }
  window.addEventListener("syrus:chat-workspace", listener)
  onTestFinished(() => window.removeEventListener("syrus:chat-workspace", listener))
  const row = (await search()).find((item) => item.inventory.includes(60))!
  const [choice] = await client.lookup(row, "Detail", signal)
  expect(choice).toMatchObject({ label: "Detail", id: "preview:7" })
  await client.prepare(row, undefined, choice)!.execute()
  expect(opened).toHaveBeenCalledWith("preview:7")
  opened.mockClear()
  const next = (await search()).find((item) => item.inventory.includes(60))!
  const [second] = await client.lookup(next, "Overview", signal)
  const pending = client.prepare(next, undefined, second)!
  context.update(scope)
  expect(await pending.execute()).toBeUndefined()
  expect(opened).not.toHaveBeenCalled()
  context.publish({ current: { type: "chat", id: "8", revision: "2" } })
  expect((await search()).some((item) => item.inventory.includes(60))).toBe(false)
})
