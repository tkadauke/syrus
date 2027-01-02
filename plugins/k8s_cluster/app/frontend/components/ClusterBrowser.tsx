import { useActionPublisher } from "@app/pluginSdk"
import { useQuery } from "@tanstack/react-query"
import { useEffect, useState } from "react"
import { useLocation } from "react-router-dom"
import { Button } from "@app/components/Button"
import { PanelMessage } from "@app/components/PanelMessage"
import { Page } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { errorMessage } from "@app/lib/errorMessage"
import { targetId, type ClusterTarget, fetchKubernetesNamespaces } from "../api/kubernetesResources"
import { Dropdown } from "./Dropdown"
import { ConfigTab } from "./tabs/ConfigTab"
import { EventsTab } from "./tabs/EventsTab"
import { LiveTab } from "./tabs/LiveTab"
import { LogsTab } from "./tabs/LogsTab"
import { NodesTab } from "./tabs/NodesTab"
import { OverviewTab } from "./tabs/OverviewTab"
import { ServicesTab } from "./tabs/ServicesTab"
import { StorageTab } from "./tabs/StorageTab"
import { WorkloadsTab } from "./tabs/WorkloadsTab"

const ALL_NAMESPACES = ""

type ClusterTab = "overview" | "workloads" | "services" | "storage" | "config" | "nodes" | "events" | "logs" | "live"

const NAMESPACE_SCOPED_TABS: ClusterTab[] = ["workloads", "services", "storage", "config", "events", "logs"]

export function ClusterBrowser({ clusterId, label, onBack }: { clusterId: ClusterTarget; label: string; onBack: () => void }) {
  const { t } = useT("k8s_cluster")
  const location = useLocation()
  const initialContext = clusterBrowserContext(location.search)
  const [tab, setTab] = useState<ClusterTab>(initialContext.tab)
  const [namespace, setNamespace] = useState<string>(initialContext.namespace)

  useEffect(() => {
    setTab(initialContext.tab)
    setNamespace(initialContext.namespace)
  }, [initialContext.namespace, initialContext.tab])

  const tabOptions = [
    { value: "overview" as const, label: t("tab_overview") },
    { value: "workloads" as const, label: t("tab_workloads") },
    { value: "services" as const, label: t("tab_services") },
    { value: "storage" as const, label: t("tab_storage") },
    { value: "config" as const, label: t("tab_config") },
    { value: "nodes" as const, label: t("tab_nodes") },
    { value: "events" as const, label: t("tab_events") },
    { value: "logs" as const, label: t("tab_logs") },
    { value: "live" as const, label: t("tab_live") }
  ]

  const effectiveNamespace = namespace === ALL_NAMESPACES ? null : namespace

  return (
    <section className="flex h-full min-h-0 flex-col gap-4">
      <Page.Header className="shrink-0 items-center">
        <Page.HeadingGroup>
          <Page.Title>{t("browse_heading", { label })}</Page.Title>
          <Page.Description>{t("browse_description")}</Page.Description>
        </Page.HeadingGroup>
      </Page.Header>

      <Page.Nav className="flex shrink-0 flex-nowrap items-center gap-2">
        <NamespaceContext clusterId={clusterId} namespace={namespace} />
        <Dropdown ariaLabel={t("tab_switcher_label")} onChange={setTab} options={tabOptions} value={tab} />
        {NAMESPACE_SCOPED_TABS.includes(tab) ? <NamespacePicker clusterId={clusterId} namespace={namespace} onChange={setNamespace} /> : null}
        <Button className="ml-auto shrink-0" onClick={onBack} size="sm" variant="secondary">
          {t("back_to_clusters")}
        </Button>
      </Page.Nav>

      <div key={JSON.stringify(clusterId)} className="min-h-0 flex-1 overflow-y-auto">
        {tab === "overview" ? <OverviewTab clusterId={clusterId} /> : null}
        {tab === "workloads" ? <WorkloadsTab clusterId={clusterId} namespace={effectiveNamespace} /> : null}
        {tab === "services" ? <ServicesTab clusterId={clusterId} namespace={effectiveNamespace} /> : null}
        {tab === "storage" ? <StorageTab clusterId={clusterId} namespace={effectiveNamespace} /> : null}
        {tab === "config" ? <ConfigTab clusterId={clusterId} namespace={effectiveNamespace} /> : null}
        {tab === "nodes" ? <NodesTab clusterId={clusterId} /> : null}
        {tab === "events" ? <EventsTab clusterId={clusterId} namespace={effectiveNamespace} /> : null}
        {tab === "logs" ? (
          <LogsTab
            key={namespace}
            clusterId={clusterId}
            initialPod={namespace === initialContext.namespace ? initialContext.pod : null}
            namespace={effectiveNamespace}
          />
        ) : null}
        {tab === "live" ? <LiveTab clusterId={clusterId} /> : null}
      </div>
    </section>
  )
}

function clusterBrowserContext(search: string) {
  const params = new URLSearchParams(search)
  const requestedTab = params.get("tab")
  const tabs: ClusterTab[] = ["overview", "workloads", "services", "storage", "config", "nodes", "events", "logs", "live"]
  return {
    tab: tabs.includes(requestedTab as ClusterTab) ? (requestedTab as ClusterTab) : "overview",
    namespace: params.get("namespace") || ALL_NAMESPACES,
    pod: params.get("pod")
  }
}

function NamespaceContext({ clusterId, namespace }: { clusterId: ClusterTarget; namespace: string }) {
  useActionPublisher(namespace ? { focus: { type: "cluster_namespace", id: namespace, revision: String(targetId(clusterId)) } } : {})
  return null
}

function NamespacePicker({ clusterId, namespace, onChange }: { clusterId: ClusterTarget; namespace: string; onChange: (namespace: string) => void }) {
  const { t } = useT("k8s_cluster")
  const choose = new URLSearchParams(useLocation().search).get("operation") === "namespace"
  const namespaces = useQuery({
    queryKey: ["k8s_cluster", "namespaces", clusterId],
    queryFn: () => fetchKubernetesNamespaces(clusterId)
  })

  if (namespaces.isPending) return <PanelMessage>{t("namespace_loading")}</PanelMessage>
  if (namespaces.isError) return <PanelMessage tone="error">{errorMessage(namespaces.error, t("namespace_error_loading"))}</PanelMessage>

  const options = [{ value: ALL_NAMESPACES, label: t("all_namespaces") }, ...namespaces.data.namespaces.map((ns) => ({ value: ns.name, label: ns.name }))]

  return <Dropdown initialOpen={choose} ariaLabel={t("namespace_filter_label")} onChange={onChange} options={options} value={namespace} />
}
