import { getJson, patchJson, postJson } from "./client"
import type { FilterSchemaField } from "../components/FilterBar"

export type PermissionRule = {
  action_revision?: string
  id: number
  policy: "allow" | "deny" | "ask"
  capability: string
  operation: string | null
  subject_selector_type: string
  subject_selector_id: string | null
  subject_repository_id?: number | null
  subject_role_keys?: string[]
  constraints?: Record<string, unknown>
  resource_scope: Record<string, unknown>
  resource_type: string
  resource_scope_label: string
  rationale: string | null
  revoked_at: string | null
  editable: boolean
  owner: { kind: string; id?: number; name: string }
}

export type InheritedPermission = {
  capability: string
  operation: string
  effects: string[]
  presentation: {
    capability_name: string
    capability_description: string
    operation_name: string
    operation_description: string
  }
  risk: string
  defaults: Record<string, string>
  requestable_roles: string[]
  authority_durations: string[]
  matrix_states: Record<string, "allow" | "ask" | "deny" | "scoped">
  presets: Array<{ name: string; policy?: string; [key: string]: unknown }>
  owner: { kind: string; name: string }
  editable: false
  explanation: string
}

export type PermissionProfile = { key: string; label: string; description: string }
export type PermissionProfilePreview = {
  profile: PermissionProfile
  subject_selector_type: string
  revoked: Array<Pick<PermissionRule, "id" | "policy" | "capability" | "operation" | "resource_scope" | "resource_scope_label">>
  replacements: Array<{ policy: "allow" | "ask" | "deny"; capability: string; operation: string; resource_scope_label: string }>
}
export type PermissionsPayload = {
  permission_hub_mode: "simple" | "advanced"
  rules: PermissionRule[]
  inherited: InheritedPermission[]
  profiles: PermissionProfile[]
  current_profiles: Record<string, string | null>
}

export type PermissionReference = { type: string; id: number; label: string }
export type PermissionLease = {
  id: number
  capability: string
  operation: string | null
  subject: string
  duration: string
  resource_type: string
  resource_scope: Record<string, unknown>
  used_count: number
  max_uses: number | null
  expires_at: string | null
  revoked_at: string | null
  issued_at: string
  issued_by: PermissionReference
  revoked_by: PermissionReference | null
  origin: PermissionReference | null
}
export type PermissionHistoryEntry = Record<string, unknown> & {
  type: "request" | "invocation" | "policy_change" | "lease"
  id: number
  occurred_at: string
  state: string
}
export type PermissionPagination = { page: number; per_page: number; total: number; total_pages: number; has_more: boolean }
export type PermissionHistoryPayload = {
  active_leases: PermissionLease[]
  leases_pagination: PermissionPagination
  history: PermissionHistoryEntry[]
  history_pagination: PermissionPagination
  filter: Record<string, unknown>
  filter_schema: FilterSchemaField[]
}

export type PermissionRulesDynamicPayload = Omit<PermissionsPayload, "inherited" | "profiles"> & {
  matrix_states?: Record<string, InheritedPermission["matrix_states"]>
}
type PermissionRulesCatalogPayload = Pick<PermissionsPayload, "inherited" | "profiles">

export const fetchPermissions = async () => {
  const [dynamic, catalog] = await Promise.all([
    getJson<PermissionRulesDynamicPayload>("/api/v1/app/permission_rules"),
    getJson<PermissionRulesCatalogPayload>("/api/v1/app/permission_rules/catalog")
  ])
  return {
    ...dynamic,
    profiles: catalog.profiles,
    inherited: catalog.inherited.map((descriptor) => ({
      ...descriptor,
      matrix_states: dynamic.matrix_states?.[`${descriptor.capability}|${descriptor.operation}`] ?? descriptor.matrix_states ?? {}
    }))
  } satisfies PermissionsPayload
}
export const previewPermissionProfile = (profile: string, subject_selector_type: string) =>
  postJson<{ preview: PermissionProfilePreview; confirmation_digest: string }>("/api/v1/app/permission_rules/preview_profile", {
    profile,
    subject_selector_type
  })
