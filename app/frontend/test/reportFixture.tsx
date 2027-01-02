import { useLayoutEffect, type ReactNode } from "react"
import { ActionScope, useActionContext } from "../actions/ActionScope"
import { ActionClient } from "../actions/client"
import { scope } from "../actions/testing"
import "../builtInPluginContributions"
import { expect, onTestFinished } from "vitest"

// Exercise the same lazy modules and owner publications as a signed-in shell.
export function reportFixture(plugin: string) {
  let client: ActionClient
  const stop = new AbortController()
  onTestFinished(() => {
    stop.abort()
    client?.dispose()
  })
  function Capture() {
    const context = useActionContext()!
    useLayoutEffect(() => {
      client = new ActionClient(context)
      return () => client.dispose()
    }, [context])
    return null
  }
  function Scope({ children, enabled = true }: { children: ReactNode; enabled?: boolean }) {
    return (
      <ActionScope
        bootstrap={{ current_user: { id: scope.account, admin: false, role: "user", locale: "en" }, app: { enabled_plugins: enabled ? [plugin] : [] } }}
      >
        <Capture />
        {children}
      </ActionScope>
    )
  }
  async function search() {
    return (await client.search("", stop.signal)).filter((row) => row.id.startsWith(plugin + ".report."))
  }
  async function inventory(ids: number[]) {
    expect((await search()).flatMap((row) => row.inventory).sort()).toEqual([...ids].sort())
  }
  async function prepare(id: number, query?: string) {
    const row = (await search()).find((row) => row.inventory.includes(id))!
    const choice = query === undefined ? undefined : (await client.lookup(row, query, stop.signal))[0]
    return client.prepare(row, undefined, choice)
  }
  return { Scope, inventory, search, prepare }
}
