import { deleteJson, getJson, patchJson, postForm, postJson } from "./client"
import type { FilterSchemaField } from "../components/FilterBar"

export type AdminPluginExtensionPoint = {
  extension_point: "agent_provider" | "mcp_tool_set" | "input_source" | string
  class_name: string
  availability: {
    status: string
    label: string
    detail?: string | null
    configured_count?: number
  }
}

export type AdminPluginCapability = {
  family: string
  capability: string
  provider: string
  key: string | null
  tier: "stable" | "provisional"
  priority: number
}

export type AdminPlugin = {
  disable_blockers: Array<{ kind: string; label: string; count: number }>
  recommendation?: { reason: string; evidence: string } | null
  health?: {
    state: string
    reasons: string[]
    failures?: Array<{ extension_point: string; operation: string; exception_class: string; message: string; count: number; last_at: string }>
    circuits?: Array<{ extension_point: string; state: string; failure_count: number; opened_at: string; retry_at: string }>
    jobs?: { queue: string; depth: number; failed_count: number; discarded_count: number; last_error?: string | null; last_discarded_at?: string | null }
    host_surface?: {
      public: Array<{ constant: string; tier: string; path: string; line: number }>
      unlisted: Array<{ constant: string; tier: string; path: string; line: number }>
      dynamic: Array<{ constant: string; tier: string; path: string; line: number; method: string }>
      minimum_syrus_version?: string | null
      error?: string | null
    }
  }
  quarantine_clearable?: boolean
  action_target?: import("../actions/types").Target | null
  name: string
  display_name: string
  display_name_i18n_key?: string | null
  version: string
  trust_label: "official" | "verified" | "community" | "unsigned_local"
  enabled: boolean
  default_enabled: boolean
  disableable: boolean
  experimental: boolean
  category: string | null
  category_label: string | null
  description: string | null
  description_i18n_key?: string | null
  long_description?: string | null
  long_description_i18n_key?: string | null
  homepage: string | null
  icon_url: string | null
  author: string | null
  source: string | null
  links?: Array<{ label: string; href: string; description?: string | null; kind?: string; enabled_only?: boolean }>
  docs?: Array<{ title: string; path: string; body: string }>
  metrics?: Array<{ name: string; type: string; tags: string[]; comment: string; available: boolean }>
  frontend?: Record<string, unknown>
  routes?: Array<Record<string, unknown>>
  extension_points: AdminPluginExtensionPoint[]
  capabilities?: AdminPluginCapability[]
  depends_on?: string[]
  optionally_depends_on?: string[]
  conflicts_with?: string[]
  dependents?: string[]
  config_schema?: Array<Record<string, unknown>>
  config?: Record<string, unknown>
  credential_options?: Record<string, AdminPluginCredentialOption[]>
  config_history?: AdminPluginConfigChange[]
}

export type AdminPluginCredentialOption = {
  id: number | string
  name: string
  credential_type?: string | null
  scope?: string | null
  description?: string | null
}

export type AdminPluginConfigChange = {
  id: number
  occurred_at: string
  actor: string | null
  source: "ui" | "api" | string
  changed_keys: string[]
  old_values: Record<string, unknown>
  new_values: Record<string, unknown>
}

export type AdminPluginsPayload = {
  recovery?: { safe_mode: string | null; quarantines: Record<string, string>; locally_clearable: string[] }
  beta_mode_enabled?: boolean
  convergence?: PluginConvergencePayload
  plugins: AdminPlugin[]
  // Present on the index response (filtered by the FilterBar chip tree);
  // absent from the enable/disable cascade responses, which always return
  // the full unfiltered plugin list.
  filter?: Record<string, unknown>
  controls?: { filter_schema: FilterSchemaField[] }
}

export type PluginConvergencePayload = {
  desired_revision: number
  divergence_threshold_seconds: number
  processes: Array<{
    hostname: string
    role: string
    state: "converged" | "pending_restart" | "behind" | "ahead" | "unreachable"
    sync_error: string | null
    running_revision: number | null
    running_digest: string | null
    last_heartbeat_at: string | null
    diverged_since: string | null
    diverged_too_long: boolean
    plugins: Array<{ name: string; desired_version: string; running_version: string | null; state: string; reasons: string[] }>
  }>
}

export type AdminPluginTogglePayload = { ok: true; plugin: { name: string; enabled: boolean } }

export type PluginInstallerChange = {
  release_id: number | null
  id: number
  name: string
  action: "install" | "update" | "remove"
  version: string | null
  source: string | null
  trust_label: string | null
  capability_manifest: Record<string, string[]>
  capability_diff: Record<string, { added: string[]; removed: string[] }>
}

export type PluginInstallerPayload = {
  revision: number
  publication: "published" | "unpublished" | "unknown"
  apply_required: boolean
  installations: Array<{ release_id: number; name: string; version: string; source: string; trust_label: string; digest: string; health: string }>
  pending_changes: PluginInstallerChange[]
  available_releases: Array<{ id: number; digest: string; name: string; version: string; source: string; trust_label: string }>
}

export type PluginRegistryEntry = {
  name: string
  version: string
  description: string
  category: string
  author: string
  trust_label: string
  capability_summary: Record<string, string[]>
  registry_name: string
  registry_id: number | null
  registry_canonical: boolean
}

export type PluginRegistryCatalog = {
  configured: boolean
  error: string | null
  errors: Record<string, string>
  stale: boolean
  stale_registries: string[]
  entries: PluginRegistryEntry[]
}

