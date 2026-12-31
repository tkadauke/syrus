import { getEagerPluginContributions } from "../pluginContributionRegistry"
import type { Descriptor, Provider } from "./types"

export function localProvider(entry: Descriptor) {
  return getEagerPluginContributions<{ default: Provider }>("navigation_provider").find(
    ({ pluginName, key }) => entry.plugin === pluginName && entry.id === `${pluginName}.${key}`
  )?.value.default
}
