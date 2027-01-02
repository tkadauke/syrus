import { deleteJson, getJson, postJson } from "@app/api/client"

export type PluginServiceAction = "stop" | "start" | "restart" | "logs" | "details"

export type PluginService = {
  action_revision?: string
  service: string
  plugin: string | null
  state: string
  endpoint?: string | null
  image?: string | null
  error?: string | null
  desired: boolean
  held: boolean
  privileged?: boolean
  actions: PluginServiceAction[]
}

export type PluginServiceVolume = {
  action_revision?: string
  name: string
  service: string | null
  plugin: string | null
  in_use: boolean
  size_bytes?: number | null
}

export type PluginServicesPayload = {
  mode: "managed" | "external"
  manageable: boolean
  manager_error: string | null
  services: PluginService[]
  volumes?: PluginServiceVolume[]
}

const BASE = "/api/v1/app/admin/plugin_services"

export function fetchPluginServices() {
  return getJson<PluginServicesPayload>(BASE)
}

export function fetchPluginServiceVolumes() {
  return getJson<{ volumes: PluginServiceVolume[]; manager_error?: string }>(`${BASE}?view=volumes`)
}

export function runPluginServiceAction(name: string, action: "stop" | "start" | "restart", review?: { account: number; revision: string }) {
  return postJson<{ service: PluginService }>(`${BASE}/${encodeURIComponent(name)}/${action}`, review)
}

export function fetchPluginServiceLogs(name: string, tail: number, since?: string | null) {
  const search = new URLSearchParams({ tail: String(tail) })
  if (since) search.set("since", since)
  return getJson<{ service: string; logs: string; cursor: string }>(`${BASE}/${encodeURIComponent(name)}/logs?${search.toString()}`)
}

export function deletePluginServiceVolume(name: string, review?: { account: string; revision: string }) {
  const search = review ? "?" + new URLSearchParams(review) : ""
  return deleteJson<void>(`${BASE}/volumes/${encodeURIComponent(name)}${search}`)
}

export type DetailFormat = "number" | "bytes" | "time" | "text"

export type PluginServiceDetails = {
  summary: { label_key: string; value: string | number | null; format: DetailFormat }[]
  table?: {
    columns: { key: string; label_key: string; format: DetailFormat }[]
    rows: Record<string, string | number | null>[]
  }
  pagination?: { page: number; per_page: number; total: number; total_pages: number }
}

export function fetchPluginServiceDetails(name: string, page = 1) {
  const suffix = page > 1 ? `?page=${page}` : ""
  return getJson<{ service: string; details: PluginServiceDetails }>(`${BASE}/${encodeURIComponent(name)}/details${suffix}`)
}
