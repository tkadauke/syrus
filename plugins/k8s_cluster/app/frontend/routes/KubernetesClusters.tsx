import { useActionPublisher } from "@app/pluginSdk"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useState, type FormEvent } from "react"
import { useLocation, useNavigate } from "react-router-dom"
import { FilterBar, filterTreeFromPayload, type FilterChip, type FilterNode, type FilterSchemaField, type FilterTree } from "@app/components/FilterBar"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { useConfirm } from "@app/hooks/useConfirm"
import { NoticeToast } from "@app/components/NoticeToast"
import { PanelMessage } from "@app/components/PanelMessage"
import { AdminEventLogTable, type AdminEventLogTableColumn } from "@app/components/AdminEventLogPanel"
import { Button, Form, Modal, Page } from "@app/components/ui"
import { errorMessage } from "@app/lib/errorMessage"
import {
  createKubernetesCluster,
  deleteKubernetesCluster,
  fetchKubernetesClusters,
  testDraftKubernetesCluster,
  testKubernetesCluster,
  updateKubernetesCluster,
  type KubernetesClusterInput,
  type KubernetesClusterRow,
  type KubernetesClusterTestResult,
  type CredentialScopeOptions
} from "../api/kubernetesClusters"
import { ClusterBrowser } from "../components/ClusterBrowser"
import { StatusBadge } from "../components/StatusBadge"

const queryKey = ["k8s_cluster", "clusters"] as const
const CLUSTER_SEARCH_FIELD = "query"

type ConnectionModalState = { mode: "create" } | { mode: "edit"; cluster: KubernetesClusterRow }

const CONNECTION_MODAL_PANEL_CLASS =
  "flex max-h-[calc(100vh-2rem)] w-full max-w-3xl flex-col overflow-hidden rounded-[var(--radius-panel)] bg-surface shadow-[var(--shadow-panel)]"

const EMPTY_FORM: KubernetesClusterInput = {
  label: "",
  agentic_access_enabled: false,
  allow_writes: false,
  insecure_skip_tls_verify: false,
  credential_scope_type: "instance",
  kubeconfig: ""
}

