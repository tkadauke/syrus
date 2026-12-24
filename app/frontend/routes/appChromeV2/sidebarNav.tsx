import type { ReactNode } from "react"
import type { SidebarPluginPage } from "../../api/sidebarPages"
import { ActivityIcon, DashboardIcon, DatabaseIcon, DocumentIcon, LockIcon, MockupIcon, PluginIcon, RepositoryIcon, ScheduleIcon, ServerIcon, SpendingIcon, TeamIcon, TerminalIcon, TimelineIcon } from "./icons"

export type SidebarNavContext = {
  featureFlags: Record<string, boolean>
  teamUserCount: number
}

export type CoreNavItem = {
  id: string
  labelKey: string
  to: (context: SidebarNavContext) => string
  icon: ReactNode
  order: number
  visible?: (context: SidebarNavContext) => boolean
  smartFolderApiPath?: string
  smartFolderSubject?: string
  smartFolderAllLink?: boolean
}

export type MergedNavItem = {
  id: string
  label: string
  to: string
  icon: ReactNode
  order: number
  smartFolderApiPath?: string | null
  smartFolderSubject?: string | null
  smartFolderAllLink?: boolean
  badgeApiPath?: string | null
}

// The primary sidebar nav, minus the entries now provided by sidebar_page
// plugins and appended via pluginPages below ("spending" from
// spending_insights, "terminal" from terminal), and "setup" (onboarding-only,
// assembled separately).
export const CORE_NAV_ITEMS: readonly CoreNavItem[] = [
  { id: "dashboard", labelKey: "nav:dashboard", to: () => "/dashboard/jobs", icon: <DashboardIcon />, order: 10 },
  {
    id: "repositories",
    labelKey: "nav:repositories",
    to: () => "/repositories",
    icon: <RepositoryIcon />,
    order: 20,
    smartFolderApiPath: "/api/v1/app/repositories",
    smartFolderSubject: "repository",
    // The repositories index already registers its own unfiltered "All"
    // smart folder (i18n_key "repositories_all"), so the sidebar's generic
    // "All repositories" catch-all link would just duplicate it -- same
    // reasoning as AgentActivity::SidebarPages.
    smartFolderAllLink: false,
  },
]

// Known icon references a sidebar_page plugin may declare. Anything else
// (or a blank reference) falls back to a generic plugin glyph.
const PLUGIN_ICONS: Record<string, ReactNode> = {
  activity: <ActivityIcon />,
  dashboard: <DashboardIcon />,
  database: <DatabaseIcon />,
  document: <DocumentIcon />,
  lock: <LockIcon />,
  mockup: <MockupIcon />,
  repository: <RepositoryIcon />,
  schedule: <ScheduleIcon />,
  server: <ServerIcon />,
  spending: <SpendingIcon />,
  terminal: <TerminalIcon />,
  team: <TeamIcon />,
  timeline: <TimelineIcon />,
}

function resolvePluginIcon(icon: string | null | undefined): ReactNode {
  if (icon && PLUGIN_ICONS[icon]) return PLUGIN_ICONS[icon]
  return <PluginIcon />
}

// Appends enabled plugin-provided sidebar pages to the core nav, in
// provider-registration order (or by the declared `order` hint — see
// App::SidebarPagesPayload) if more than one plugin ever registers one.
export function buildSidebarNavItems(
  context: SidebarNavContext,
  pluginPages: SidebarPluginPage[],
  translate: (key: string, options?: { defaultValue?: string }) => string
): MergedNavItem[] {
  const coreItems: MergedNavItem[] = CORE_NAV_ITEMS
    .filter((item) => !item.visible || item.visible(context))
    .map((item) => ({
      id: item.id,
      label: translate(item.labelKey),
      to: item.to(context),
      icon: item.icon,
      order: item.order,
      smartFolderApiPath: item.smartFolderApiPath,
      smartFolderSubject: item.smartFolderSubject,
      smartFolderAllLink: item.smartFolderAllLink,
    }))

  // Pages that declare section "settings" belong to the settings side nav,
  // not the primary sidebar.
  const pluginItems: MergedNavItem[] = pluginPages
    .filter((page) => (page.section ?? "primary") === "primary")
    .map((page) => ({
      id: page.id,
      label: page.label_key ? translate(page.label_key, { defaultValue: page.label }) : page.label,
      to: page.path,
      icon: resolvePluginIcon(page.icon),
      order: page.order,
      smartFolderApiPath: page.smart_folder_api_path,
      smartFolderSubject: page.smart_folder_subject,
      smartFolderAllLink: page.smart_folder_all_link ?? true,
      badgeApiPath: page.badge_api_path,
    }))

  return [...coreItems, ...pluginItems]
}

// Reorders merged nav items to match the operator's saved order (a list of
// item IDs from User#sidebar_nav_order). Items not present in `order` —
// a newly enabled plugin, or a feature-flag-gated item that just became
// visible — are appended at the end, preserving their original relative
// order, instead of being dropped or randomly placed.
export function applySidebarNavOrder<T extends { id: string }>(items: T[], order: string[]): T[] {
  const remaining = new Map(items.map((item) => [ item.id, item ]))
  const ordered: T[] = []

  for (const id of order) {
    const item = remaining.get(id)
    if (!item) continue

    ordered.push(item)
    remaining.delete(id)
  }

  for (const item of items) {
    if (remaining.has(item.id)) ordered.push(item)
  }

  return ordered
}

// Removes hidden items (IDs from User#sidebar_nav_hidden). Unknown IDs are
// ignored and "dashboard" is never hideable.
export function applySidebarNavHidden<T extends { id: string }>(items: T[], hidden: string[]): T[] {
  const hiddenIds = new Set(hidden.filter((id) => id !== "dashboard"))
  if (hiddenIds.size === 0) return items
  return items.filter((item) => !hiddenIds.has(item.id))
}

export function sidebarNavItemActive(item: { id: string; to: string }, normalizedPath: string): boolean {
  if (item.id === "dashboard") return normalizedPath === "/" || normalizedPath.startsWith("/dashboard")
  return normalizedPath.startsWith(item.to)
}
