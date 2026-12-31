import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState, type ReactNode } from "react"
import { useQuery, useQueryClient } from "@tanstack/react-query"
import { useLocation, useNavigate } from "react-router-dom"
import { useTranslation } from "react-i18next"
import { fetchAdminPluginPages } from "../api/adminPluginPages"
import type { SidebarPluginPage } from "../api/sidebarPages"
import { buildAdminNavItems } from "../routes/appChromeV2/adminNav"
import type { MergedNavItem } from "../routes/appChromeV2/sidebarNav"
import { tabs as catalogTabs } from "./catalog"
import { NavigationClient } from "./client"
import type { GoToHooks } from "./dialogTypes"
import { GoToDialog } from "./GoToDialog"
import { destinationHref, setShortcutDisabled, shortcutDisabled, shouldOpenGoTo } from "./goToKeys"
import { adminTargets, settingsPageTargets, sidebarTargets, type LocalTarget } from "./sidebarAdapter"
import type { Manifest, Target } from "./types"

type GoToContextValue = { open: () => void; enabled: boolean }
const GoToContext = createContext<GoToContextValue>({ open: () => {}, enabled: false })

// Triggers (header button, touch equivalent) read this; the dialog itself is
// mounted exactly once by GoToProvider.
export function useGoTo() {
  return useContext(GoToContext)
}

export type GoToProviderProps = {
  children: ReactNode
  /** Signed-in only: without a user nothing is mounted or listened to. */
  enabled: boolean
  admin: boolean
  featureFlags: Record<string, boolean>
  manifest?: Manifest | null
  /** Shell sidebar entries before personal hiding. */
  sidebarItems: readonly Pick<MergedNavItem, "id" | "label" | "to" | "icon">[]
  sidebarPages: readonly SidebarPluginPage[]
  prefix: string
  hooks?: GoToHooks
}

export function GoToProvider({ children, enabled, admin, featureFlags, manifest, sidebarItems, sidebarPages, prefix, hooks }: GoToProviderProps) {
  const { t } = useTranslation(["nav", "admin"])
  const navigate = useNavigate()
  const location = useLocation()
  const queryClient = useQueryClient()
  const [open, setOpen] = useState(false)
  const [shortcutEnabled, setShortcutEnabled] = useState(() => !shortcutDisabled())
  const manifestRef = useRef(manifest)
  manifestRef.current = manifest
  const hooksRef = useRef(hooks)
  hooksRef.current = hooks

  const client = useMemo(
    () =>
      enabled
        ? new NavigationClient(
            () => manifestRef.current,
            () => void queryClient.invalidateQueries({ queryKey: ["bootstrap"] })
          )
        : null,
    [enabled, queryClient]
  )
  useEffect(() => () => client?.dispose(), [client])

  // Admin entries are only fetched for admins, and only once the dialog has
  // been opened; the query shares its cache entry with the admin sidebar.
  const adminPages = useQuery({
    queryKey: ["admin", "plugin_pages"],
    queryFn: fetchAdminPluginPages,
    staleTime: 5 * 60_000,
    refetchOnWindowFocus: false,
    enabled: enabled && admin && open
  })

  const navigation = useMemo<LocalTarget[]>(() => {
    if (!enabled) return []
    const translate = (key: string, options?: { defaultValue?: string }) => t(key, options)
    const adminNav = admin ? buildAdminNavItems(featureFlags, adminPages.data?.pages ?? [], translate) : undefined
    return [
      ...sidebarTargets(sidebarItems, sidebarPages, translate, t("nav:go_to.workspace")),
      ...settingsPageTargets(sidebarPages, translate, t("nav:settings")),
      ...(adminNav ? adminTargets(adminNav, translate, t("nav:admin")) : [])
    ]
  }, [enabled, admin, featureFlags, adminPages.data, sidebarItems, sidebarPages, t])

  const tabs = useMemo(() => catalogTabs(manifest ?? { providers: [], tabs: [], scope: "" }), [manifest])

  const close = useCallback(() => setOpen(false), [])
  const openDialog = useCallback(() => setOpen(true), [])

  useEffect(() => {
    if (!enabled || !shortcutEnabled) return
    function onKeyDown(event: KeyboardEvent) {
      if (!shouldOpenGoTo(event)) return
      event.preventDefault()
      setOpen(true)
    }
    window.addEventListener("keydown", onKeyDown)
    return () => window.removeEventListener("keydown", onKeyDown)
  }, [enabled, shortcutEnabled])

  const lastExplicit = useRef<string | null>(null)
  const activate = useCallback(
    (target: Target, info: { newTab: boolean }) => {
      const current = hooksRef.current
      setOpen(false)
      if (current?.onActivate?.(target, info) === true) return
      const href = destinationHref(prefix, target)
      current?.onVisit?.(target, true)
      if (info.newTab) {
        window.open(href, "_blank", "noopener,noreferrer")
        return
      }
      lastExplicit.current = target.id
      navigate(href)
    },
    [navigate, prefix]
  )

  // Foreground visits: arriving on a known destination by any other route.
  useEffect(() => {
    const observer = hooksRef.current?.onVisit
    if (!observer) return
    const path = location.pathname.startsWith(prefix) ? location.pathname.slice(prefix.length) || "/" : location.pathname
    const match = navigation.find((target) => target.url === path)
    if (!match) return
    if (lastExplicit.current === match.id) lastExplicit.current = null
    else observer(match, false)
    // Only route changes are visits, not catalog refreshes.
  }, [location.pathname])

  const value = useMemo(() => ({ open: openDialog, enabled }), [openDialog, enabled])
  const changeShortcut = useCallback((next: boolean) => {
    setShortcutDisabled(!next)
    setShortcutEnabled(next)
  }, [])

  return (
    <GoToContext.Provider value={value}>
      {children}
      {enabled ? (
        <GoToDialog
          client={client}
          hooks={hooks}
          navigation={navigation}
          onActivate={activate}
          onClose={close}
          onShortcutEnabledChange={changeShortcut}
          open={open}
          page={location.pathname}
          shortcutEnabled={shortcutEnabled}
          tabs={tabs}
        />
      ) : null}
    </GoToContext.Provider>
  )
}