export function KubernetesClusters() {
  const { t } = useT("k8s_cluster")
  const location = useLocation()
  const navigate = useNavigate()
  usePageTitle(t("heading"))
  const [notice, setNotice] = useState<string | null>(null)
  const [connectionModal, setConnectionModal] = useState<ConnectionModalState | null>(null)
  const params = new URLSearchParams(location.search)
  const account = params.has("target") || params.has("operation") ? (params.get("account") ?? "") : undefined
  const clusters = useQuery({
    queryKey: account === undefined ? queryKey : [...queryKey, account, params.get("revision")],
    queryFn: () => fetchKubernetesClusters(account)
  })
  const pathClusterId = clusterIdFromPath(location.pathname)
  const pathCluster = clusters.data?.kubernetes_clusters.find((cluster) => cluster.id === pathClusterId)

  const operation = params.get("operation")
  const selected = clusters.data?.kubernetes_clusters.find(
    (cluster) => String(cluster.id) === params.get("target") && cluster.revision === params.get("revision")
  )
  const stale =
    (operation === "add" && params.has("target")) ||
    ((params.has("target") || (operation !== null && operation !== "add")) && (!selected || (pathClusterId !== null && selected.id !== pathClusterId)))
  const current = stale ? undefined : (pathCluster ?? selected)
  useActionPublisher(current?.revision ? { current: { type: "cluster", id: String(current.id), revision: current.revision } } : {})
  if (account !== undefined && clusters.isError) return <PanelMessage tone="error">{t("commands.stale")}</PanelMessage>
  if (clusters.isSuccess && stale) return <PanelMessage tone="error">{t("commands.stale")}</PanelMessage>
  const closeAction = () => navigate("/k8s_clusters", { replace: true })
  const guard = new URLSearchParams({ account: params.get("account") ?? "", revision: params.get("revision") ?? "" })
  if (clusters.isSuccess && (operation === "add" || (operation === "edit" && selected))) {
    return (
      <ClusterConnectionModal
        key={selected?.id ?? "add"}
        modal={selected ? { mode: "edit", cluster: selected } : { mode: "create" }}
        guard={guard}
        scopeOptions={clusters.data.credential_scope_options}
        onClose={closeAction}
        onNotice={setNotice}
      />
    )
  }
  if (operation === "remove" && selected) {
    return (
      <Page.Root aria-label={t("aria_page")} gutter="responsive" size="wide">
        <Page.Title>
          {t("commands.remove")} · {selected.label} #{selected.id}
        </Page.Title>
        <ClusterActions
          cluster={selected}
          guard={guard}
          onBrowse={closeAction}
          onEdit={closeAction}
          onNotice={(message) => {
            setNotice(message)
            if (message) closeAction()
          }}
        />
      </Page.Root>
    )
  }

  if (pathCluster) {
    const clusterId = selected && account !== undefined ? { id: selected.id, account, revision: params.get("revision") ?? "" } : pathCluster.id
    return (
      <Page.Root aria-label={t("aria_page")} className="flex h-full flex-col overflow-hidden" gutter="responsive" size="wide">
        <ClusterBrowser key={location.search} clusterId={clusterId} label={pathCluster.label} onBack={() => navigate("/k8s_clusters")} />
      </Page.Root>
    )
  }

  return (
    <Page.Root aria-label={t("aria_page")} gutter="responsive" size="wide">
      <Page.Header className="border-b border-border pb-4">
        <Page.HeadingGroup>
          <Page.Title>{t("heading")}</Page.Title>
          <Page.Description>{t("description")}</Page.Description>
        </Page.HeadingGroup>
        <Page.Actions>
          <Button onClick={() => setConnectionModal({ mode: "create" })} type="button" variant="primary">
            {t("create_button")}
          </Button>
        </Page.Actions>
      </Page.Header>

      <NoticeToast message={notice} onDismiss={() => setNotice(null)} />

      {clusters.isPending ? <PanelMessage>{t("loading")}</PanelMessage> : null}
      {clusters.isError ? <PanelMessage tone="error">{errorMessage(clusters.error, t("error_loading"))}</PanelMessage> : null}
      {clusters.isSuccess ? (
        <>
          <ClustersTable
            clusters={clusters.data.kubernetes_clusters}
            onBrowse={(cluster) => navigate(`/k8s_clusters/${cluster.id}`)}
            onEdit={(cluster) => setConnectionModal({ mode: "edit", cluster })}
            onNotice={setNotice}
          />
          {connectionModal ? (
            <ClusterConnectionModal
              key={connectionModal.mode === "edit" ? `edit-${connectionModal.cluster.id}` : "create"}
              modal={connectionModal}
              scopeOptions={clusters.data.credential_scope_options}
              onClose={() => setConnectionModal(null)}
              onNotice={setNotice}
            />
          ) : null}
        </>
      ) : null}
    </Page.Root>
  )
}

function clusterIdFromPath(pathname: string) {
  const match = pathname.match(/^\/k8s_clusters\/(\d+)\/?$/)
  return match ? Number(match[1]) : null
}

