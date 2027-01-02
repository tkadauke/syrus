import { getJson } from "./client"

export type RepoPluginTab = {
  id: string
  navigation?: import("../navigation/types").PageMetadata
  key: string
  label: string
  label_key?: string | null
  path: string
  paths: string[]
  order: number
  component?: string | null
  badge?: number | null
}

export type RepoPluginTabsPayload = {
  action_revision?: string
  tabs: RepoPluginTab[]
}

export function fetchRepoPluginTabs(repositoryId: string | number) {
  return getJson<RepoPluginTabsPayload>(`/api/v1/app/repositories/${repositoryId}/plugin_tabs`)
}
