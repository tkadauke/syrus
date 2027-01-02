import { createContext, useContext, useLayoutEffect, useMemo, type ReactNode } from "react"
import { useLocation } from "react-router-dom"
import type { BootstrapPayload } from "../api/bootstrap"
import { ActionContext } from "./context"
import type { Published } from "./types"

const Store = createContext<ActionContext | null>(null)

type Session = {
  current_user: Pick<NonNullable<BootstrapPayload["current_user"]>, "id" | "role" | "admin" | "locale"> | null
  app: Pick<BootstrapPayload["app"], "enabled_plugins">
}

export function ActionScope({ bootstrap, children }: { bootstrap?: Session; children: ReactNode }) {
  const location = useLocation()
  const user = bootstrap?.current_user
  const account = user?.id ?? 0
  const plugins = bootstrap?.app?.enabled_plugins?.join("\0") ?? ""
  const accessVersion = JSON.stringify([user?.role, user?.admin, user?.locale])
  const store = useMemo(
    () =>
      new ActionContext({
        account,
        plugins: plugins ? plugins.split("\0") : [],
        route: location.pathname,
        accessVersion
      }),
    [account, plugins, location, accessVersion]
  )
  useLayoutEffect(() => store.mount(), [store])
  return <Store.Provider value={store}>{children}</Store.Provider>
}

export function useActionContext() {
  return useContext(Store)
}

export function useActionPublisher(fields: Published, plugin?: string) {
  const store = useActionContext()
  const serialized = JSON.stringify(fields)
  useLayoutEffect(() => {
    if (!store || (plugin && !store.snapshot().plugins.includes(plugin))) return
    return store.publish(JSON.parse(serialized))
  }, [store, serialized, plugin])
}