function ClusterConnectionModal({
  guard,
  modal,
  onClose,
  onNotice,
  scopeOptions
}: {
  guard?: URLSearchParams
  modal: ConnectionModalState
  onClose: () => void
  onNotice: (message: string | null) => void
  scopeOptions: CredentialScopeOptions
}) {
  const { t } = useT("k8s_cluster")
  const queryClient = useQueryClient()
  const editing = modal.mode === "edit"
  const cluster = editing ? modal.cluster : null
  const [values, setValues] = useState<KubernetesClusterInput>(
    cluster
      ? {
          label: cluster.label,
          agentic_access_enabled: cluster.agentic_access_enabled,
          allow_writes: cluster.allow_writes,
          insecure_skip_tls_verify: cluster.insecure_skip_tls_verify,
          credential_scope_type: cluster.credential_scope_type || "instance",
          credential_scope_id: cluster.credential_scope_id || undefined,
          kubeconfig: ""
        }
      : EMPTY_FORM
  )
  const create = useMutation({
    mutationFn: () => createKubernetesCluster(values, guard?.get("account")),
    onSuccess: (payload) => {
      void queryClient.invalidateQueries({ queryKey })
      onNotice(t("created_notice", { label: payload.kubernetes_cluster.label }))
      onClose()
    }
  })
  const update = useMutation({
    mutationFn: () => updateKubernetesCluster(cluster?.id ?? 0, values, guard),
    onSuccess: (payload) => {
      void queryClient.invalidateQueries({ queryKey })
      onNotice(t("updated_notice", { label: payload.kubernetes_cluster.label }))
      onClose()
    }
  })

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    onNotice(null)
    if (editing) {
      update.mutate()
    } else {
      create.mutate()
    }
  }

  const busy = create.isPending || update.isPending
  const error = create.error ?? update.error
  const fallback = editing ? t("update_error_fallback") : t("create_error_fallback")
  const title = editing ? t("edit_heading") : t("add_heading")

  return (
    <Modal className={CONNECTION_MODAL_PANEL_CLASS} label={title} onClose={onClose} open>
      <form className="flex min-h-0 flex-col" onSubmit={submit}>
        <div className="border-b border-border px-5 py-4">
          <h2 className="text-lg font-semibold text-text-primary">{title}</h2>
        </div>
        <div className="min-h-0 overflow-y-auto px-5 py-4">
          <ClusterFieldsGrid
            idPrefix={editing ? `edit-cluster-${cluster?.id}` : "new-cluster"}
            kubeconfigHint={editing ? t("field_kubeconfig_hint_edit") : undefined}
            kubeconfigRequired={!editing}
            onChange={setValues}
            scopeOptions={scopeOptions}
            values={values}
          />
          {error ? (
            <p className="mt-3 text-sm text-danger-text" role="alert">
              {errorMessage(error, fallback)}
            </p>
          ) : null}
        </div>
        <Form.Actions align="start" className="border-t border-border px-5 py-4">
          <Button disabled={busy} type="submit" variant="primary">
            {busy ? (editing ? t("saving") : t("creating")) : editing ? t("save_button") : t("create_button")}
          </Button>
          <Button onClick={onClose} type="button" variant="secondary">
            {t("cancel_button")}
          </Button>
          <TestButton
            onTest={() => (editing && cluster ? testKubernetesCluster(cluster.id, values.kubeconfig || undefined) : testDraftKubernetesCluster(values))}
          />
        </Form.Actions>
      </form>
    </Modal>
  )
}

function ClustersTable({
  clusters,
  onBrowse,
  onEdit,
  onNotice
}: {
  clusters: KubernetesClusterRow[]
  onBrowse: (cluster: KubernetesClusterRow) => void
  onEdit: (cluster: KubernetesClusterRow) => void
  onNotice: (message: string | null) => void
}) {
  const { t } = useT("k8s_cluster")
  const location = useLocation()
  const query = new URLSearchParams(location.search).get(CLUSTER_SEARCH_FIELD)?.trim().toLowerCase() || ""
  const filterTree = clusterFilterTreeFromSearch(location.search, query)
  const filteredClusters = clusters.filter((cluster) => clusterMatchesFilterTree(cluster, filterTree, t))

  return (
    <div className="space-y-3">
      <FilterBar
        filter={filterTree}
        filterSchema={clusterFilterSchema(t)}
        legacyFilterKeys={[CLUSTER_SEARCH_FIELD]}
        pathname={location.pathname}
        search={location.search}
      />
      <AdminEventLogTable
        columns={clusterColumns({ onBrowse, onEdit, onNotice, t })}
        defaultSort={{ column: "label", direction: "asc" }}
        getRowKey={(cluster) => cluster.id}
        localSort
        panel={{
          summary: t("heading"),
          meta:
            clusters.length === 0
              ? t("empty")
              : clusters.length === filteredClusters.length
                ? t("table_count", { count: clusters.length })
                : t("resource_table_filtered_count", { shown: filteredClusters.length, total: clusters.length })
        }}
        rows={filteredClusters}
        storageKey="syrus.admin.kubernetes_clusters.columns"
      />
    </div>
  )
}

