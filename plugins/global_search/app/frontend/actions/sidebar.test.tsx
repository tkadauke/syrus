import "@app/builtInPluginContributions"
import { actionHarness, scope } from "@app/actions/testing"
import { expect, it, onTestFinished } from "vitest"

it("offers sidebar focus only with a mounted search surface and retires it immediately on disable", async () => {
  const harness = actionHarness({ source: "browser", commands: () => [] })
  const input = document.createElement("input")
  const focus = (event: Event) => {
    event.preventDefault()
    input.focus()
  }
  window.addEventListener("syrus:focus-sidebar-search", focus)
  document.body.append(input)
  onTestFinished(() => {
    window.removeEventListener("syrus:focus-sidebar-search", focus)
    input.remove()
    harness.dispose()
  })
  const find = async () => (await harness.search("Focus sidebar search")).find((row) => row.inventory.includes(8))
  harness.context.update({ ...scope, plugins: ["global_search"] })
  expect(await find()).toBeUndefined()
  input.dataset.sidebarSearchAvailable = "true"
  const row = (await find())!
  expect(row.label).toBe("Focus sidebar search")
  await harness.client.prepare(row)!.execute()
  expect(input).toHaveFocus()
  input.blur()
  const task = harness.client.prepare((await find())!)!
  harness.context.update({ ...scope, plugins: [] })
  expect(await task.execute()).toBeUndefined()
  expect(await find()).toBeUndefined()
  expect(input).not.toHaveFocus()
})