export type AdminPluginRegistry = {
  id: number | null
  name: string
  url: string
  enabled: boolean
  canonical: boolean
  read_only: boolean
  last_refresh_at: string | null
  entry_count: number
  error: string | null
  stale: boolean
  healthy: boolean
}

export type AdminPluginDisableConfirmation = {
  requires_confirmation: true
  plugin_name: string
  dependents: string[]
}

export type AdminPluginExperimentalBlock = {
  blocked_experimental_plugins: Array<{ name: string; display_name: string }>
  message: string
}

export function fetchAdminPlugins(search = "") {
  return getJson<AdminPluginsPayload>(`/api/v1/app/admin/plugins${search}`)
}

export function fetchPluginInstaller(query = "") {
  return getJson<PluginInstallerPayload>("/api/v1/app/admin/plugin_installer" + query)
}

export function fetchPluginRegistryCatalog(term = "", registry = "") {
  const params = new URLSearchParams()
  if (term) params.set("q", term)
  if (registry) params.set("registry", registry)
  const query = params.size ? `?${params}` : ""
  return getJson<PluginRegistryCatalog>("/api/v1/app/admin/plugin_installer/catalog" + query)
}

export function pluginHandoff(search: string, commands: string[]) {
  const params = new URLSearchParams(search)
  const command = params.get("releaseAction")
  if (!command || !commands.includes(command)) return
  const query = new URLSearchParams({ command, account: params.get("account") ?? "" })
  for (const field of ["type", "id", "revision"]) query.set(`target[${field}]`, params.get(field) ?? "")
  return { command, id: params.get("id"), query: "?" + query.toString() }
}

export function fetchPluginRegistries(query = "") {
  return getJson<{ registries: AdminPluginRegistry[] }>("/api/v1/app/admin/plugin_installer/registries" + query)
}

export function createPluginRegistry(input: { name: string; url: string }) {
  return postJson<AdminPluginRegistry>("/api/v1/app/admin/plugin_installer/registries", input)
}

export function updatePluginRegistry(id: number, enabled: boolean, query = "") {
  return patchJson<AdminPluginRegistry>(`/api/v1/app/admin/plugin_installer/registries/${id}${query}`, { enabled })
}

export function removePluginRegistry(id: number, query = "") {
  return deleteJson<void>(`/api/v1/app/admin/plugin_installer/registries/${id}${query}`)
}

export async function stagePluginArchive(file: File) {
  const form = new FormData()
  form.append("archive", file)
  return postForm<PluginInstallerChange>("/api/v1/app/admin/plugin_installer/stage", form)
}

export function stagePluginRemoval(name: string) {
  return postJson<PluginInstallerChange>("/api/v1/app/admin/plugin_installer/stage_remove", { name })
}

export function stageStoredPluginRelease(name: string, version: string, registry?: string) {
  return postJson<PluginInstallerChange>("/api/v1/app/admin/plugin_installer/stage_release", { name, version, registry })
}

export function confirmPluginChange(id: number, query = "") {
  return postJson<{
    change: PluginInstallerChange
    restart_required: boolean
    apply_path: string
    error?: { code: "plugin_change_saved"; message: string }
  }>(`/api/v1/app/admin/plugin_installer/changes/${id}/confirm${query}`)
}

export function discardPluginChange(id: number) {
  return deleteJson<void>(`/api/v1/app/admin/plugin_installer/changes/${id}`)
}

export function deletePluginRelease(id: number, query = "") {
  return deleteJson<void>(`/api/v1/app/admin/plugin_installer/releases/${id}${query}`)
}

export function stageUploadedPluginRelease(id: number) {
  return postJson<PluginInstallerChange>("/api/v1/app/admin/plugin_installer/stage_release", { release_id: id })
}

export function publishPluginChanges() {
  return postJson<void>("/api/v1/app/admin/plugin_installer/publish")
}

export function applyPluginChanges(revision: number) {
  return postJson<Record<string, unknown>>("/api/v1/app/admin/plugin_installer/apply", { revision })
}

export function fetchAdminPlugin(name: string) {
  return getJson<{ beta_mode_enabled?: boolean; plugin: AdminPlugin }>(`/api/v1/app/admin/plugins/${encodeURIComponent(name)}`)
}

export function patchPluginConfig(name: string, config: Record<string, unknown>, actionTarget?: AdminPlugin["action_target"]) {
  return patchJson<Pick<AdminPlugin, "config_schema" | "config">>(`/api/v1/app/admin/plugins/${encodeURIComponent(name)}/config`, {
    config,
    action_target: actionTarget
  })
}

export function enableAdminPlugin(name: string) {
  return postJson<AdminPluginTogglePayload | AdminPluginExperimentalBlock>(`/api/v1/app/admin/plugins/${encodeURIComponent(name)}/enable`)
}

export function disableAdminPlugin(name: string, confirmCascade = false) {
  return postJson<AdminPluginTogglePayload | AdminPluginDisableConfirmation>(
    `/api/v1/app/admin/plugins/${encodeURIComponent(name)}/disable`,
    confirmCascade ? { confirm_cascade: true } : undefined
  )
}

export function clearAdminPluginQuarantine(name: string) {
  return postJson<{ ok: true; plugin: string; restart_required: boolean }>(`/api/v1/app/admin/plugins/${encodeURIComponent(name)}/clear_quarantine`)
}

export function enableBetaModeForInstance() {
  return patchJson<unknown>("/api/v1/app/admin/settings", {
    app_setting: { beta_mode_enabled: true }
  })
}
