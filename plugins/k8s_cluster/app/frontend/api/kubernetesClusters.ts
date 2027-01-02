import { deleteJson, getJson, patchJson, postJson } from "@app/api/client"

export type KubernetesClusterRow = {
  id: number
  revision?: string
  label: string
  api_server_url: string
  agentic_access_enabled: boolean
  allow_writes: boolean
  insecure_skip_tls_verify: boolean
  credential_kind: "token" | "client_cert" | "oidc" | null
  credential_health: "healthy" | "expiring" | "expired" | "failed" | "operator_action_required" | "unknown" | "legacy"
  credential_expires_at: string | null
  credential_refreshable: boolean
  credential_refresh_error: string | null
  credential_scope_type: CredentialScopeType | null
  credential_scope_id: number | null
  legacy_credentials: boolean
  created_at: string
  updated_at: string
}

export type KubernetesClusterInput = {
  label: string
  agentic_access_enabled: boolean
  allow_writes: boolean
  insecure_skip_tls_verify: boolean
  kubeconfig?: string
  credential_scope_type: CredentialScopeType
  credential_scope_id?: number
}

export type CredentialScopeType = "user" | "repository" | "team" | "instance"
export type CredentialScopeTarget = { id: number; label: string; detail?: string | null }
export type CredentialScopeOptions = {
  scopes: Array<{ value: CredentialScopeType; label: string }>
  users: CredentialScopeTarget[]
  repositories: CredentialScopeTarget[]
  teams: CredentialScopeTarget[]
}

export type KubernetesClusterTestResult = {
  success: boolean
  error?: string
}

export function fetchKubernetesClusters(account?: string) {
  const suffix = account === undefined ? "" : "?" + new URLSearchParams({ account })
  return getJson<{ kubernetes_clusters: KubernetesClusterRow[]; credential_scope_options: CredentialScopeOptions }>(
    "/api/v1/app/admin/kubernetes_clusters" + suffix
  )
}

export function createKubernetesCluster(values: KubernetesClusterInput, account?: string | null) {
  return postJson<{ kubernetes_cluster: KubernetesClusterRow }>("/api/v1/app/admin/kubernetes_clusters", { account, kubernetes_cluster: values })
}

export function updateKubernetesCluster(id: number, values: Partial<KubernetesClusterInput>, guard?: URLSearchParams) {
  return patchJson<{ kubernetes_cluster: KubernetesClusterRow }>(`/api/v1/app/admin/kubernetes_clusters/${id}${guard ? "?" + guard : ""}`, {
    kubernetes_cluster: values
  })
}

export function deleteKubernetesCluster(id: number, guard?: URLSearchParams) {
  return deleteJson<void>(`/api/v1/app/admin/kubernetes_clusters/${id}${guard ? "?" + guard : ""}`)
}

export function testDraftKubernetesCluster(values: Partial<KubernetesClusterInput>) {
  return postJson<KubernetesClusterTestResult>("/api/v1/app/admin/kubernetes_clusters/test", { kubernetes_cluster: values })
}

export function testKubernetesCluster(id: number, kubeconfig?: string, guard?: { account: number; revision: string }) {
  return postJson<KubernetesClusterTestResult>(`/api/v1/app/admin/kubernetes_clusters/${id}/test`, kubeconfig ? { kubernetes_cluster: { kubeconfig } } : guard)
}
