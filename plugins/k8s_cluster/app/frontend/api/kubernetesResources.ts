import { getJson } from "@app/api/client"

// Use the same immutable identity for the query key and the HTTP request.
export type ClusterTarget = number | Readonly<{ id: number; account: string; revision: string }>

export function targetId(target: ClusterTarget) {
  return typeof target === "number" ? target : target.id
}

function readResource<T>(target: ClusterTarget, resource: string) {
  const path = `/api/v1/app/admin/kubernetes_clusters/${targetId(target)}/${resource}`
  if (typeof target === "number") return getJson<T>(path)
  const guard = new URLSearchParams({ account: target.account, revision: target.revision })
  return getJson<T>(path + (path.includes("?") ? "&" : "?") + guard)
}

export type KubernetesNamespaceRow = {
  name: string
  status: string | null
  created_at: string | null
}

export type KubernetesNamespacesResponse = {
  available: true
  generated_at: string
  truncated: boolean
  namespaces: KubernetesNamespaceRow[]
}

export type KubernetesNodeRow = {
  name: string
  ready: boolean
  roles: string[]
  kubelet_version: string | null
  internal_ip: string | null
  capacity_cpu: string | null
  capacity_memory: string | null
  allocatable_cpu: string | null
  allocatable_memory: string | null
  created_at: string | null
}

export type KubernetesNodesResponse = {
  available: true
  generated_at: string
  truncated: boolean
  nodes: KubernetesNodeRow[]
}

export type KubernetesPodRow = {
  name: string
  namespace: string
  status: string | null
  pod_ip: string | null
  node_name: string | null
  ready: string
  restart_count: number
  container_names: string[]
  created_at: string | null
}

export type KubernetesPodsResponse = {
  available: true
  generated_at: string
  truncated: boolean
  pods: KubernetesPodRow[]
}

export type KubernetesPodLogsResponse = {
  available: true
  generated_at: string
  pod: string
  namespace: string
  container: string | null
  log: string
  cursor: string
}

export type KubernetesDeploymentRow = {
  name: string
  namespace: string
  replicas: number | null
  ready_replicas: number
  available_replicas: number
  updated_replicas: number
  created_at: string | null
}

export type KubernetesDeploymentsResponse = {
  available: true
  generated_at: string
  truncated: boolean
  deployments: KubernetesDeploymentRow[]
}

export type KubernetesCronJobRow = {
  name: string
  namespace: string
  schedule: string | null
  suspended: boolean
  active_count: number
  last_schedule_time: string | null
  created_at: string | null
}

export type KubernetesCronJobsResponse = {
  available: true
  generated_at: string
  truncated: boolean
  cron_jobs: KubernetesCronJobRow[]
}

export type KubernetesServicePort = {
  name: string | null
  port: number | null
  target_port: number | string | null
  protocol: string | null
}

export type KubernetesServiceRow = {
  name: string
  namespace: string
  type: string | null
  cluster_ip: string | null
  external_ips: string[]
  ports: KubernetesServicePort[]
  created_at: string | null
}

export type KubernetesServicesResponse = {
  available: true
  generated_at: string
  truncated: boolean
  services: KubernetesServiceRow[]
}

export type KubernetesEndpointPort = {
  name: string | null
  port: number | null
  protocol: string | null
}

export type KubernetesEndpointRow = {
  name: string
  namespace: string
  ready_addresses: number
  not_ready_addresses: number
  ports: KubernetesEndpointPort[]
  created_at: string | null
}

export type KubernetesEndpointsResponse = {
  available: true
  generated_at: string
  truncated: boolean
  endpoints: KubernetesEndpointRow[]
}

export type KubernetesPersistentVolumeClaimRow = {
  name: string
  namespace: string
  status: string | null
  capacity: string | null
  storage_class: string | null
  access_modes: string[]
  volume_name: string | null
  created_at: string | null
}

export type KubernetesPersistentVolumeClaimsResponse = {
  available: true
  generated_at: string
  truncated: boolean
  persistent_volume_claims: KubernetesPersistentVolumeClaimRow[]
}