function clusterFilterSchema(t: ReturnType<typeof useT>["t"]): FilterSchemaField[] {
  return [
    {
      bucket: "text",
      expansions: { placeholder: t("cluster_filter_placeholder") },
      field: CLUSTER_SEARCH_FIELD,
      free_text_search: true,
      label: t("cluster_filter_query"),
      operators: ["contains"]
    },
    { field: "label", label: t("col_label"), bucket: "text", operators: ["contains", "is", "is_not"] },
    { field: "api_server_url", label: t("col_api_server_url"), bucket: "text", operators: ["contains", "is", "is_not"] },
    {
      field: "credential_kind",
      label: t("col_credential_kind"),
      bucket: "text",
      operators: ["is", "is_not"],
      values: [
        { value: "token", label: t("credential_kind_token") },
        { value: "client_cert", label: t("credential_kind_client_cert") },
        { value: "oidc", label: t("credential_kind_oidc") },
        { value: "none", label: t("credential_kind_none") }
      ]
    },
    {
      field: "agentic_access_enabled",
      label: t("col_agentic_access"),
      bucket: "text",
      operators: ["is"],
      values: [
        { value: "true", label: t("agentic_enabled") },
        { value: "false", label: t("agentic_disabled") }
      ]
    },
    {
      field: "allow_writes",
      label: t("col_allow_writes"),
      bucket: "text",
      operators: ["is"],
      values: [
        { value: "true", label: t("allow_writes_enabled") },
        { value: "false", label: t("allow_writes_disabled") }
      ]
    },
    {
      field: "insecure_skip_tls_verify",
      label: t("col_insecure_skip_tls_verify"),
      bucket: "text",
      operators: ["is"],
      values: [
        { value: "true", label: t("insecure_enabled") },
        { value: "false", label: t("insecure_disabled") }
      ]
    },
    { field: "created_at", label: t("col_created_at"), bucket: "date", operators: ["before", "after", "between"] },
    { field: "updated_at", label: t("col_updated_at"), bucket: "date", operators: ["before", "after", "between"] }
  ]
}

function clusterFilterTreeFromSearch(search: string, legacyQuery: string): FilterTree {
  const encoded = new URLSearchParams(search).get("q")
  if (!encoded) return filterTreeFromPayload(legacyQuery ? { and: [{ field: CLUSTER_SEARCH_FIELD, op: "contains", value: legacyQuery }] } : null)
  try {
    const padded = `${encoded.replace(/-/g, "+").replace(/_/g, "/")}${"=".repeat((4 - (encoded.length % 4)) % 4)}`
    const bytes = Uint8Array.from(atob(padded), (character) => character.charCodeAt(0))
    const parsed = JSON.parse(new TextDecoder().decode(bytes)) as FilterTree
    return { and: topLevelNodes(parsed) }
  } catch {
    return { and: [] }
  }
}

function clusterMatchesFilterTree(cluster: KubernetesClusterRow, tree: FilterTree, t: ReturnType<typeof useT>["t"]): boolean {
  return topLevelNodes(tree).every((node) => clusterMatchesFilterNode(cluster, node, t))
}

function clusterMatchesFilterNode(cluster: KubernetesClusterRow, node: FilterNode, t: ReturnType<typeof useT>["t"]): boolean {
  if ("field" in node) return clusterMatchesFilter(cluster, node, t)
  if ("and" in node && Array.isArray(node.and)) return node.and.every((child) => clusterMatchesFilterNode(cluster, child, t))
  if ("or" in node && Array.isArray(node.or)) return node.or.some((child) => clusterMatchesFilterNode(cluster, child, t))
  if ("not" in node && node.not) return !clusterMatchesFilterNode(cluster, node.not, t)
  return true
}

function clusterMatchesFilter(cluster: KubernetesClusterRow, chip: FilterChip, t: ReturnType<typeof useT>["t"]) {
  if (chip.field === CLUSTER_SEARCH_FIELD) return clusterSearchText(cluster, t).includes(String(chip.value || "").toLowerCase())
  if (chip.field === "label") return matchesTextFilter(cluster.label, chip)
  if (chip.field === "api_server_url") return matchesTextFilter(cluster.api_server_url, chip)
  if (chip.field === "credential_kind") return matchesTextFilter(cluster.credential_kind || "none", chip)
  if (chip.field === "agentic_access_enabled") return matchesBooleanFilter(cluster.agentic_access_enabled, chip)
  if (chip.field === "allow_writes") return matchesBooleanFilter(cluster.allow_writes, chip)
  if (chip.field === "insecure_skip_tls_verify") return matchesBooleanFilter(cluster.insecure_skip_tls_verify, chip)
  if (chip.field === "created_at") return matchesDateFilter(cluster.created_at, chip)
  if (chip.field === "updated_at") return matchesDateFilter(cluster.updated_at, chip)
  return true
}

function clusterSearchText(cluster: KubernetesClusterRow, t: ReturnType<typeof useT>["t"]) {
  return [
    cluster.label,
    cluster.api_server_url,
    credentialLabel(cluster, t),
    cluster.agentic_access_enabled ? t("agentic_enabled") : t("agentic_disabled"),
    cluster.allow_writes ? t("allow_writes_enabled") : t("allow_writes_disabled"),
    cluster.insecure_skip_tls_verify ? t("insecure_enabled") : t("insecure_disabled")
  ]
    .join(" ")
    .toLowerCase()
}

