import { postJson } from "@app/api/client"
import type { ActionTarget } from "@app/pluginSdk"
import { routePrefix } from "@app/lib/routing"

export const inventory = {
  message: 71,
  file: 334,
  related: 335,
  link: 336,
  unlink: 337,
  followUp: 338,
  connect: 339,
  promote: 340,
  upload: 341,
  download: 342,
  post: 343,
  respond: 344,
  manage: 345,
  attach: 346,
  propose: 347,
  reviewDecision: 348,
  draft: 349,
  request: 350,
  preferences: 351,
  copyId: 352,
  copyLink: 353,
  resolve: 354
} as const
export type Key = keyof typeof inventory
export type Workflow = { key: Key; account: number; current?: ActionTarget; focus?: ActionTarget }

export async function allowed({ account, key, current, focus }: Workflow, signal: AbortSignal) {
  const page = await postJson<{ failed: boolean; rows: { key: string; disabled: string | null }[] }>(
    "/api/v1/app/actions/discover",
    { provider: "incidents.response", account, current, focus, route: window.location.pathname, selection: [] },
    signal
  )
  return !signal.aborted && !page.failed && page.rows.some((row) => row.key === key && !row.disabled)
}

// Keep existing incident and chat drafts mounted during an owner form.
const hosts = new Set<(workflow: Workflow) => void>()
export function registerHost(open: (workflow: Workflow) => void) {
  hosts.add(open)
  return () => {
    hosts.delete(open)
  }
}
export function openWorkflow(workflow: Workflow) {
  const host = [...hosts].at(-1)
  if (host) return host(workflow)
  // Global and explicit actions also work outside an Incidents surface.
  const { key, account, current } = workflow
  const params = new URLSearchParams({ incidentAction: key, account: String(account) })
  if (current) {
    params.set("reference", current.id)
    params.set("revision", current.revision)
  }
  window.location.assign(routePrefix(window.location.pathname) + "/incidents?" + params)
}
