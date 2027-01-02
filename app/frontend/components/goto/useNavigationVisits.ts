import { useCallback, useEffect, useMemo, useRef } from "react"
import { safePath } from "../../navigation/catalog"
import type { Manifest, Target } from "../../navigation/types"
import { matchesRoute, type NavigationClient } from "../../navigation/client"

// Keep only selectors declared by destination owners. Never forward the
// location's search string, transient message anchors or free-form filters.
export function destination(path: string, search: string, manifest: Manifest) {
  const params = new URLSearchParams(search)
  const folder = params.get("smart_folder_id")
  if (folder && /^[1-9]\d{0,18}$/.test(folder)) {
    const query = "smart_folder_id=" + folder
    return manifest.providers.some(({ routes }) => matchesRoute(path, query, routes)) ? path + "?" + query : undefined
  }
  const tab = /^\/repositories\/[1-9]\d{0,18}\/plugin\/([\w-]+)$/.exec(path)?.[1]
  if (tab) {
    for (const { recordSelector } of manifest.providers) {
      if (recordSelector?.tab !== tab) continue
      const value = params.get(recordSelector.param)
      if (value && /^[1-9]\d{0,18}$/.test(value)) return path + "?" + recordSelector.param + "=" + value
    }
  }
  for (const provider of manifest.providers) {
    for (const template of provider.routes) {
      const [, selector] = template.split("?")
      if (!selector || selector.includes(":")) continue
      if (!matchesRoute(path, selector, [template])) continue
      if (Array.from(new URLSearchParams(selector)).every(([key, value]) => params.get(key) === value)) return path + "?" + selector
    }
  }
  return manifest.providers.some(({ routes }) => matchesRoute(path, undefined, routes)) ? path : undefined
}

function canonical(route: string) {
  return route.replace(/^\/jobs\/JOB-/i, "/jobs/").replace(/^\/epics\/EPIC-/i, "/epics/")
}

export function useNavigationVisits(client: NavigationClient | null, manifest: Manifest | null | undefined, path: string, search: string) {
  const previous = useRef<string | undefined>(undefined)
  const pending = useRef<Target | undefined>(undefined)
  const pathname = path.replace(/\/$/, "") || "/"
  const route = useMemo(() => manifest && destination(pathname, search, manifest), [manifest, pathname, search])

  useEffect(() => {
    if (!client || !manifest?.providers.length) return
    const first = previous.current === undefined
    const selected = pending.current
    pending.current = undefined
    // A plugin can resolve a record selector outside the static templates.
    // Compare its canonical parameters locally and ignore transient anchors.
    const params = new URLSearchParams(search)
    const matches = (url: string) => {
      const [base, required] = url.split("?")
      return canonical(base) === canonical(pathname) && Array.from(new URLSearchParams(required)).every(([name, value]) => params.get(name) === value)
    }
    const selectedRoute = selected?.url.split("#")[0]
    const picked = selectedRoute && matches(selectedRoute) ? selected : undefined
    const destinationRoute = picked ? selectedRoute : route
    const key = canonical(destinationRoute ?? pathname)
    if (previous.current === key) return
    if (!picked && previous.current?.includes("?") && !route?.includes("?") && matches(previous.current)) return
    previous.current = key
    if (document.visibilityState !== "visible" || !destinationRoute || !safePath(destinationRoute)) return
    if (first && (performance.getEntriesByType?.("navigation")[0] as PerformanceNavigationTiming | undefined)?.type === "reload") return
    void client.visit(destinationRoute, true, picked)
  }, [client, route, manifest, pathname, search])

  return useCallback(
    (target: Target, newTab: boolean) => {
      if (!client || target.viewAll || target.id.startsWith("advanced:") || document.visibilityState !== "visible") return
      const url = target.url.split("#")[0]
      // A new tab can earn its own foreground visit. A selection of the
      // current page changes the pick count without inventing a transition.
      if (newTab || previous.current === canonical(url)) void client.visit(url, false, target)
      else pending.current = target
    },
    [client]
  )
}
