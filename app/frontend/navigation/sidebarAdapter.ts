import type { SidebarPluginPage } from "../api/sidebarPages"
import type { AdminPluginPage } from "../api/adminPluginPages"
import { keys, safePath } from "./catalog"
import type { PageMetadata, Target } from "./types"

/**
 * Shared adapter from sidebar/admin navigation *definitions* to quick-navigation targets.
 * Definitions are read before personal hiding or ordering so a hidden sidebar
 * entry stays reachable. The dialog never owns this data: whoever mounts it
 * passes in the targets, and richer catalog contributions can replace this
 * adapter without touching the dialog.
 */
export type SidebarDefinition = {
  id: string
  scope: "sidebar" | "admin"
  label: string
  path: string
  icon?: string | null
  breadcrumbs?: string[]
  navigation?: PageMetadata
}

export type Translate = (key: string, options?: { defaultValue?: string }) => string

const OWNER = "core.navigation"

/** Sidebar IDs are temporary. Only an exact page URL can supply the catalog identity. */
export function sidebarPageMatches(targets: readonly Target[], results: readonly Target[]) {
  const pages = new Map(results.filter((row) => row.category === "navigation" && row.id.startsWith("page:")).map((row) => [row.url, row]))
  const matches = new Map<string, Target>()
  for (const target of targets) {
    const page = pages.get(target.url)
    if (target.owner === OWNER && page && page.id !== target.id) matches.set(target.id, page)
  }
  return matches
}

function identity(name: string, scope: string) {
  const clean = (value: string) => value.replace(/[^a-zA-Z0-9_.-]/g, "_").slice(0, 80) || "_"
  return keys.page(clean(name), clean(scope))
}

function target(
  definition: SidebarDefinition,
  extra: { id?: string; title?: string; path?: string; aliases?: string[]; description?: string } = {}
): Target | null {
  const path = extra.path ?? definition.path
  if (!safePath(path)) return null
  return {
    id: extra.id ?? identity(definition.id, definition.scope),
    owner: OWNER,
    title: extra.title ?? definition.label,
    url: path,
    category: "navigation",
    icon: definition.icon ?? undefined,
    breadcrumbs: definition.breadcrumbs,
    aliases: extra.aliases,
    description: extra.description
  }
}

function metadata(definition: SidebarDefinition, translate: Translate) {
  const navigation = definition.navigation
  const aliases = (navigation?.aliasKeys ?? []).map((key) => translate(key, { defaultValue: "" })).filter(Boolean)
  const description = navigation?.descriptionKey ? translate(navigation.descriptionKey, { defaultValue: "" }) : undefined
  return { aliases, description: description || undefined }
}

/** Turns definitions into unique, route-safe targets (children included). */
export function sidebarTargets(definitions: readonly SidebarDefinition[], translate: Translate): Target[] {
  const seenPaths = new Set<string>()
  const result: Target[] = []
  const push = (row: Target | null) => {
    if (!row || seenPaths.has(row.url)) return
    seenPaths.add(row.url)
    result.push(row)
  }
  for (const definition of definitions) {
    const own = metadata(definition, translate)
    push(target(definition, { ...own, description: own.description }))
    for (const child of definition.navigation?.children ?? []) {
      const childMeta = metadata({ ...definition, navigation: child }, translate)
      push(
        target(
          { ...definition, icon: child.icon ?? definition.icon, breadcrumbs: [...(definition.breadcrumbs ?? []), definition.label] },
          {
            id: identity(`${definition.id}.${child.id}`, definition.scope),
            title: translate(child.labelKey, { defaultValue: child.id }),
            path: child.path,
            ...childMeta
          }
        )
      )
    }
  }
  return result
}

export function sidebarDefinitions(
  items: ReadonlyArray<{ id: string; label: string; to: string }>,
  pages: readonly SidebarPluginPage[],
  breadcrumb: string
): SidebarDefinition[] {
  const byId = new Map(pages.map((page) => [page.id, page]))
  return items.map((item) => {
    const page = byId.get(item.id)
    return {
      id: item.id,
      scope: "sidebar" as const,
      label: item.label,
      // The sidebar opens the Jobs board, but Go to has distinct Dashboard and Jobs identities.
      path: item.id === "dashboard" && item.to === "/dashboard/jobs" ? "/dashboard" : item.to,
      icon: page?.icon ?? (item.id === "dashboard" ? "dashboard" : item.id === "repositories" ? "repository" : null),
      breadcrumbs: [breadcrumb],
      navigation: page?.navigation
    }
  })
}

export function adminDefinitions(
  items: ReadonlyArray<{ id: string; label: string; to: string; groupLabel?: string }>,
  pages: readonly AdminPluginPage[],
  breadcrumb: string
): SidebarDefinition[] {
  const byId = new Map(pages.map((page) => [page.id, page]))
  return items.map((item) => ({
    id: item.id,
    scope: "admin" as const,
    label: item.label,
    path: item.to,
    icon: "admin",
    breadcrumbs: item.groupLabel ? [breadcrumb, item.groupLabel] : [breadcrumb],
    navigation: byId.get(item.id)?.navigation
  }))
}
