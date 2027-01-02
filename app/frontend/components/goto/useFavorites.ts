import { useCallback, useContext, useLayoutEffect, useRef, useState } from "react"
import { useTranslation } from "react-i18next"
import type { FavoriteChange, FavoriteList, NavigationClient } from "../../navigation/client"
import type { Manifest, Target } from "../../navigation/types"
import { subscribeToPluginContributions } from "../../pluginContributionRegistry"
import { reportHandledError } from "../../lib/handledErrorReporting"
import { ShortcutPreference } from "./shortcutPreference"
import { ApiError } from "../../api/client"

export function useFavorites(open: boolean, client?: NavigationClient | null, manifest?: Manifest | null) {
  const { t } = useTranslation("nav")
  const shortcuts = useContext(ShortcutPreference)
  const visible = useRef(open)
  visible.current = open
  const preference = useRef(shortcuts)
  preference.current = shortcuts
  const request = useRef<{ controller: AbortController; writing: boolean; recheck: boolean } | null>(null)
  const [saved, setSaved] = useState<{ scope: string; list: FavoriteList }>()
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState(false)
  const [announcement, announce] = useState("")
  const scope = manifest?.scope
  const enabled = Boolean(client && scope && !client.isRejected())
  const list = enabled && saved?.scope === scope ? saved?.list : undefined

  const refresh = useCallback(
    async (change?: FavoriteChange, message = "", verifying = false): Promise<FavoriteList | undefined> => {
      if (!client || !scope || client.isRejected()) return
      if (change && request.current) return
      if (!change) {
        if (!verifying) setSaved(undefined)
        announce("")
        // Reads are disposable. A write may still commit, so re-read only
        // after it settles and never publish its pre-invalidation response.
        if (request.current?.writing) {
          request.current.recheck = true
          return
        }
        request.current?.controller.abort()
      }
      const controller = new AbortController()
      const pending = { controller, writing: Boolean(change), recheck: false }
      request.current = pending
      setBusy(true)
      setError(false)
      announce("")
      try {
        const initial = preference.current
        const answer = await client.favorites(controller.signal, change, !visible.current)
        if (controller.signal.aborted || pending.recheck) return
        // Do not overwrite a local toggle with an older read from another device.
        if (
          typeof answer?.shortcutsEnabled === "boolean" &&
          !initial.saving &&
          !preference.current.saving &&
          initial.enabled === preference.current.enabled &&
          initial.enabled !== answer.shortcutsEnabled
        ) {
          initial.reconcile(answer.shortcutsEnabled)
        }
        setSaved(answer ? { scope, list: answer } : undefined)
        if (answer) announce(message)
        return answer
      } catch (failure) {
        if (controller.signal.aborted || pending.recheck) return
        if (!(failure instanceof ApiError)) {
          reportHandledError(failure, { surface: "navigation", operation: "favorites", stage: "request", recoverability: "retryable" })
        }
        setError(true)
        setSaved(undefined)
        if (change) {
          pending.writing = false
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
        if (request.current === pending) {
          request.current = null
          if (pending.recheck) void refresh()
          else setBusy(false)
        }
      }
    },
    [client, scope]
  )

  useLayoutEffect(() => {
    const clear = () => {
      request.current?.controller.abort()
      request.current = null
      setSaved(undefined)
      setBusy(false)
      announce("")
    }
    const reload = () => void refresh()
    const off = subscribeToPluginContributions(({ kind }) => {
      if (kind === "navigation_provider") {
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

  const wasOpen = useRef(open)
  useLayoutEffect(() => {
    if (open && !wasOpen.current) void refresh()
    wasOpen.current = open
  }, [open, refresh])

  function toggle(target: Target, starred: boolean) {
    if (!list) return
    const { id, owner, title } = target
    return refresh(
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

  const verify = useCallback(() => refresh(undefined, "", true), [refresh])
  return { enabled, list, verify, busy, error: error || list?.failed, announcement, toggle, move, retry: () => void refresh() }
}
