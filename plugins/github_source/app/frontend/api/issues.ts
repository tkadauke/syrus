import { getJson, postJson } from "@app/api/client"
import type { RepositoryDetailRecord } from "@app/api/repositories"
import type { FilterSchemaField } from "@app/components/FilterBar"

export type IssueFolder = "all" | "inbox" | "delegated" | "open" | "closed"

export const ISSUE_FOLDERS: IssueFolder[] = ["all", "inbox", "delegated", "open", "closed"]

export type RepositoryIssuesPayload = {
  action_account: number
  can_write: boolean
  message?: string | null
  error_message?: string | null
  repository: RepositoryDetailRecord
  folder: IssueFolder
  query: string | null
  filter: Record<string, unknown>
  filter_schema: FilterSchemaField[]
  untouched_preset: boolean
  sort: {
    column: string
    direction: "asc" | "desc"
  }
  issue_count: number
  page?: number
  per_page?: number
  total_pages?: number
  issues: RepositoryIssue[]
  folder_counts: Record<IssueFolder, number>
  folder_paths: Record<IssueFolder, string>
  paths: {
    github_issues_path: string
    app_close_issue_path: string
    app_delegate_issue_path: string
    app_bulk_issues_path: string
  }
}

export type RepositoryIssue = {
  action_target?: import("@app/pluginSdk").ActionTarget
  number: number
  title: string
  state: string
  html_url: string
  body_excerpt: string
  user_login: string | null
  created_at: string | null
  labels: Array<{
    name: string
    color: string
  }>
  delegated: boolean
  linked_pull_request: {
    number: number
    url: string
  } | null
}

// `filterParam` is the opaque FilterBar wire value (a base64-encoded filter
// tree, or "" when no filter is applied) taken verbatim from the `q` URL
// param -- see Filters::QueryParam on the backend. It is never decoded on
// the client; the server round-trips it back as `payload.filter`/`query`.
export type RepositoryIssuesMutationPayload = Pick<RepositoryIssuesPayload, "message" | "folder_counts"> & {
  changed_issues?: RepositoryIssue[]
  issues?: RepositoryIssue[]
}

export function fetchRepositoryIssues(id: string, folder: IssueFolder, filterParam: string, sort: { column: string; direction: "asc" | "desc" }, page = 1) {
  const params = new URLSearchParams({ folder })
  if (filterParam) params.set("q", filterParam)
  params.set("sort", sort.column)
  params.set("direction", sort.direction)
  if (page > 1) params.set("page", String(page))
  return getJson<RepositoryIssuesPayload>(`/api/v1/app/repositories/${id}/issues?${params}`)
}

export function closeRepositoryIssue(
  path: string,
  values: { issueNumber: number; folder: IssueFolder; filterParam: string; sort: { column: string; direction: "asc" | "desc" } }
) {
  return postJson<RepositoryIssuesMutationPayload>(path, {
    issue_number: values.issueNumber,
    folder: values.folder,
    ...(values.filterParam ? { q: values.filterParam } : {}),
    sort: values.sort.column,
    direction: values.sort.direction
  })
}

export function delegateRepositoryIssue(
  path: string,
  values: { issueNumber: number; folder: IssueFolder; filterParam: string; sort: { column: string; direction: "asc" | "desc" } }
) {
  return postJson<RepositoryIssuesMutationPayload>(path, {
    issue_number: values.issueNumber,
    folder: values.folder,
    ...(values.filterParam ? { q: values.filterParam } : {}),
    sort: values.sort.column,
    direction: values.sort.direction
  })
}

export function bulkRepositoryIssues(
  path: string,
  values: {
    issueNumbers: number[]
    account: number
    targets: import("@app/pluginSdk").ActionTarget[]
    triggerLabel: string
    bulkAction: "close" | "delegate"
    folder: IssueFolder
    filterParam: string
    sort: { column: string; direction: "asc" | "desc" }
  }
) {
  return postJson<RepositoryIssuesMutationPayload>(path, {
    issue_numbers: values.issueNumbers,
    account: values.account,
    action_targets: values.targets,
    trigger_label: values.triggerLabel,
    bulk_action: values.bulkAction,
    folder: values.folder,
    ...(values.filterParam ? { q: values.filterParam } : {}),
    sort: values.sort.column,
    direction: values.sort.direction
  })
}
