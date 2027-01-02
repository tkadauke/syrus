import { expect, it, onTestFinished, vi } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import provider from "./chat"

it("opens only a mounted canvas while Whiteboard is enabled", async () => {
  const harness = actionHarness(provider)
  onTestFinished(harness.dispose)
  const { client, context, search } = harness
  const target = { type: "chat", id: "8", revision: "2" }
  context.update({ ...scope, plugins: [...scope.plugins, "whiteboard"] })
  context.publish({ current: target })
  const row = async () => (await search()).find((item) => item.inventory.includes(59))
  expect(await row()).toBeUndefined()
  const opened = vi.fn()
  const listener = (event: Event) => {
    const { receive, tab, target } = (event as CustomEvent).detail
    receive(["plugin:whiteboard.canvas"])
    if (tab) opened(target, tab)
  }
  window.addEventListener("syrus:chat-workspace", listener)
  onTestFinished(() => window.removeEventListener("syrus:chat-workspace", listener))
  const action = client.prepare((await row())!)!
  await action.execute()
  expect(opened).toHaveBeenCalledWith(target, "plugin:whiteboard.canvas")
  context.update(scope)
  context.publish({ current: target })
  expect(await row()).toBeUndefined()
})
