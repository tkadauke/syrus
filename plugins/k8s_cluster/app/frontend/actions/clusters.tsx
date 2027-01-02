import { GearIcon } from "@app/components/GearIcon"
import { postJson } from "@app/api/client"
import i18n from "@app/i18n"
import { actionAdapter, type ActionCommand, type ActionContext, type ActionInvocation, type ActionProvider } from "@app/pluginSdk"
import { testKubernetesCluster } from "../api/kubernetesClusters"

function resource({ current, focus }: ActionContext) {
  if (current?.type !== "cluster" || focus?.type !== "cluster_resource") return
  const [cluster, kind, namespace] = focus.revision.split("/")
  if (cluster !== current.id || !kind || namespace === undefined || !focus.id) return
  return { kind, namespace, name: focus.id }
}

type Selection = { namespace?: string; pod?: string; filter?: string }

function namespaceInput(input: unknown): Selection | null {
  if (!input || typeof input !== "object" || !("namespace" in input)) return null
  const namespace = input.namespace
  if (typeof namespace !== "string" || namespace.length > 63 || (namespace && !/^[a-z0-9]([-a-z0-9]*[a-z0-9])?$/.test(namespace))) return null
  return { namespace }
}

function podInput(input: unknown): Selection | null {
  const selection = namespaceInput(input)
  if (!selection?.namespace || !input || typeof input !== "object" || !("pod" in input)) return null
  const pod = input.pod
  if (typeof pod !== "string" || pod.length > 253 || !/^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$/.test(pod)) return null
  return { ...selection, pod }
}

function filterInput(input: unknown): Selection | null {
  if (!input || typeof input !== "object" || !("filter" in input) || typeof input.filter !== "string" || !input.filter.trim()) return null
  const scope = "namespace" in input ? namespaceInput(input) : {}
  return scope && { ...scope, filter: input.filter.trim() }
}

export default {
  source: "server",
  commands(context) {
    const t = i18n.getFixedT(null, "k8s_cluster", "commands")
    const target = context.current?.type === "cluster" ? "current" : "explicit"
    const base = (key: string, id: number) => ({ key, inventory: [id], label: t(key), group: t("group"), icon: GearIcon, aliases: [], eligible: () => true })
    function open(operation: string, tab?: string, input?: Selection) {
      return async ({ context, targets }: ActionInvocation) => {
        const cluster = targets[0]
        const params = new URLSearchParams({ operation, account: String(context.account) })
        if (operation !== "add") {
          if (cluster.type !== "cluster" || !/^[1-9]\d*$/.test(cluster.id)) return { status: "cancelled" } as const
          params.set("target", cluster.id)
          params.set("revision", cluster.revision)
        }
        if (tab) {
          const selected = resource(context)
          const focus = context.focus
          const currentNamespace = selected?.namespace || (focus?.type === "cluster_namespace" && focus.revision === cluster.id ? focus.id : "")
          if (operation !== "namespace" && currentNamespace && input?.namespace !== undefined && input.namespace !== currentNamespace)
            return { status: "cancelled" } as const
          if (input?.pod && selected?.kind === "pod" && selected.name !== input.pod)
            return { status: "cancelled" } as const
          const namespace = input?.namespace ?? currentNamespace
          params.set("tab", tab)
          if (namespace) params.set("namespace", namespace)
          if (input?.pod) params.set("pod", input.pod)
          if (input?.filter) params.set("filter", input.filter)
        }
        window.location.assign("/k8s_clusters" + (tab ? "/" + cluster.id : "") + "?" + params)
        return { status: "handoff" } as const
      }
    }
    function browse(key: string, id: number, tab: string, parse: (input: unknown) => Selection | null): ActionCommand {
      return {
        ...base(key, id),
        target,
        flow: "picker",
        prepare: actionAdapter(parse, async (request, input) => {
          if (!input) return { status: "cancelled" }
          return open(key, tab, input)(request)
        })
      }
    }
    return [
      { ...base("add", 584), target: "global", flow: "protected", handoff: open("add") },
      { ...base("edit", 585), target, flow: "protected", handoff: open("edit") },
      { ...base("remove", 586), target, flow: "protected", handoff: open("remove") },
      {
        ...base("test", 587),
        target,
        flow: "direct",
        prepare: actionAdapter(
          () => null,
          async ({ targets, context }) => {
            const cluster = targets[0]
            if (cluster.type !== "cluster" || !/^[1-9]\d*$/.test(cluster.id)) return { status: "cancelled" }
            const result = await testKubernetesCluster(Number(cluster.id), undefined, { account: context.account, revision: cluster.revision })
            if (!result.success) throw new Error(i18n.t("k8s_cluster:test_failure", { error: result.error || t("stale") }))
            return { status: "completed", message: i18n.t("k8s_cluster:test_success") }
          }
        )
      },
      browse("namespace", 588, "workloads", namespaceInput),
      browse("pods", 589, "workloads", filterInput),
      browse("logs", 590, "logs", podInput),
      browse("events", 591, "events", filterInput),
      {
        ...base("copy", 592),
        target: "focus",
        flow: "direct",
        eligible: (ctx) => !!resource(ctx),
        prepare: actionAdapter(
          () => null,
          async ({ context, signal }) => {
            const selected = resource(context)
            const { account, route, current, focus } = context
            const response = await postJson<{ failed: boolean; rows: { key: string; disabled: string | null }[] }>(
              "/api/v1/app/actions/discover",
              { provider: "k8s_cluster.clusters", account, route, current, focus, selection: [] },
              signal
            )
            if (!selected || signal.aborted || response.failed || !response.rows.some((row) => row.key === "copy" && !row.disabled))
              return { status: "cancelled", message: t("stale") }
            await navigator.clipboard.writeText(selected.name)
            return { status: "completed", message: t("copied") }
          }
        )
      }
    ]
  }
} satisfies ActionProvider