export type KubernetesEventRow = {
  name: string
  namespace: string
  type: string | null
  reason: string | null
  message: string | null
  involved_object: { kind: string | null; name: string | null }
  count: number | null
  first_timestamp: string | null
  last_timestamp: string | null
}

export type KubernetesEventsResponse = {
  available: true
  generated_at: string
  truncated: boolean
  events: KubernetesEventRow[]
  cursor: string
}

export type KubernetesNodeMetricRow = { name: string; cpu_millicores: number; memory_bytes: number }
export type KubernetesPodMetricRow = { name: string; namespace: string; cpu_millicores: number; memory_bytes: number }

export type KubernetesMetricsSection<TRow> =
  { available: true; items: TRow[]; total_cpu_millicores: number; total_memory_bytes: number } | { available: false; reason: string; message: string }

export type KubernetesOverviewResponse = {
  generated_at: string
  nodes: KubernetesMetricsSection<KubernetesNodeMetricRow>
  pods: KubernetesMetricsSection<KubernetesPodMetricRow>
}

function withNamespace(path: string, namespace?: string | null) {
  return namespace ? `${path}?namespace=${encodeURIComponent(namespace)}` : path
}

// Every describe endpoint shares its list route: passing "name" (plus
// "namespace" for namespace-scoped kinds) switches that same action from
// list to describe. Each fetcher below normalizes its kind-specific
// envelope (`{ pod: {...} }`, `{ deployment: {...} }`, …) into one uniform
// shape so the shared detail drawer treats every kind identically.
export type KubernetesResourceDetail = {
  available: true
  generated_at: string
  object: Record<string, unknown>
}

type DescribePayload = { available: true; generated_at: string } & Record<string, unknown>

async function fetchDescribe(clusterId: ClusterTarget, path: string, key: string): Promise<KubernetesResourceDetail> {
  const data = await readResource<DescribePayload>(clusterId, path)
  const object = (data[key] ?? {}) as Record<string, unknown>
  return { available: true, generated_at: data.generated_at, object }
}

function describeClusterPath(base: string, name: string) {
  return `${base}?${new URLSearchParams({ name }).toString()}`
}

function describeNamespacedPath(base: string, namespace: string, name: string) {
  return `${base}?${new URLSearchParams({ name, namespace }).toString()}`
}

export function fetchKubernetesNamespaceDetail(clusterId: ClusterTarget, name: string) {
  return fetchDescribe(clusterId, describeClusterPath("namespaces", name), "namespace")
}

export function fetchKubernetesNodeDetail(clusterId: ClusterTarget, name: string) {
  return fetchDescribe(clusterId, describeClusterPath("nodes", name), "node")
}

export function fetchKubernetesPodDetail(clusterId: ClusterTarget, namespace: string, name: string) {
  return fetchDescribe(clusterId, describeNamespacedPath("pods", namespace, name), "pod")
}

export function fetchKubernetesDeploymentDetail(clusterId: ClusterTarget, namespace: string, name: string) {
  return fetchDescribe(clusterId, describeNamespacedPath("deployments", namespace, name), "deployment")
}

export function fetchKubernetesStatefulSetDetail(clusterId: ClusterTarget, namespace: string, name: string) {
  return fetchDescribe(clusterId, describeNamespacedPath("statefulsets", namespace, name), "stateful_set")
}

export function fetchKubernetesDaemonSetDetail(clusterId: ClusterTarget, namespace: string, name: string) {
  return fetchDescribe(clusterId, describeNamespacedPath("daemonsets", namespace, name), "daemon_set")
}

export function fetchKubernetesJobDetail(clusterId: ClusterTarget, namespace: string, name: string) {
  return fetchDescribe(clusterId, describeNamespacedPath("jobs", namespace, name), "job")
}

export function fetchKubernetesCronJobDetail(clusterId: ClusterTarget, namespace: string, name: string) {
  return fetchDescribe(clusterId, describeNamespacedPath("cronjobs", namespace, name), "cron_job")
}

export function fetchKubernetesServiceDetail(clusterId: ClusterTarget, namespace: string, name: string) {
  return fetchDescribe(clusterId, describeNamespacedPath("services", namespace, name), "service")
}

