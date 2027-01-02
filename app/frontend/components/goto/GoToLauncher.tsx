import { useQuery, useQueryClient } from "@tanstack/react-query"
import { useContext, useLayoutEffect, useEffect, useMemo, useRef, useState } from "react"
import { useTranslation } from "react-i18next"
import { fetchAdminPluginPages } from "../../api/adminPluginPages"
import type { SidebarPluginPage } from "../../api/sidebarPages"
import { ShortcutLayer, useShortcutHint } from "../../contexts/ShortcutsContext"
import { buildAdminNavItems } from "../../routes/appChromeV2/adminNav"
import type { MergedNavItem } from "../../routes/appChromeV2/sidebarNav"
import { safePath } from "../../navigation/catalog"
import { NavigationClient } from "../../navigation/client"
import { adminDefinitions, sidebarDefinitions, sidebarTargets } from "../../navigation/sidebarAdapter"
import type { Manifest } from "../../navigation/types"
import { useNavigationVisits } from "./useNavigationVisits"
import { GoToDialog } from "./GoToDialog"
import { useGoToShortcut } from "./shortcut"
import { useActionContext } from "../../actions/ActionScope"
import { bindPalette } from "../../actions/providers/palette"
import { NoticeToast } from "../NoticeToast"
import { ActionsDialog } from "./ActionsDialog"
import { ShortcutPreference } from "./shortcutPreference"

type Props = {
  actionsQuery?: string | null
  onActions?: (query: string) => void
  open: boolean
  onOpenChange: (open: boolean) => void
  prefix: string
  /** The router's current pathname (reactive), so a route change while open re-scopes searches. */
  pathname: string
  search?: string
  navigate: (to: string) => void
  manifest: Manifest | null | undefined
  /** Every authorized sidebar item, before personal ordering and hiding. */
  sidebarItems: readonly MergedNavItem[]
  sidebarPages: readonly SidebarPluginPage[]
  featureFlags: Record<string, boolean>
  admin: boolean
}

/**
 * Mounted once in the signed-in app chrome. Owns the `g` shortcut and the
 * dialog; destination data comes from the shared sidebar adapter and the
 * navigation manifest, never from the dialog itself.
 */
