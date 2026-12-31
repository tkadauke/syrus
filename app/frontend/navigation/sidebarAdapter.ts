import type { ReactNode } from "react"
import type { SidebarPluginPage } from "../api/sidebarPages"
import type { AdminNavItems } from "../routes/appChromeV2/adminNav"
import type { MergedNavItem } from "../routes/appChromeV2/sidebarNav"
import type { PageMetadata, Target } from "./types"

// Adapts the shell's existing sidebar definitions (core + plugin pages, admin
// nav) into navigation targets. The dialog consumes Target[] and never sees
// sidebar internals, so a richer catalog contribution can replace this adapter
// without touching the dialog. Callers pass the list *before* personal
// hiding: hiding an entry from the sidebar must not hide it from Go to….
export type LocalTarget = Target & { iconNode?: ReactNode }

type Translate = (key: string, options?: { defaultValue?: string }) => string

function slugPart(value: string) {
  return value.replace(/[^a-zA-Z0-9_.-]+/g, "_").slice(0, 80) || "page"
}

function expandMetadata(base: LocalTarget, metadata: PageMetadata | undefined, t: Translate): LocalTarget[] {
  if (!metadata) return [base]
  const aliases = (metadata.aliasKeys ?? []).map((key) => t(key)).filter(Boolean)
  const parent: LocalTarget = {
    ...base,
    aliases: [...(base.aliases ?? []), ...aliases],
    description: metadata.descriptionKey ? t(metadata.descriptionKey) : base.description,
    icon: metadata.icon ?? base.icon
  }
  const children = (metadata.children ?? []).map<LocalTarget>((child) => ({
    ...base,
    id: `${base.id}.${slugPart(child.id)}`,
    title: t(child.labelKey),
    url: child.path,
    breadcrumbs: [...(base.breadcrumbs ?? []), base.title],
    parentId: base.id,
    aliases: (child.aliasKeys ?? []).map((key) => t(key)).filter(Boolean),
    description: child.descriptionKey ? t(child.descriptionKey) : undefined,
    icon: child.icon ?? base.icon,
    iconNode: undefined
  }))
  return [parent, ...children]
}

export function sidebarTargets(
  items: readonly Pick<MergedNavItem, "id" | "label" | "to" | "icon">[],
  pages: readonly SidebarPluginPage[],
  t: Translate,
  workspaceLabel: string
): LocalTarget[] {
  const byId = new Map(pages.map((page) => [page.id, page]))
  return items.flatMap((item) =>
    expandMetadata(
      {
        id: `page:${slugPart(item.id)}:global`,
        owner: "navigation.shell",
        title: item.label,
        url: item.to,
        category: "navigation",
        breadcrumbs: [workspaceLabel],
        iconNode: item.icon
      },
      byId.get(item.id)?.navigation,
      t
    )
  )
}

export function settingsPageTargets(pages: readonly SidebarPluginPage[], t: Translate, settingsLabel: string): LocalTarget[] {
  return pages
    .filter((page) => page.section === "settings")
    .flatMap((page) =>
      expandMetadata(
        {
          id: `page:${slugPart(page.id)}:settings`,
          owner: "navigation.shell",
          title: page.label_key ? t(page.label_key, { defaultValue: page.label }) : page.label,
          url: page.path,
          category: "navigation",
          breadcrumbs: [settingsLabel]
        },
        page.navigation,
        t
      )
    )
}

export function adminTargets(nav: AdminNavItems, t: Translate, adminLabel: string): LocalTarget[] {
  const entry = (item: { id: string; label: string; to: string }, groupLabel?: string): LocalTarget => ({
    id: `page:admin_${slugPart(item.id)}:admin`,
    owner: "navigation.shell",
    title: item.label,
    url: item.to,
    category: "navigation",
    breadcrumbs: groupLabel ? [adminLabel, groupLabel] : [adminLabel]
  })
  return [
    ...(nav.overviewItem ? [entry(nav.overviewItem)] : []),
    ...nav.groups.flatMap(({ group, items }) => items.map((item) => entry(item, t(group.labelKey)))),
    ...nav.ungroupedExtensions.map((item) => entry(item))
  ]
}
