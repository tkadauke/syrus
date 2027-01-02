import { getJson } from "./client"

export type AdminPluginPage = {
  id: string
  navigation?: import("../navigation/types").PageMetadata
  label: string
  label_key?: string | null
  path: string
  paths: string[]
  order: number
  component?: string | null
  group_id?: string | null
  search_only?: boolean
  settings?: { id: string; label: string; context?: string; path?: string }[]
}

export type AdminPluginPagesPayload = {
  pages: AdminPluginPage[]
  settings?: AdminSearchMetadata
}

export function fetchAdminPluginPages() {
  return getJson<AdminPluginPagesPayload>("/api/v1/app/admin/plugin_pages")
}

export type AdminSearchMetadata = {
  tables: Pick<import("./retentionSettings").RetentionTableRow, "key" | "table_name" | "archivable">[]
  policy: string[]
  severities: string[]
  sources: Pick<import("./runtimeImageBuildNetworkRules").BuildNetworkSourceClass, "key" | "path_scoped" | "ecosystem_configurable" | "requirable">[]
  rules: [number, string][]
  features: Pick<import("./adminFeatures").AdminFeature, "slug" | "name" | "name_i18n_key" | "experimental">[]
  plugins: {
    name: string
    label: string
    label_key?: string
    toggle: boolean
    experimental: boolean
    fields: { key: string; label: string }[]
  }[]
  registries: number[]
  users: number[]
  teams: { id: number; members: number[] }[]
}