export function GoToLauncher({
  actionsQuery = null,
  onActions,
  open,
  onOpenChange,
  prefix,
  pathname,
  search = "",
  navigate,
  manifest,
  sidebarItems,
  sidebarPages,
  featureFlags,
  admin
}: Props) {
  const { t, i18n } = useTranslation(["nav", "admin"])
  const queryClient = useQueryClient()
  const { enabled: shortcutEnabled, actionsKey } = useContext(ShortcutPreference)
  const store = useActionContext()
  const [notice, setNotice] = useState<string>()
  const recent = useRef<{ account: number; ids: string[] }>({ account: 0, ids: [] })
  const [generation, setGeneration] = useState(0)
  const callbacks = useRef({ onActions, onOpenChange })
  callbacks.current = { onActions, onOpenChange }
  useLayoutEffect(() => {
    const account = store?.snapshot().account
    if (!account || !callbacks.current.onActions) return
    if (recent.current.account !== account) recent.current = { account, ids: [] }
    return bindPalette({
      account,
      actions: () => {
        setGeneration((value) => value + 1)
        callbacks.current.onActions?.("")
      },
      destinations: () => callbacks.current.onOpenChange(true)
    })
  }, [store])
  const actionShortcut = Boolean(actionsKey && onActions && !open)
  useGoToShortcut(() => onActions?.(""), actionShortcut, actionsKey ?? ">")
  useShortcutHint(actionsKey ?? ">", actionShortcut, {
    description: t("nav:palette.open"),
    group: t("nav:shortcuts.group_global"),
    groupOrder: 0
  })
  const adminPages = useQuery({
    queryKey: ["admin", "plugin_pages"],
    queryFn: fetchAdminPluginPages,
    staleTime: 5 * 60_000,
    refetchOnWindowFocus: false,
    enabled: admin && open
  })

  const shortcutActive = shortcutEnabled && !open
  useGoToShortcut(() => onOpenChange(true), shortcutActive)
  useShortcutHint("g", shortcutActive, {
    description: t("nav:go_to.trigger"),
    group: t("nav:shortcuts.group_global"),
    groupOrder: 0
  })

  const manifestRef = useRef(manifest)
  manifestRef.current = manifest
  // Created and disposed as a pair so a replayed effect (StrictMode) never
  // leaves the dialog holding an already-aborted client.
  const [client, setClient] = useState<NavigationClient | null>(null)
  useEffect(() => {
    const created = new NavigationClient(
      () => manifestRef.current,
      () => void queryClient.invalidateQueries({ queryKey: ["bootstrap"] })
    )
    setClient(created)
    return () => {
      created.dispose()
      setClient(null)
    }
  }, [queryClient])

  const localPath = prefix && pathname.startsWith(prefix) ? pathname.slice(prefix.length) || "/" : pathname
  const onPick = useNavigationVisits(client, manifest, localPath, search)

  // Route context for ranking and providers, read when the dialog opens: the repository being
  // viewed is preferred (never exclusive) and the page is the unprefixed path.
  const { page, repositoryId } = useMemo(() => {
    if (!open) return {}
    const local = localPath
    const id = /^\/repositories\/(\d+)(?:\/|$)/.exec(local)?.[1]
    return { page: safePath(local) ? local : undefined, repositoryId: id ? Number(id) : undefined }
  }, [open, localPath])

  const targets = useMemo(() => {
    const translate = (key: string, options?: { defaultValue?: string }) => i18n.t(key, { ...options, ns: key.includes(":") ? undefined : "nav" }) as string
    const adminTranslate = (key: string, options?: { defaultValue?: string }) => i18n.t(key, { ...options, ns: "admin" }) as string
    const definitions = sidebarDefinitions(sidebarItems, sidebarPages, t("nav:go_to.sidebar_crumb"))
    if (admin) {
      const nav = buildAdminNavItems(featureFlags, adminPages.data?.pages ?? [], adminTranslate)
      const items = [
        ...(nav.overviewItem ? [nav.overviewItem] : []),
        ...nav.groups.flatMap(({ group, items }) => items.map((item) => ({ ...item, groupLabel: adminTranslate(group.labelKey) }))),
        ...nav.ungroupedExtensions
      ]
      definitions.push(...adminDefinitions(items, adminPages.data?.pages ?? [], t("nav:go_to.admin_crumb")))
    }
    const local = sidebarTargets(definitions, translate)
    const pages = manifest?.providers.find((provider) => provider.pageIds)
    if (!pages) return manifest?.providers.length ? [] : local
    return local.flatMap((target) => {
      const id = pages.pageIds?.[target.url]
      return id ? [{ ...target, id, owner: pages.id }] : []
    })
  }, [admin, adminPages.data, featureFlags, i18n, manifest, sidebarItems, sidebarPages, t])

  return (
    <>
      {notice && <NoticeToast message={notice} onDismiss={() => setNotice(undefined)} />}
      {open && actionsQuery !== null && store && (
        <ShortcutLayer>
          <ActionsDialog
            key={generation}
            store={store}
            initialQuery={actionsQuery}
            recent={recent.current.ids}
            onRecent={(id) => {
              recent.current.ids = [id, ...recent.current.ids.filter((other) => other !== id)].slice(0, 8)
            }}
            onNotice={setNotice}
            onClose={() => onOpenChange(false)}
            onGoTo={() => onOpenChange(true)}
          />
        </ShortcutLayer>
      )}
      <GoToDialog
        onActions={onActions}
        client={client}
        onPick={onPick}
        persistFavorites={Boolean(manifest?.providers.length)}
        manifest={manifest}
        navigate={navigate}
        onClose={() => onOpenChange(false)}
        open={open && actionsQuery === null}
        page={page}
        prefix={prefix}
        repositoryId={repositoryId}
        targets={targets}
      />
    </>
  )
}
