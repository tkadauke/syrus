import { useEffect, useMemo, useState, useSyncExternalStore } from "react"
import { useActionContext } from "../actions/ActionScope"
import type { Context } from "../actions/types"
import { useT } from "../hooks/useT"
import { loadPluginModule } from "../i18n"
import { reportHandledError } from "../lib/handledErrorReporting"
import {
  getPluginContributions,
  pluginContributionGeneration,
  pluginContributionLoader,
  registerPluginContribution,
  subscribeToPluginContributions
} from "../pluginContributionRegistry"
import { assertShortcutCatalog, byOrder, catalogKey, describeShortcut } from "./registry"
import type { ShortcutDefinition, ShortcutModule } from "./types"

const core = import.meta.glob<ShortcutModule>(["./catalog/*.{ts,tsx}", "!./catalog/*.test.{ts,tsx}"])

export function registerShortcutCatalog(plugin: string, key: string, loader: () => Promise<ShortcutModule>) {
  return registerPluginContribution("shortcut_catalog", plugin, key, loader)
}

export function useShortcutCatalog() {
  const actions = useActionContext()
  const { i18n } = useT()
  const version = useSyncExternalStore(subscribeToPluginContributions, pluginContributionGeneration)
  const serialized = useSyncExternalStore(
    (listener) => actions?.subscribe(listener) ?? (() => {}),
    () => JSON.stringify(actions?.snapshot() ?? null)
  )
  const context: Context | null = useMemo(() => JSON.parse(serialized), [serialized])
  const plugins = context?.account ? JSON.stringify(context.plugins) : ""
  const sources = useMemo(() => {
    if (!plugins) return []
    const enabled: string[] = JSON.parse(plugins)
    return [
      ...Object.values(core).map((load) => ({ plugin: undefined, load })),
      ...getPluginContributions<ShortcutModule>("shortcut_catalog")
        .filter((item) => enabled.includes(item.pluginName))
        .map((item) => ({ plugin: item.pluginName, load: () => loadPluginModule(item.pluginName, pluginContributionLoader(item)) }))
    ]
  }, [plugins, version])
  type Loaded = { sources: typeof sources; modules: { plugin?: string; catalog: ShortcutModule["default"] }[] }
  const [loaded, setLoaded] = useState<Loaded>()
  useEffect(() => {
    let active = true
    for (const { plugin, load } of sources) {
      load()
        .then(({ default: catalog }) => {
          if (!active) return
          setLoaded((previous) => ({ sources, modules: [...(previous?.sources === sources ? previous.modules : []), { plugin, catalog }] }))
        })
        .catch(reportFailure)
    }
    return () => {
      active = false
    }
  }, [sources])

  return useMemo(() => {
    if (!context?.account || loaded?.sources !== sources) return []
    const definitions: ShortcutDefinition[] = []
    for (const { plugin, catalog } of loaded.modules) {
      try {
        const rows = catalog(context)
          .map(describeShortcut)
          .filter((row) => !row.plugin || context.plugins.includes(row.plugin))
        assertShortcutCatalog(rows)
        definitions.push(...rows.map((row) => (plugin ? { ...row, plugin } : row)))
      } catch (error) {
        reportHandledError(error, { surface: "shortcuts", operation: "catalog", stage: "provider", recoverability: "retryable" })
      }
    }
    // Neither side of a collision wins by loading first. Keep unrelated rows.
    const ids = new Set<string>()
    const keys = new Set<string>()
    const duplicateIds = new Set<string>()
    const duplicateKeys = new Set<string>()
    for (const row of definitions) {
      const key = catalogKey(row)
      if (ids.has(row.id)) duplicateIds.add(row.id)
      if (keys.has(key)) duplicateKeys.add(key)
      ids.add(row.id)
      keys.add(key)
    }
    const unique = definitions.filter((row) => !duplicateIds.has(row.id) && !duplicateKeys.has(catalogKey(row)))
    return unique.sort((a, b) => a.surface.localeCompare(b.surface) || byOrder(a, b))
  }, [context, loaded, sources, i18n.language])
}

function reportFailure(error: unknown) {
  reportHandledError(error, { surface: "shortcuts", operation: "catalog", stage: "provider", recoverability: "retryable" })
}
