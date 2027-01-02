import { useLayoutEffect, useRef } from "react"
import { useActionContext } from "./ActionScope"
import type { ActionContext } from "./context"
import type { Context, Target } from "./types"

export type Handler = (account: number) => void | Promise<unknown>
export type Binding = {
  key: string
  target?: Target
  run: Handler
  blocked?: string
  // A request may be picked from another page of the same user's inbox.
  openRequest?: (target: Target, account: number, signal: AbortSignal) => Promise<boolean>
}
type Owner = { store: ActionContext; bindings: Binding[] }
const owners = new Set<Owner>()

// Keep form state and credentials inside the mounted owner. Only identities
// and availability changes retire a prepared action.
export function useAccessActions(bindings: Binding[], version?: unknown) {
  const store = useActionContext()
  const ref = useRef<Owner | null>(null)
  const signature = JSON.stringify([version, bindings.map(({ key, target, blocked }) => [key, target, blocked])])
  useLayoutEffect(() => {
    if (!store) return
    const owner = { store, bindings: [] as Binding[] }
    ref.current = owner
    owners.add(owner)
    return () => {
      owners.delete(owner)
      ref.current = null
    }
  }, [store])
  useLayoutEffect(() => {
    if (ref.current) ref.current.bindings = bindings
  })
  useLayoutEffect(() => store?.publish({}), [store, signature])
}

export function mounted() {
  return owners.size > 0
}

export function bindingsFor(context: Context) {
  const signature = JSON.stringify(context)
  const stores = [...new Set([...owners].map(({ store }) => store))].filter((store) => JSON.stringify(store.snapshot()) === signature)
  if (stores.length !== 1) return []
  return [...owners].filter(({ store }) => store === stores[0]).flatMap(({ bindings }) => bindings)
}

export function actionQuery(account: number, revision: string) {
  return "?" + new URLSearchParams({ action_account: String(account), action_revision: revision })
}

export function identity(type: string, row: { id: number | string; action_revision?: string }): Target {
  return { type, id: String(row.id), revision: row.action_revision ?? "" }
}

export function focusControl(element: HTMLElement | null) {
  if (!element) throw new Error("Missing action control")
  element.scrollIntoView?.({ block: "center" })
  element.focus()
}
