import { reportHandledError } from "../../lib/handledErrorReporting"
import { useEffect, useLayoutEffect, useState } from "react"
import { useActionContext } from "../ActionScope"
import { ApiError, postJson } from "../../api/client"
import { destination } from "../../components/goto/useNavigationVisits"
import type { useFavorites } from "../../components/goto/useFavorites"
import { validTarget, type NavigationClient } from "../../navigation/client"
import type { Manifest, Target } from "../../navigation/types"
import { owner } from "./owner"

type Destinations = {
  client?: NavigationClient | null
  current?: Target
  saved: ReturnType<typeof useFavorites>
  prefix: string
  edit(id?: string): void
  pages: readonly Target[]
}
export const destinations = owner<Destinations>()

export function useDestinationActions({ manifest, ...ui }: Destinations & { manifest?: Manifest | null }) {
  const store = useActionContext()
  const [resolved, setResolved] = useState<{ store: typeof store; scope: string; target: Target }>()
  const scope = manifest?.scope
  useEffect(() => {
    if (!store || !manifest?.providers.length || !ui.client) return
    const route = destination(store.snapshot().route.slice(ui.prefix.length) || "/", window.location.search, manifest)
    if (!route) return
    const abort = new AbortController()
    const signal = abort.signal
    void postJson<{ scope: string; targets: Target[]; failed: boolean }>("/api/v1/app/navigation/resolve", { scope, navigation_route: route }, signal)
      .then((answer) => {
        const [target] = answer.targets
        if (
          !signal.aborted &&
          !answer.failed &&
          answer.scope === manifest.scope &&
          answer.targets.length === 1 &&
          validTarget(target, manifest, { category: "all", limit: 1, signal })
        ) {
          setResolved({ store, scope: manifest.scope, target })
        } else if (!signal.aborted) setResolved(undefined)
      })
      .catch((error) => {
        if (!signal.aborted && !(error instanceof ApiError))
          reportHandledError(error, { surface: "actions", operation: "destination", stage: "resolve", recoverability: "retryable" })
        if (!signal.aborted) setResolved(undefined)
      })
    return () => abort.abort()
  }, [store, manifest, scope, ui.prefix, ui.client])
  const current = resolved && resolved.store === store && resolved.scope === scope ? resolved.target : undefined
  // A detail view's own record takes precedence over a page destination.
  // Never replace a published Job, chat or other resource with a page ID.
  useLayoutEffect(() => {
    if (!store || !current || store.snapshot().current || current.id.length > 256) return
    return store.publish({ current: { type: "destination", id: current.id, revision: current.owner } })
  }, [store, current])
  destinations.useOwner({ ...ui, current }, JSON.stringify([scope, current?.id, current?.url, ui.saved.list?.revision, ui.saved.error, !!ui.client]))
}
