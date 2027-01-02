import { loadPluginModule } from "../i18n"
import { getPluginContributions, pluginContributionLoader, registerPluginContribution } from "../pluginContributionRegistry"
import type { ActionModule } from "./types"

const core = import.meta.glob<ActionModule>(["./providers/*.{ts,tsx}", "!./providers/*.test.{ts,tsx}"])
const part = /^[a-zA-Z][a-zA-Z0-9_-]{0,79}$/

export function registerActions(plugin: string, key: string, value: ActionModule | (() => Promise<ActionModule>)) {
  if (!part.test(plugin) || plugin === "core" || !part.test(key)) throw new TypeError("Invalid action provider")
  return registerPluginContribution<ActionModule>("action_provider", plugin, key, value)
}

export function providers(enabled: readonly string[]) {
  const entries = Object.entries(core).map(([path, load]) => ({ id: "core." + path.split("/").pop()!.split(".")[0], load }))
  for (const contribution of getPluginContributions<ActionModule>("action_provider")) {
    const { pluginName, key } = contribution
    if (pluginName === "core" || !enabled.includes(pluginName) || !part.test(pluginName) || !part.test(key)) continue
    entries.push({ id: pluginName + "." + key, load: () => loadPluginModule(pluginName, pluginContributionLoader(contribution)) })
  }
  return entries.filter(({ id }) => entries.filter((entry) => entry.id === id).length === 1)
}
