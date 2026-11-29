import { deleteJson, getJson, patchJson, postJson } from "./client"

export type BuildNetworkRule = {
  id: number
  source_class: string
  host: string
  port: number
  path_prefix: string
  ecosystem: string
  required: boolean
  enabled: boolean
  note: string | null
}

export type BuildNetworkSourceClass = {
  key: string
  ecosystem_configurable: boolean
  ecosystem_required: boolean
  ecosystem_options: string[] | null
  path_scoped: boolean
  allows_private_addresses: boolean
  requirable: boolean
  displaced_by_required_mirror: boolean
}

export type BuildNetworkRulesPayload = {
  rules: BuildNetworkRule[]
  source_classes: BuildNetworkSourceClass[]
  language_ecosystems: string[]
}

export type BuildNetworkRuleInput = Omit<BuildNetworkRule, "id">

const path = "/api/v1/app/admin/runtime_image_build_network_rules"

export const fetchBuildNetworkRules = () => getJson<BuildNetworkRulesPayload>(path)
export const createBuildNetworkRule = (rule: BuildNetworkRuleInput) => postJson<BuildNetworkRule>(path, rule)
export const updateBuildNetworkRule = (id: number, rule: BuildNetworkRuleInput) => patchJson<BuildNetworkRule>(`${path}/${id}`, rule)
export const deleteBuildNetworkRule = (id: number) => deleteJson<void>(`${path}/${id}`)
