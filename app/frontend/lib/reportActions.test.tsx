import { render } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { expect, it, onTestFinished, vi } from "vitest"
import { ActionScope, useActionContext } from "../actions/ActionScope"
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