function matchesTextFilter(value: string, chip: FilterChip) {
  const target = value.toLowerCase()
  const expected = String(chip.value || "").toLowerCase()
  if (chip.op === "is") return target === expected
  if (chip.op === "is_not") return target !== expected
  return target.includes(expected)
}

function matchesBooleanFilter(value: boolean, chip: FilterChip) {
  return value === (chip.value === true || chip.value === "true")
}

function matchesDateFilter(value: string, chip: FilterChip) {
  const time = Date.parse(value)
  if (Number.isNaN(time)) return false
  if (chip.op === "before") return time < Date.parse(String(chip.value || ""))
  if (chip.op === "after") return time > Date.parse(String(chip.value || ""))
  if (chip.op === "between" && Array.isArray(chip.value)) {
    const [start, end] = chip.value.map((part) => Date.parse(String(part || "")))
    return (Number.isNaN(start) || time >= start) && (Number.isNaN(end) || time <= end)
  }
  return true
}

function topLevelNodes(tree: FilterTree): FilterNode[] {
  return tree && Array.isArray(tree.and) ? tree.and : []
}

function clusterColumns({
  onBrowse,
  onEdit,
  onNotice,
  t
}: {
  onBrowse: (cluster: KubernetesClusterRow) => void
  onEdit: (cluster: KubernetesClusterRow) => void
  onNotice: (message: string | null) => void
  t: ReturnType<typeof useT>["t"]
}): Array<AdminEventLogTableColumn<KubernetesClusterRow>> {
  return [
    {
      key: "label",
      header: t("col_label"),
      className: "font-medium text-gray-900 dark:text-gray-100",
      render: (cluster) => cluster.label,
      sort: "label",
      sortValue: (cluster) => cluster.label
    },
    {
      key: "api_server_url",
      header: t("col_api_server_url"),
      className: "font-mono text-gray-700 dark:text-gray-300",
      render: (cluster) => cluster.api_server_url,
      sort: "api_server_url",
      sortValue: (cluster) => cluster.api_server_url
    },
    {
      key: "credential_kind",
      header: t("col_credential_kind"),
      className: "text-gray-700 dark:text-gray-300",
      render: (cluster) => credentialLabel(cluster, t),
      sort: "credential_kind",
      sortValue: (cluster) => credentialLabel(cluster, t)
    },
    {
      key: "credential_health",
      header: t("col_credential_health"),
      render: (cluster) => (
        <div title={cluster.credential_refresh_error || undefined}>
          <StatusBadge tone={credentialHealthTone(cluster.credential_health)}>{t(`credential_health_${cluster.credential_health}`)}</StatusBadge>
          {cluster.credential_expires_at ? (
            <div className="mt-1 text-xs text-text-muted">{t("credential_expires", { date: new Date(cluster.credential_expires_at).toLocaleString() })}</div>
          ) : null}
        </div>
      ),
      sort: "credential_health",
      sortValue: (cluster) => cluster.credential_health
    },
    {
      key: "agentic_access",
      header: t("col_agentic_access"),
      render: (cluster) => (
        <StatusBadge tone={cluster.agentic_access_enabled ? "success" : "neutral"}>
          {cluster.agentic_access_enabled ? t("agentic_enabled") : t("agentic_disabled")}
        </StatusBadge>
      ),
      sort: "agentic_access",
      sortValue: (cluster) => Number(cluster.agentic_access_enabled)
    },
    {
      key: "allow_writes",
      header: t("col_allow_writes"),
      render: (cluster) => (
        <StatusBadge tone={cluster.allow_writes ? "warning" : "neutral"}>
          {cluster.allow_writes ? t("allow_writes_enabled") : t("allow_writes_disabled")}
        </StatusBadge>
      ),
      sort: "allow_writes",
      sortValue: (cluster) => Number(cluster.allow_writes)
    },
    {
      key: "insecure_skip_tls_verify",
      header: t("col_insecure_skip_tls_verify"),
      render: (cluster) => (
        <StatusBadge tone={cluster.insecure_skip_tls_verify ? "warning" : "neutral"}>
          {cluster.insecure_skip_tls_verify ? t("insecure_enabled") : t("insecure_disabled")}
        </StatusBadge>
      ),
      sort: "insecure_skip_tls_verify",
      sortValue: (cluster) => Number(cluster.insecure_skip_tls_verify)
    },
    {
      key: "created_at",
      header: t("col_created_at"),
      defaultVisible: false,
      render: (cluster) => new Date(cluster.created_at).toLocaleString(),
      sort: "created_at",
      sortValue: (cluster) => cluster.created_at
    },
    {
      key: "updated_at",
      header: t("col_updated_at"),
      defaultVisible: false,
      render: (cluster) => new Date(cluster.updated_at).toLocaleString(),
      sort: "updated_at",
      sortValue: (cluster) => cluster.updated_at
    },
    {
      key: "actions",
      header: <span className="sr-only">{t("col_actions")}</span>,
      label: t("col_actions"),
      pin: "end",
      render: (cluster) => <ClusterActions cluster={cluster} onBrowse={() => onBrowse(cluster)} onEdit={() => onEdit(cluster)} onNotice={onNotice} />,
      required: true
    }
  ]
}

