import { fireEvent, render, screen } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { expect, it, onTestFinished, vi } from "vitest"
import { ActionScope, useActionContext } from "../actions/ActionScope"
import { registerActions } from "../actions/providers"
import { actionHarness, scope } from "../actions/testing"
import { reportActions } from "./reportActions"

it("rejects a copied report identity from another account and a preparation after unmount", async () => {
  const { Panel, provider } = reportActions("action_library", "loans")
  const harness = actionHarness(provider)
  onTestFinished(harness.dispose)
  const run = vi.fn()
  let read: () => ReturnType<typeof harness.context.snapshot>
  function Probe() {
    const store = useActionContext()!
    read = () => store.snapshot()
    return null
  }
  const { unmount } = render(
    <MemoryRouter>
      <ActionScope bootstrap={{ current_user: { id: scope.account, role: "user", admin: false, locale: "en" }, app: { enabled_plugins: [...scope.plugins] } }}>
        <Probe />
        <Panel
          id="1"
          revision="v1"
          title="Reports"
          error="Unavailable"
          items={[{ key: "inspect", group: "Books", inventory: 1, label: "Inspect", flow: "direct", run }]}
        />
      </ActionScope>
    </MemoryRouter>
  )
  const focus = read!().focus
  harness.context.update({ ...scope, account: 2 })
  harness.context.publish({ focus })
  expect(await harness.search()).toEqual([])
  harness.context.update(scope)
  harness.context.publish({ focus })
  const [row] = await harness.search()
  const pending = harness.client.prepare(row)!
  unmount()
  expect(await pending.execute()).toBeUndefined()
  expect(run).not.toHaveBeenCalled()
})

it("wraps through a long picker and returns to the filtered search before dismissing", async () => {
  const { Panel, provider } = reportActions("action_library", "loans")
  const harness = actionHarness(provider)
  onTestFinished(harness.dispose)
  const run = vi.fn()
  const unrelated = vi.fn(() => [])
  onTestFinished(registerActions("action_library", "other", { default: { source: "browser", commands: unrelated } })!)
  const options = Array.from({ length: 35 }, (_, i) => ({ id: String(i), label: "Loan " + i, run }))
  render(
    <MemoryRouter>
      <ActionScope bootstrap={{ current_user: { id: scope.account, role: "user", admin: false, locale: "en" }, app: { enabled_plugins: [...scope.plugins] } }}>
        <Panel
          id="1"
          revision="v1"
          title="Reports"
          error="Unavailable"
          items={[
            { key: "inspect", group: "Books", inventory: 1, label: "Inspect", flow: "direct", run },
            { key: "summary", group: "Books", inventory: 3, label: "Export summary", flow: "direct", run },
            { key: "export", group: "Books", inventory: 2, label: "Export loans", flow: "picker", options }
          ]}
        />
      </ActionScope>
    </MemoryRouter>
  )
  fireEvent.click(screen.getByRole("button", { name: /Reports/ }))
  const search = await screen.findByRole("searchbox")
  expect(unrelated).not.toHaveBeenCalled()
  fireEvent.change(search, { target: { value: "export" } })
  fireEvent.keyDown(search, { key: "ArrowDown" })
  fireEvent.keyDown(search, { key: "Enter" })
  const picker = await screen.findByRole("searchbox", { name: "Export loans" })
  const last = await screen.findByRole("button", { name: "Loan 34" })
  fireEvent.keyDown(picker, { key: "ArrowUp" })
  expect(picker).toHaveAttribute("aria-activedescendant", last.id)
  expect(picker).toHaveFocus()
  fireEvent.keyDown(picker, { key: "Escape" })
  const restored = screen.getByRole("searchbox")
  expect(restored).toHaveFocus()
  expect(restored).toHaveValue("export")
  expect(restored).toHaveAttribute("aria-activedescendant", screen.getByRole("button", { name: /Export loans/ }).id)
  expect(screen.queryByRole("button", { name: /Inspect/ })).toBeNull()
  fireEvent.keyDown(restored, { key: "Escape" })
  expect(screen.queryByRole("dialog")).toBeNull()
  expect(run).not.toHaveBeenCalled()
})
