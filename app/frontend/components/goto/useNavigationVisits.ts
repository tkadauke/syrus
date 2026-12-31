import { useCallback, useEffect, useMemo, useRef } from "react"
import { safePath } from "../../navigation/catalog"
import type { Manifest, Target } from "../../navigation/types"
import { matchesRoute, type NavigationClient } from "../../navigation/client"

// Keep only selectors declared by destination owners. Never forward the
// location's search string, transient message anchors or free-form filters.
function destination(path: string, search: string, manifest: Manifest) {
  const params = new URLSearchParams(search)
  const folder = params.get("smart_folder_id")
  if (folder && /^[1-9]\d{0,18}$/.test(folder)) return path + "?smart_folder_id=" + folder
  for (const provider of manifest.providers) {
    for (const template of provider.routes) {
      const [, selector] = template.split("?")
      if (!selector || selector.includes(":")) continue
      if (!matchesRoute(path, selector, [template])) continue
      if (Array.from(new URLSearchParams(selector)).every(([key, value]) => params.get(key) === value)) return path + "?" + selector
    }
  }
  return path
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
    if (!client || !route || !manifest?.providers.length) return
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
    const key = canonical(picked && selectedRoute ? selectedRoute : route)
    if (previous.current === key) return
    if (!picked && previous.current?.includes("?") && !route.includes("?") && matches(previous.current)) return
    previous.current = key
    if (document.visibilityState !== "visible" || !safePath(route)) return
    if (first && (performance.getEntriesByType?.("navigation")[0] as PerformanceNavigationTiming | undefined)?.type === "reload") return
    const selector = route.split("?")[1]
    if (!picked && !manifest.providers.some((provider) => matchesRoute(pathname, selector, provider.routes))) return
    void client.visit(picked && selectedRoute ? selectedRoute : route, true, picked)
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
