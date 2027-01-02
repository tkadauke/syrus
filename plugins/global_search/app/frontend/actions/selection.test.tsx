import { act, fireEvent, render, screen } from "@testing-library/react"
import { MemoryRouter, useLocation } from "react-router-dom"
import { it, expect, vi, onTestFinished } from "vitest"
import "@app/builtInPluginContributions"
import * as actions from "@app/actions/ActionScope"
import { actionHarness, scope } from "@app/actions/testing"
import { useSelectedTextActions } from "@app/actions/selectedText"

vi.mock("@app/api/client", async (original) => ({ ...(await original<typeof import("@app/api/client")>()), postJson: async () => ({ rows: [] }) }))

function Source() {
  useSelectedTextActions()
  const location = useLocation()
  return (
    <>
      <p>hello world</p>
      <output>
        {location.pathname}
        {location.search}
        {location.state?.selectedMarkdown}
      </output>
    </>
  )
}

it("withdraws the selection handoff when disabled and routes the exact selection when enabled", async () => {
  const harness = actionHarness({ source: "browser", commands: () => [] })
  onTestFinished(harness.dispose)
  const store = vi.spyOn(actions, "useActionContext").mockReturnValue(harness.context)
  onTestFinished(() => store.mockRestore())
  render(
    <MemoryRouter>
      <Source />
    </MemoryRouter>
  )
  const select = () => {
    const range = document.createRange()
    range.selectNodeContents(screen.getByText("hello world"))
    window.getSelection()!.removeAllRanges()
    window.getSelection()!.addRange(range)
    fireEvent(document, new Event("selectionchange"))
  }
  const find = async () => (await harness.search()).find((row) => row.inventory.includes(723))
  select()
  expect(await find()).toBeUndefined()
  const enabled = { ...scope, plugins: ["global_search"] }
  harness.context.update(enabled)
  select()
  const prepared = harness.client.prepare((await find())!)!
  harness.context.update(scope)
  expect(await prepared.execute()).toBeUndefined()
  expect(await find()).toBeUndefined()
  harness.context.update(enabled)
  select()
  const next = harness.client.prepare((await find())!)!
  await act(async () => {
    await next.execute()
  })
  expect(screen.getByRole("status").textContent).toBe("/search?query=hello+world")
})