export const applyPermissionProfile = (profile: string, subject_selector_type: string, confirmation_digest: string) =>
  postJson<PermissionRulesDynamicPayload & { profile: string; subject_selector_type: string }>("/api/v1/app/permission_rules/apply_profile", {
    profile,
    subject_selector_type,
    confirmation_digest
  })
export const applyStartingPermissionProfile = (profile: string) =>
  postJson<{ profile: string; subject_selector_types: string[] }>("/api/v1/app/permission_rules/apply_starting_profile", { profile })
export const fetchPermissionHistory = (search = "") => {
  return getJson<PermissionHistoryPayload>(`/api/v1/app/permission_rules/history${search}`)
}
export const createPermissionRule = (permission_rule: Record<string, unknown>) =>
  postJson<PermissionRulesDynamicPayload & { rule_id: number }>("/api/v1/app/permission_rules", { permission_rule })
export const updatePermissionRule = (id: number, permission_rule: Record<string, unknown>) =>
  patchJson<PermissionRulesDynamicPayload & { rule_id: number }>(`/api/v1/app/permission_rules/${id}`, { permission_rule })
export const applyPermissionPreset = (permission_rule: Record<string, unknown>) =>
  postJson<PermissionRulesDynamicPayload & { rule_id: number }>("/api/v1/app/permission_rules/apply_preset", { permission_rule })
export const revokePermissionRule = (id: number) => {
  return postJson<PermissionRulesDynamicPayload & { rule_id: number }>(`/api/v1/app/permission_rules/${id}/revoke`)
}
export type PermissionBulkOperation = Record<string, unknown> & { action: "grant" | "revoke" }
export type PermissionPreview = { action: string; policy: string; subject: string; capability: string; operation: string; resource_scope_label: string }
export const previewPermissionBulk = (operations: PermissionBulkOperation[]) =>
  postJson<{ preview: PermissionPreview[]; confirmation_digest: string }>("/api/v1/app/permission_rules/preview_bulk", { operations })
export const applyPermissionBulk = (operations: PermissionBulkOperation[], confirmation_digest: string) =>
  postJson<PermissionRulesDynamicPayload & { changed_rule_ids: number[] }>("/api/v1/app/permission_rules/bulk", { operations, confirmation_digest })

export type ApprovalProvider = { provider_key: string; display_name: string; data_sharing: string; default_guidance: string }
export type ApprovalDelegation = {
  action_revision?: string
  id: number
  provider_key: string
  provider_name: string
  capability: string
  resource_type: string
  resource_scope: Record<string, unknown>
  excluded_effects: string[]
  status: "active" | "provider_unavailable" | "revoked"
  revoked_at: string | null
  created_at: string
}
export type ApprovalDecision = {
  id: number
  occurred_at: string
  request_id: number
  purpose: string | null
  outcome: string | null
  provider_outcome: string | null
  rationale: string | null
  delegation_id: number | null
}
export type ApprovalPlugin = {
  name: string
  display_name: string
  installed: boolean
  capabilities: Array<{ identifier: string; name: string }>
  tools: string[]
}
export type ApprovalDelegationsPayload = {
  enabled: boolean
  providers: ApprovalProvider[]
  delegations: ApprovalDelegation[]
  human_only: { effects: string[]; capabilities: string[] }
  plugins: ApprovalPlugin[]
  can_manage_plugins: boolean
  history: ApprovalDecision[]
}
export const fetchApprovalDelegations = () => {
  return getJson<ApprovalDelegationsPayload>("/api/v1/app/approval_delegations")
}
export const createApprovalDelegation = (approval_delegation: Record<string, unknown>) => {
  return postJson<{ delegation: ApprovalDelegation }>("/api/v1/app/approval_delegations", { approval_delegation })
}
export const revokeApprovalDelegation = (id: number) => {
  return postJson<{ delegation: ApprovalDelegation }>(`/api/v1/app/approval_delegations/${id}/revoke`)
}
