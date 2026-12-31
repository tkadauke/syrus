import { useCallback, useEffect, useRef, useState } from "react"
import { useTranslation } from "react-i18next"
import type { FavoriteChange, FavoriteList, NavigationClient } from "../../navigation/client"
import type { Manifest, Target } from "../../navigation/types"
import { subscribeToPluginContributions } from "../../pluginContributionRegistry"
import { reportHandledError } from "../../lib/handledErrorReporting"
import { ApiError } from "../../api/client"

export function useFavorites(client?: NavigationClient | null, manifest?: Manifest | null) {
  const { t } = useTranslation("nav")
  const request = useRef<AbortController | null>(null)
  const [saved, setSaved] = useState<{ scope: string; list: FavoriteList }>()
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState(false)
  const [announcement, announce] = useState("")
  const scope = manifest?.scope
  const enabled = Boolean(client && scope && !client.isRejected())
  const list = enabled && saved?.scope === scope ? saved?.list : undefined

  const refresh = useCallback(
    async (change?: FavoriteChange, message = "") => {
      if (!client || !scope || client.isRejected() || request.current) return
      const controller = new AbortController()
      request.current = controller
      setBusy(true)
      setError(false)
      announce("")
      try {
        const answer = await client.favorites(controller.signal, change)
        if (controller.signal.aborted) return
        setSaved(answer ? { scope, list: answer } : undefined)
        if (answer) announce(message)
      } catch (failure) {
        if (controller.signal.aborted) return
        if (!(failure instanceof ApiError)) {
          reportHandledError(failure, { surface: "navigation", operation: "favorites", stage: "request", recoverability: "retryable" })
        }
        setError(true)
        setSaved(undefined)
        if (change) {
          // A lost response can also mean the server committed. Read back once.
          try {
            const answer = await client.favorites(controller.signal)
            if (!controller.signal.aborted && answer) setSaved({ scope, list: answer })
          } catch (retryError) {
            if (!controller.signal.aborted)
              reportHandledError(retryError, { surface: "navigation", operation: "favorites", stage: "refresh", recoverability: "retryable" })
          }
        }
      } finally {
        if (request.current === controller) {
          request.current = null
          setBusy(false)
        }
      }
    },
    [client, scope]
  )

  useEffect(() => {
    const clear = () => {
      request.current?.abort()
      request.current = null
      setSaved(undefined)
      setBusy(false)
      announce("")
    }
    const reload = () => void refresh()
    const off = subscribeToPluginContributions(({ kind }) => {
      if (kind === "navigation_provider") {
        clear()
        reload()
      }
    })
    const unsubscribe = client?.onRejected(clear)
    window.addEventListener("focus", reload)
    reload()
    return () => {
      clear()
      off()
      unsubscribe?.()
      window.removeEventListener("focus", reload)
    }
  }, [client, refresh])

  function toggle(target: Target, starred: boolean) {
    if (!list) return
    const { id, owner, title } = target
    void refresh(
      starred ? { operation: "remove", id, revision: list.revision } : { operation: "add", id, owner },
      t(starred ? "nav:go_to.removed" : "nav:go_to.added", { title })
    )
  }

  function move(target: Target, index: number) {
    if (!list || index < 0 || index >= list.targets.length) return
    const ids = list.targets.map((row) => row.id).filter((id) => id !== target.id)
    ids.splice(index, 0, target.id)
    void refresh({ operation: "order", ids, revision: list.revision }, t("nav:go_to.moved", { title: target.title, position: index + 1 }))
  }

  return { enabled, list, busy, error: error || list?.failed, announcement, toggle, move, retry: () => void refresh() }
}