function credentialLabel(cluster: KubernetesClusterRow, t: ReturnType<typeof useT>["t"]) {
  if (cluster.credential_kind === "token") return t("credential_kind_token")
  if (cluster.credential_kind === "client_cert") return t("credential_kind_client_cert")
  if (cluster.credential_kind === "oidc") return t("credential_kind_oidc")
  return t("credential_kind_none")
}

function credentialHealthTone(health: KubernetesClusterRow["credential_health"]): "success" | "warning" | "error" | "neutral" {
  if (health === "healthy") return "success"
  if (health === "expiring") return "warning"
  if (health === "expired" || health === "failed" || health === "operator_action_required") return "error"
  return "neutral"
}

function ClusterActions({
  guard,
  cluster,
  onBrowse,
  onEdit,
  onNotice
}: {
  guard?: URLSearchParams
  cluster: KubernetesClusterRow
  onBrowse: () => void
  onEdit: () => void
  onNotice: (message: string | null) => void
}) {
  const { t } = useT("k8s_cluster")
  const { confirm, dialog } = useConfirm()
  const queryClient = useQueryClient()
  const destroy = useMutation({
    mutationFn: () => deleteKubernetesCluster(cluster.id, guard),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey })
      onNotice(t("deleted_notice", { label: cluster.label }))
    }
  })

  return (
    <div>
      <div className="flex flex-wrap items-start justify-end gap-2">
        {guard ? (
          <Button onClick={onBrowse}>{t("back_to_clusters")}</Button>
        ) : (
          <>
            <Button onClick={onBrowse} type="button" variant="primary">
              {t("browse_button")}
            </Button>
            <TestButton onTest={() => testKubernetesCluster(cluster.id)} />
            <Button onClick={onEdit} type="button" variant="secondary">
              {t("edit_button")}
            </Button>
          </>
        )}
        <Button
          disabled={destroy.isPending}
          onClick={async () => {
            if (await confirm({ message: t("confirm_delete", { label: cluster.label }), destructive: true })) {
              onNotice(null)
              destroy.mutate()
            }
          }}
          type="button"
          variant="danger"
        >
          {destroy.isPending ? t("deleting") : t("delete_button")}
        </Button>
      </div>
      {destroy.isError ? (
        <p className="mt-2 text-right text-xs text-danger-text" role="alert">
          {errorMessage(destroy.error, t("delete_error_fallback"))}
        </p>
      ) : null}
      {dialog}
    </div>
  )
}

