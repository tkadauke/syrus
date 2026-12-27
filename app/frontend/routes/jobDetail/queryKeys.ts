// Job detail query keys, tab type, and payload merge helpers extracted from
// JobDetail.tsx.
//
// The TanStack Query key tuples for the job detail + workflows queries, the
// tab identifier, deriving them from an id/search, merging a workflows-page
// payload into the detail payload, and reading the active tab from the URL.
// Pure over the job API payload types; lifting the types here lets the many
// JobDetail components that take them move out of the 3k-line file.
import type { JobDetailPayload, JobWorkflowsPayload } from "../../api/jobs"

// The tabs JobDetailView itself knows how to render. Anything else selectable
// (e.g. "tests" or "coverage") is a plugin-contributed tab whose validity
// comes from the current payload's ui_tabs, not from a hardcoded list here.
export const CORE_JOB_TABS = ["summary", "review", "workflows", "conversation", "timeline", "target_graph", "attachments", "source"] as const
export type CoreJobTab = (typeof CORE_JOB_TABS)[number]
export type JobTab = CoreJobTab | (string & {})
export type JobDetailQueryKey = readonly ["jobs", string, "detail", string]
export type JobWorkflowsQueryKey = readonly ["jobs", string, "workflows", string]
export type JobWorkflowDetailQueryKey = readonly ["jobs", string, "workflow_detail", string]
export type JobTabQueryKey = readonly ["jobs", string, "tab", string]
export type JobPendingFeedbackQueryKey = readonly ["jobs", string, "pending_feedback"]
export type JobProviderRoutingQueryKey = readonly ["jobs", string, "provider_routing"]

export function jobDetailQueryKey(id: string | number, search: string): JobDetailQueryKey {
  return ["jobs", String(id), "detail", search] as const
}

export function jobWorkflowsQueryKey(id: string | number, search: string): JobWorkflowsQueryKey {
  return ["jobs", String(id), "workflows", search] as const
}

export function jobWorkflowDetailQueryKey(jobId: string | number, workflowId: string | number): JobWorkflowDetailQueryKey {
  return ["jobs", String(jobId), "workflow_detail", String(workflowId)] as const
}

export function jobTabQueryKey(jobId: string | number, tab: string): JobTabQueryKey {
  return ["jobs", String(jobId), "tab", tab] as const
}

export function jobPendingFeedbackQueryKey(jobId: string | number): JobPendingFeedbackQueryKey {
  return ["jobs", String(jobId), "pending_feedback"] as const
}

export function jobProviderRoutingQueryKey(jobId: string | number): JobProviderRoutingQueryKey {
  return ["jobs", String(jobId), "provider_routing"] as const
}

export function mergeJobWorkflowsPayload(
  payload: JobDetailPayload,
  workflows?: JobWorkflowsPayload,
  { workflowsCommandsAreFresher = true }: { workflowsCommandsAreFresher?: boolean } = {}
): JobDetailPayload {
  if (!workflows) return payload
  const legacyWorkflowActions = (workflows as Partial<JobDetailPayload>).actions
  const actions = { ...(workflowsCommandsAreFresher && legacyWorkflowActions ? legacyWorkflowActions : payload.actions) }
  if (payload.job.state === "approved" || payload.job.summary_state === "approved") {
    actions.can_approve = false
  }

  return {
    ...payload,
    workflows: workflows.workflows,
    active_affecting_workflows: workflows.active_affecting_workflows,
    workflows_pagination: workflows.workflows_pagination,
    ui_workflow_actions: workflows.ui_workflow_actions,
    actions,
    paths: payload.paths
  }
}

export function jobDetailSearch(search: string) {
  const current = new URLSearchParams(search)
  const next = new URLSearchParams()
  const workflowsPage = current.get("workflows_page")
  if (workflowsPage) next.set("workflows_page", workflowsPage)
  const value = next.toString()
  return value ? `?${value}` : ""
}

export function tabFromLocation(pathname: string, search: string, pluginTabKeys: readonly string[] = []): JobTab {
  if (pathname.endsWith("/source")) return "source"

  const value = new URLSearchParams(search).get("tab")
  if (!value) return "summary"

  return (CORE_JOB_TABS as readonly string[]).includes(value) || pluginTabKeys.includes(value) ? value : "summary"
}

// The branch-divergence banner links into the source tab with an explicit pair
// of refs so the operator can read the actual diff between the two candidates
// before choosing. Both SHAs are on the remote (the PR branch head, and the
// workflow's commit as a RunCheckpoint ref), so GitHub can compare them
// directly -- no workflow workspace is involved.
export function diffRefsFromLocation(search: string): { base: string; head: string } | null {
  const params = new URLSearchParams(search)
  const base = params.get("diff_base")
  const head = params.get("diff_head")
  if (!base || !head) return null
  return { base, head }
}