export function fetchKubernetesIngressDetail(clusterId: ClusterTarget, namespace: string, name: string) {
  return fetchDescribe(clusterId, describeNamespacedPath("ingresses", namespace, name), "ingress")
}

export function fetchKubernetesConfigMapDetail(clusterId: ClusterTarget, namespace: string, name: string) {
  return fetchDescribe(clusterId, describeNamespacedPath("configmaps", namespace, name), "config_map")
}

// Secret describe is redacted server-side (metadata summary only, never
// values), so rendering its detail object is safe by construction.
export function fetchKubernetesSecretDetail(clusterId: ClusterTarget, namespace: string, name: string) {
  return fetchDescribe(clusterId, describeNamespacedPath("secrets", namespace, name), "secret")
}

export function fetchKubernetesPersistentVolumeClaimDetail(clusterId: ClusterTarget, namespace: string, name: string) {
  return fetchDescribe(clusterId, describeNamespacedPath("pvcs", namespace, name), "persistent_volume_claim")
}

export function fetchKubernetesNamespaces(clusterId: ClusterTarget) {
  return readResource<KubernetesNamespacesResponse>(clusterId, "namespaces")
}

export function fetchKubernetesNodes(clusterId: ClusterTarget) {
  return readResource<KubernetesNodesResponse>(clusterId, "nodes")
}

export function fetchKubernetesOverview(clusterId: ClusterTarget, summary = false, namespace?: string | null) {
  const search = new URLSearchParams()
  if (summary) search.set("summary", "1")
  if (namespace) search.set("namespace", namespace)
  const suffix = search.size > 0 ? `?${search.toString()}` : ""
  return readResource<KubernetesOverviewResponse>(clusterId, `overview${suffix}`)
}

export function fetchKubernetesPods(clusterId: ClusterTarget, namespace?: string | null, view?: "status") {
  const search = new URLSearchParams()
  if (namespace) search.set("namespace", namespace)
  if (view) search.set("view", view)
  const suffix = search.size > 0 ? `?${search.toString()}` : ""
  return readResource<KubernetesPodsResponse>(clusterId, `pods${suffix}`)
}

export function fetchKubernetesPodLogs(
  clusterId: ClusterTarget,
  namespace: string,
  name: string,
  options: { container?: string | null; tail_lines?: number; previous?: boolean; timestamps?: boolean; since?: string | null } = {}
) {
  const search = new URLSearchParams({ namespace })
  if (options.container) search.set("container", options.container)
  if (options.tail_lines) search.set("tail_lines", String(options.tail_lines))
  if (options.previous) search.set("previous", "true")
  if (options.timestamps) search.set("timestamps", "true")
  if (options.since) search.set("since", options.since)

  return readResource<KubernetesPodLogsResponse>(clusterId, `pods/${encodeURIComponent(name)}/logs?${search.toString()}`)
}

export function fetchKubernetesDeployments(clusterId: ClusterTarget, namespace?: string | null) {
  return readResource<KubernetesDeploymentsResponse>(clusterId, withNamespace("deployments", namespace))
}

export type KubernetesStatefulSetRow = {
  name: string
  namespace: string
  replicas: number | null
  ready_replicas: number
  current_replicas: number
  updated_replicas: number
  created_at: string | null
}

export type KubernetesStatefulSetsResponse = {
  available: true
  generated_at: string
  truncated: boolean
  stateful_sets: KubernetesStatefulSetRow[]
}

export type KubernetesDaemonSetRow = {
  name: string
  namespace: string
  desired_number_scheduled: number
  current_number_scheduled: number
  number_ready: number
  number_available: number
  created_at: string | null
}

export type KubernetesDaemonSetsResponse = {
  available: true
  generated_at: string
  truncated: boolean
  daemon_sets: KubernetesDaemonSetRow[]
}

export type KubernetesJobRow = {
  name: string
  namespace: string
  completions: number | null
  parallelism: number | null
  active_count: number
  succeeded: number
  failed: number
  created_at: string | null
}