function ClusterFieldsGrid({
  idPrefix,
  kubeconfigHint,
  kubeconfigRequired,
  onChange,
  values,
  scopeOptions
}: {
  idPrefix: string
  kubeconfigHint?: string
  kubeconfigRequired?: boolean
  onChange: (values: KubernetesClusterInput) => void
  values: KubernetesClusterInput
  scopeOptions: CredentialScopeOptions
}) {
  const { t } = useT("k8s_cluster")

  function set<K extends keyof KubernetesClusterInput>(key: K, value: KubernetesClusterInput[K]) {
    onChange({ ...values, [key]: value })
  }

  return (
    <div className="grid gap-3">
      <Form.Field controlId={`${idPrefix}-label`}>
        <Form.Label>{t("field_label")}</Form.Label>
        <Form.Input onChange={(event) => set("label", event.target.value)} required type="text" value={values.label} />
      </Form.Field>
      <Form.Field controlId={`${idPrefix}-kubeconfig`}>
        <Form.Label>{t("field_kubeconfig")}</Form.Label>
        <Form.Textarea
          className="font-mono text-xs"
          onChange={(event) => set("kubeconfig", event.target.value)}
          placeholder={t("field_kubeconfig_placeholder")}
          required={kubeconfigRequired}
          rows={6}
          value={values.kubeconfig ?? ""}
        />
        {kubeconfigHint ? <Form.HelpText>{kubeconfigHint}</Form.HelpText> : null}
      </Form.Field>
      <Form.Field controlId={`${idPrefix}-credential-scope`}>
        <Form.Label>{t("field_credential_scope")}</Form.Label>
        <Form.Select
          onChange={(event) =>
            onChange({
              ...values,
              credential_scope_type: event.target.value as KubernetesClusterInput["credential_scope_type"],
              credential_scope_id: undefined
            })
          }
          value={values.credential_scope_type}
        >
          {scopeOptions.scopes.map((scope) => (
            <option key={scope.value} value={scope.value}>
              {scope.label}
            </option>
          ))}
        </Form.Select>
        <Form.HelpText>{t("field_credential_scope_hint")}</Form.HelpText>
      </Form.Field>
      {values.credential_scope_type !== "instance" ? (
        <Form.Field controlId={`${idPrefix}-credential-scope-target`}>
          <Form.Label>{t("field_credential_scope_target")}</Form.Label>
          <Form.Select
            onChange={(event) => set("credential_scope_id", Number(event.target.value))}
            required={values.credential_scope_type !== "user"}
            value={values.credential_scope_id || ""}
          >
            <option value="">{t("field_credential_scope_target_default")}</option>
            {(values.credential_scope_type === "user"
              ? scopeOptions.users
              : values.credential_scope_type === "repository"
                ? scopeOptions.repositories
                : scopeOptions.teams
            ).map((target) => (
              <option key={target.id} value={target.id}>
                {target.label}
              </option>
            ))}
          </Form.Select>
        </Form.Field>
      ) : null}
      <Form.Field controlId={`${idPrefix}-agentic-access`}>
        <Form.Checkbox
          checked={values.agentic_access_enabled}
          className="mt-0.5"
          label={t("field_agentic_access")}
          onChange={(event) => set("agentic_access_enabled", event.target.checked)}
        />
        <Form.HelpText>{t("field_agentic_access_hint")}</Form.HelpText>
      </Form.Field>
      <Form.Field controlId={`${idPrefix}-allow-writes`}>
        <Form.Checkbox
          checked={values.allow_writes}
          className="mt-0.5"
          label={t("field_allow_writes")}
          onChange={(event) => set("allow_writes", event.target.checked)}
        />
        <Form.HelpText>{t("field_allow_writes_hint")}</Form.HelpText>
      </Form.Field>
      <Form.Field controlId={`${idPrefix}-insecure`}>
        <Form.Checkbox
          checked={values.insecure_skip_tls_verify}
          className="mt-0.5"
          label={t("field_insecure_skip_tls_verify")}
          onChange={(event) => set("insecure_skip_tls_verify", event.target.checked)}
        />
        <Form.HelpText>{t("field_insecure_skip_tls_verify_hint")}</Form.HelpText>
      </Form.Field>
    </div>
  )
}

function TestButton({ onTest }: { onTest: () => Promise<KubernetesClusterTestResult> }) {
  const { t } = useT("k8s_cluster")
  const test = useMutation({ mutationFn: onTest })

  return (
    <div className="flex flex-col items-start gap-1">
      <Button disabled={test.isPending} onClick={() => test.mutate()} type="button" variant="secondary">
        {test.isPending ? t("testing") : t("test_button")}
      </Button>
      {test.isSuccess ? (
        test.data.success ? (
          <p className="text-xs text-emerald-700 dark:text-emerald-300">{t("test_success")}</p>
        ) : (
          <p className="text-xs text-danger-text">{t("test_failure", { error: test.data.error || "" })}</p>
        )
      ) : null}
      {test.isError ? <p className="text-xs text-danger-text">{errorMessage(test.error, t("test_error_fallback"))}</p> : null}
    </div>
  )
}

export default KubernetesClusters