export type KubernetesJobsResponse = {
  available: true
  generated_at: string
  truncated: boolean
  jobs: KubernetesJobRow[]
}

export function fetchKubernetesStatefulSets(clusterId: ClusterTarget, namespace?: string | null) {
  return readResource<KubernetesStatefulSetsResponse>(clusterId, withNamespace("statefulsets", namespace))
}

export function fetchKubernetesDaemonSets(clusterId: ClusterTarget, namespace?: string | null) {
  return readResource<KubernetesDaemonSetsResponse>(clusterId, withNamespace("daemonsets", namespace))
}

export function fetchKubernetesJobs(clusterId: ClusterTarget, namespace?: string | null) {
  return readResource<KubernetesJobsResponse>(clusterId, withNamespace("jobs", namespace))
}

export function fetchKubernetesCronJobs(clusterId: ClusterTarget, namespace?: string | null) {
  return readResource<KubernetesCronJobsResponse>(clusterId, withNamespace("cronjobs", namespace))
}

export function fetchKubernetesServices(clusterId: ClusterTarget, namespace?: string | null) {
  return readResource<KubernetesServicesResponse>(clusterId, withNamespace("services", namespace))
}

export type KubernetesIngressPath = {
  path: string | null
  path_type: string | null
  service_name: string | null
  service_port: number | string | null
}

export type KubernetesIngressRule = {
  host: string | null
  paths: KubernetesIngressPath[]
}

export type KubernetesIngressRow = {
  name: string
  namespace: string
  ingress_class: string | null
  hosts: string[]
  rules: KubernetesIngressRule[]
  tls_hosts: string[]
  load_balancer_addresses: string[]
  created_at: string | null
}

export type KubernetesIngressesResponse = {
  available: true
  generated_at: string
  truncated: boolean
  ingresses: KubernetesIngressRow[]
}

export function fetchKubernetesIngresses(clusterId: ClusterTarget, namespace?: string | null) {
  return readResource<KubernetesIngressesResponse>(clusterId, withNamespace("ingresses", namespace))
}

export function fetchKubernetesEndpoints(clusterId: ClusterTarget, namespace?: string | null) {
  return readResource<KubernetesEndpointsResponse>(clusterId, withNamespace("endpoints", namespace))
}

export function fetchKubernetesPersistentVolumeClaims(clusterId: ClusterTarget, namespace?: string | null) {
  return readResource<KubernetesPersistentVolumeClaimsResponse>(clusterId, withNamespace("pvcs", namespace))
}

export type KubernetesConfigMapRow = {
  name: string
  namespace: string
  key_count: number
  key_names: string[]
  created_at: string | null
}

export type KubernetesConfigMapsResponse = {
  available: true
  generated_at: string
  truncated: boolean
  config_maps: KubernetesConfigMapRow[]
}

export type KubernetesSecretRow = {
  name: string
  namespace: string
  type: string | null
  key_count: number
  key_names: string[]
  immutable: boolean
  owner_references: string[]
  created_at: string | null
}

export type KubernetesSecretsResponse = {
  available: true
  generated_at: string
  truncated: boolean
  secrets: KubernetesSecretRow[]
}

export function fetchKubernetesConfigMaps(clusterId: ClusterTarget, namespace?: string | null) {
  return readResource<KubernetesConfigMapsResponse>(clusterId, withNamespace("configmaps", namespace))
}

export function fetchKubernetesSecrets(clusterId: ClusterTarget, namespace?: string | null) {
  return readResource<KubernetesSecretsResponse>(clusterId, withNamespace("secrets", namespace))
}

export function fetchKubernetesEvents(clusterId: ClusterTarget, namespace?: string | null, options: { limit?: number; since?: string | null } = {}) {
  const search = new URLSearchParams()
  if (namespace) search.set("namespace", namespace)
  if (options.limit) search.set("limit", String(options.limit))
  if (options.since) search.set("since", options.since)
  const suffix = search.size > 0 ? `?${search.toString()}` : ""
  return readResource<KubernetesEventsResponse>(clusterId, `events${suffix}`)
}
