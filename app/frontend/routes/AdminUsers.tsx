import { useAdminTarget } from "../actions/useAdminTarget"
import { RelativeTimestamp } from "../components/RelativeTimestamp"
import { routePrefix } from "../lib/routing"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import type { ReactNode } from "react"
import { Link, useLocation, useNavigate, useParams } from "react-router-dom"
import { ApiError } from "../api/client"
import { AdminFiltersLayout } from "../components/AdminFiltersLayout"
import { AdminEventLogTable, type AdminEventLogTableColumn } from "../components/AdminEventLogPanel"
import { AdminSmartFolderNav } from "../components/AdminSmartFolderNav"
import { SmartFolderFilterBar } from "../components/SmartFolderFilterBar"
import { ProviderAvailabilityWarning } from "../components/ProviderAvailabilityWarning"
import { Select } from "../components/Select"
import { MutationError } from "../components/MutationError"
import { linkFromSearch } from "../components/filterBar/helpers"
import { DataTable, Page } from "../components/ui"
import {
  fetchAdminUser,
  fetchAdminUsers,
  pauseUserScheduling,
  updateAdminUserRole,
  unpauseUserScheduling,
  type AdminUsersPayload,
  type AdminUserDetail,
  type AdminUserRow
} from "../api/adminUsers"
import { useT } from "../hooks/useT"
import { usePageTitle } from "../hooks/usePageTitle"

export function AdminUsersIndex() {
  const { t } = useT("admin")
  usePageTitle(t("page_title_users"))
  const location = useLocation()
  const navigate = useNavigate()
  const queryClient = useQueryClient()
  const prefix = routePrefix(location.pathname)
  const basePath = location.pathname.startsWith("/app-shell") ? "/app-shell/admin/users" : "/admin/users"
  const users = useQuery({
    queryKey: ["admin", "users", location.search],
    queryFn: () => fetchAdminUsers(location.search)
  })
  const activeFolderLabel = users.data?.smart_folders.find((folder) => folder.id === users.data.active_smart_folder_id)?.name ?? t("users.all_users")

  return (
    <Page.Root aria-label={t("users.aria_index")} gutter="responsive" size="wide">
      <Page.Header className="border-b border-gray-200 dark:border-gray-700 pb-4">
        <Page.HeadingGroup>
          <p className="text-xs font-medium uppercase text-gray-500 dark:text-gray-400">{t("section_label")}</p>
          <Page.Title className="mt-1">{t("users.heading")}</Page.Title>
        </Page.HeadingGroup>
      </Page.Header>

      {users.isPending ? <PanelMessage>{t("users.loading")}</PanelMessage> : null}
      {users.isError ? <UsersError error={users.error} /> : null}
      {users.isSuccess ? (
        <AdminFiltersLayout
          filterBar={
            <SmartFolderFilterBar
              activeSmartFolderId={users.data.active_smart_folder_id}
              filter={users.data.filter}
              filterSchema={users.data.controls.filter_schema}
              buildLink={linkFromSearch}
              legacyFilterKeys={adminUserLegacyFilterKeys}
              pathname={location.pathname}
              search={location.search}
              smartFolders={users.data.smart_folders}
            />
          }
          mobileSummaryLabel={activeFolderLabel}
          smartFolders={
            <AdminSmartFolderNav
              activeFolderId={users.data.active_smart_folder_id}
              allLabel={t("users.all_users")}
              allPath={basePath}
              ariaLabel="Admin user smart folders"
              currentFilter={users.data.filter}
              folders={users.data.smart_folders}
              heading={t("users.smart_folders")}
              onMutationSuccess={() => {
                void queryClient.invalidateQueries({ queryKey: ["admin", "users"] })
              }}
              prefix={prefix}
              search={location.search}
              subjectType="admin_user"
            />
          }
        >
          <UsersTable
            basePath={basePath}
            onNavigate={(params) => navigate(`${location.pathname}?${params.toString()}`)}
            payload={users.data}
            search={location.search}
          />
        </AdminFiltersLayout>
      ) : null}
    </Page.Root>
  )
}

const adminUserLegacyFilterKeys = ["email", "admin", "has_github_token", "has_claude_token", "has_codex_token", "gh_rate"]

export function AdminUserDetailRoute() {
  const { t } = useT("admin")
  const params = useParams()
  const id = params.id || ""
  const location = useLocation()
  const basePath = location.pathname.startsWith("/app-shell") ? "/app-shell/admin/users" : "/admin/users"
  const user = useQuery({
    queryKey: ["admin", "users", id],
    queryFn: () => fetchAdminUser(id),
    enabled: id.length > 0
  })
  useAdminTarget("user", user.data)

  return (
    <Page.Root aria-label={t("users.aria_detail")} gutter="responsive">
      <Page.Header className="block border-b border-gray-200 dark:border-gray-700 pb-4">
        <Link className="text-sm text-brand dark:text-brand-emphasis underline hover:no-underline" to={basePath}>
          {t("users.heading")}
        </Link>
        <Page.Title className="mt-2">{user.data?.display_name || `User #${id}`}</Page.Title>
      </Page.Header>

      {user.isPending ? <PanelMessage>{t("users.loading_user")}</PanelMessage> : null}
      {user.isError ? <UsersError error={user.error} /> : null}
      {user.isSuccess ? <UserDetail user={user.data} /> : null}
    </Page.Root>
  )
}

const USERS_VISIBLE_COLUMNS_STORAGE_KEY = "syrus.admin.users.visible_columns"

function buildUsersColumns({ basePath, t }: { basePath: string; t: (key: string) => string }): Array<AdminEventLogTableColumn<AdminUserRow>> {
  return [
    {
      key: "user",
      header: t("users.col_user"),
      required: true,
      sort: "email",
      render: (user) => (
        <>
          <Link className="text-brand dark:text-brand-emphasis underline hover:no-underline" to={`${basePath}/${user.id}`}>
            {user.display_name}
          </Link>
          {user.display_name !== user.email_address ? <div className="text-xs text-gray-500 dark:text-gray-400">{user.email_address}</div> : null}
        </>
      )
    },
    { key: "github", header: t("users.col_github"), sort: "github", render: (user) => (user.github_handle ? `@${user.github_handle}` : "-") },
    { key: "admin", header: t("users.col_admin"), sort: "admin", render: (user) => (user.admin ? t("users.yes") : "-") },
    { key: "role", header: t("users.col_role"), sort: "role", render: (user) => roleLabel(user.role) },
    { key: "agent", header: t("users.col_agent"), sort: "agent", render: (user) => user.agent_provider },
    { key: "chat_provider", header: t("users.col_chat_provider"), render: (user) => user.chat_provider || "-" },
    { key: "auth_mode", header: t("users.col_auth_mode"), render: (user) => user.codex_auth_mode },
    {
      key: "scheduling",
      header: t("users.col_scheduling"),
      sort: "scheduling",
      render: (user) => (user.scheduling_paused ? t("users.scheduling_paused") : t("users.scheduling_active"))
    },
    { key: "tokens", header: t("users.col_tokens"), className: "font-mono text-xs", render: (user) => tokenSummary(user) },
    { key: "needs_attention", header: t("users.col_attention"), required: true, render: (user) => (user.needs_attention ? t("users.yes") : "-") },
    { key: "api_token", header: t("users.col_api_token"), render: (user) => (user.has_api_token ? t("users.yes") : "-") },
    { key: "gh_token", header: t("users.col_github_token"), render: (user) => (user.has_github_token ? t("users.yes") : "-") },
    { key: "claude_token", header: t("users.col_claude_token"), render: (user) => (user.has_claude_token ? t("users.yes") : "-") },
    { key: "codex_token", header: t("users.col_codex_token"), render: (user) => (user.has_codex_token ? t("users.yes") : "-") },
    { key: "muse_token", header: t("users.col_muse_token"), render: (user) => (user.has_muse_token ? t("users.yes") : "-") },
    { key: "gh_api", header: t("users.col_gh_api"), render: (user) => (user.github_api_blocked ? t("users.blocked") : t("users.ok")) },
    {
      key: "gh_api_blocked_at",
      header: t("users.col_gh_api_blocked_at"),
      render: (user) => <RelativeTimestamp value={user.github_api_blocked_at} />
    },
    {
      key: "gh_api_blocked_reason",
      header: t("users.col_gh_api_blocked_reason"),
      className: "max-w-sm truncate",
      render: (user) => <span title={user.github_api_blocked_reason || undefined}>{user.github_api_blocked_reason || "-"}</span>
    },
    { key: "gh_rate", header: t("users.col_gh_rate"), render: (user) => rateLimitLabel(user) },
    { key: "created_at", header: t("users.col_created_at"), sort: "created_at", render: (user) => <RelativeTimestamp value={user.created_at} /> },
    { key: "updated_at", header: t("users.col_updated_at"), sort: "updated_at", render: (user) => <RelativeTimestamp value={user.updated_at} /> }
  ]
}

function UsersTable({
  basePath,
  onNavigate,
  payload,
  search
}: {
  basePath: string
  onNavigate: (params: URLSearchParams) => void
  payload: { count: number; pagination: AdminUsersPayload["pagination"]; sort: AdminUsersPayload["sort"]; users: AdminUserRow[] }
  search: string
}) {
  const { t } = useT("admin")
  const columns = buildUsersColumns({ basePath, t })
  const users = payload.users

  if (users.length === 0) return <PanelMessage>{t("users.no_match")}</PanelMessage>

  return (
    <AdminEventLogTable
      columns={columns}
      defaultSort={payload.sort}
      getRowKey={(user) => user.id}
      onNavigate={onNavigate}
      panel={usersTablePanel(t, payload.pagination, onNavigate, search)}
      rows={users}
      search={search}
      storageKey={USERS_VISIBLE_COLUMNS_STORAGE_KEY}
      tableClassName="min-w-[72rem] table-auto divide-y divide-border text-sm"
    />
  )
}

function usersTablePanel(
  t: (key: string, options?: Record<string, number>) => string,
  pagination: AdminUsersPayload["pagination"],
  onNavigate: (params: URLSearchParams) => void,
  search: string
) {
  return {
    pagination: {
      ariaLabel: t("users.pagination_aria"),
      label: t("users.page_of", { page: pagination.page, total: pagination.total_pages }),
      nextLabel: t("users.next"),
      onNavigate,
      pagination,
      previousLabel: t("users.previous"),
      search
    },
    summary: t("users.showing", { first: pagination.first_item, last: pagination.last_item, total: pagination.total })
  }
}

function UserDetail({ user }: { user: AdminUserDetail }) {
  const { t } = useT("admin")
  return (
    <>
      <section className="grid gap-4 md:grid-cols-2">
        <InfoPanel title={t("users.identity")}>
          <Info label={t("users.info_email")} value={user.email_address} />
          <Info label={t("users.info_github")} value={user.github_handle ? `@${user.github_handle}` : "-"} />
          <Info label={t("users.info_admin")} value={user.admin ? t("users.yes") : t("users.no")} />
          <Info label={t("users.info_role")} value={<RoleOverride user={user} />} />
          <Info label={t("users.info_github_api_blocked")} value={user.github_api_blocked ? user.github_api_blocked_reason || t("users.yes") : t("users.no")} />
          <Info label={t("users.info_created")} value={<RelativeTimestamp value={user.created_at} />} />
          <Info
            label={t("users.info_sign_in_identities")}
            value={user.sign_in_identities.map((identity) => `${identity.provider}: ${identity.name || identity.email || identity.subject}`).join(", ") || "-"}
          />
        </InfoPanel>
        <InfoPanel title={t("users.agent_tokens")}>
          <Info label={t("users.info_agent_provider")} value={user.agent_provider} />
          <Info label={t("users.info_codex_auth_mode")} value={user.codex_auth_mode} />
          <Info label={t("users.info_max_turns")} value={String(user.agent_max_turns)} />
          <Info label={t("users.info_tokens")} value={tokenSummary(user)} />
          <Info label={t("users.info_provider_availability")} value={<ProviderAvailabilitySummary user={user} />} />
          <Info label={t("users.info_attention")} value={<CredentialAttention user={user} />} />
          <Info label={t("users.info_gh_rate")} value={rateLimitLabel(user)} />
        </InfoPanel>
      </section>

      <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
        <h2 className="text-sm font-semibold uppercase text-gray-500 dark:text-gray-400">{t("users.scheduling")}</h2>
        <div className="mt-3 flex items-center gap-4">
          <span className="text-sm text-gray-700 dark:text-gray-200">
            {t("users.status_prefix")}
            <strong>{user.scheduling_paused ? t("users.scheduling_paused") : t("users.scheduling_active")}</strong>
          </span>
          <SchedulingButton user={user} />
        </div>
      </section>

      <RecentTable
        title={t("users.recent_jobs")}
        rows={user.recent_jobs.map((job) => [`#${job.id}`, job.state, job.kind, <RelativeTimestamp value={job.created_at} />])}
      />
      <RecentTable
        title={t("users.recent_runs")}
        rows={user.recent_runs.map((run) => [`#${run.id}`, run.state, run.trigger_kind, <RelativeTimestamp value={run.started_at} />])}
      />
    </>
  )
}

function RoleOverride({ user }: { user: AdminUserDetail }) {
  const { t } = useT("admin")
  const queryClient = useQueryClient()
  const mutation = useMutation({
    mutationFn: (role: string) => updateAdminUserRole(user.id, role),
    onSuccess: (updated) => {
      queryClient.setQueryData(["admin", "users", String(user.id)], updated)
      void queryClient.invalidateQueries({ queryKey: ["admin", "users"] })
    },
    onError: () => queryClient.invalidateQueries({ queryKey: ["admin", "users"] })
  })

  return (
    <div>
      <Select
        aria-label={t("users.aria_role")}
        disabled={mutation.isPending}
        fullWidth={false}
        onChange={(event) => mutation.mutate(event.target.value)}
        value={mutation.data?.role || user.role}
      >
        <option value="developer">{roleLabel("developer")}</option>
        <option value="product_owner">{roleLabel("product_owner")}</option>
      </Select>
      {mutation.isError ? <MutationError error={mutation.error} fallback={t("users.mutation_error")} /> : null}
    </div>
  )
}

function ProviderAvailabilitySummary({ user }: { user: AdminUserRow }) {
  const entries = Object.entries(user.provider_availability || {})
  if (entries.length === 0) return <span>-</span>

  return (
    <span className="flex flex-wrap gap-1">
      {entries.map(([provider, availability]) => (
        <span
          className="inline-flex items-center gap-1 rounded border border-gray-200 bg-gray-50 px-1.5 py-0.5 text-xs text-gray-700 dark:border-gray-700 dark:bg-gray-950 dark:text-gray-200"
          key={provider}
        >
          <span>{availability?.label || provider}</span>
          <span className="font-mono text-gray-500 dark:text-gray-400">{availability?.state || "unknown"}</span>
          <ProviderAvailabilityWarning availability={availability} />
        </span>
      ))}
    </span>
  )
}

function CredentialAttention({ user }: { user: AdminUserRow }) {
  const { t } = useT("admin")
  const attention = user.credential_attention
  if (!attention) return <span>-</span>

  return (
    <span className="inline-flex max-w-xs flex-col gap-0.5 text-xs text-red-700 dark:text-red-300" title={attention.message}>
      <span>
        {attention.provider_label} {t("users.auth_error")}
      </span>
      <span className="font-mono text-red-600 dark:text-red-400">{attention.blocked_work_units_count} blocked</span>
    </span>
  )
}

const schedulingButtonClassName = [
  "rounded bg-gray-900 px-3 py-1.5 text-sm font-medium text-white hover:bg-gray-700 disabled:cursor-not-allowed disabled:bg-gray-400",
  "dark:bg-gray-100 dark:text-gray-900 dark:hover:bg-gray-200"
].join(" ")

function SchedulingButton({ user }: { user: AdminUserDetail }) {
  const { t } = useT("admin")
  const queryClient = useQueryClient()
  const mutation = useMutation({
    mutationFn: () => (user.scheduling_paused ? unpauseUserScheduling(user.id) : pauseUserScheduling(user.id)),
    onSuccess: (updated) => {
      queryClient.setQueryData(["admin", "users", String(user.id)], updated)
      void queryClient.invalidateQueries({ queryKey: ["admin", "users"] })
    },
    onError: () => queryClient.invalidateQueries({ queryKey: ["admin", "users"] })
  })

  return (
    <div>
      <button className={schedulingButtonClassName} disabled={mutation.isPending} onClick={() => mutation.mutate()} type="button">
        {mutation.isPending ? t("users.saving") : user.scheduling_paused ? t("users.resume_scheduling") : t("users.pause_scheduling")}
      </button>
      {mutation.isError ? <MutationError error={mutation.error} fallback={t("users.mutation_error")} /> : null}
    </div>
  )
}

function InfoPanel({ title, children }: { title: string; children: ReactNode }) {
  return (
    <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
      <h2 className="text-sm font-semibold uppercase text-gray-500 dark:text-gray-400">{title}</h2>
      <dl className="mt-3 space-y-2 text-sm">{children}</dl>
    </section>
  )
}

function Info({ label, value }: { label: string; value: ReactNode }) {
  return (
    <div className="flex justify-between gap-4">
      <dt className="text-gray-600 dark:text-gray-300">{label}</dt>
      <dd className="text-right text-gray-900 dark:text-gray-100">{value}</dd>
    </div>
  )
}

// Left off the shared column-config primitive: this is a generic headerless
// mini-list (each caller supplies its own ad hoc `ReactNode[]` cell tuple
// with no column identity/labels to build a DataTableColumnDef from), used
// only for small "recent jobs"/"recent runs" summaries on the user detail
// page -- not a record grid with optional application columns to declutter.
function RecentTable({ title, rows }: { title: string; rows: ReactNode[][] }) {
  const { t } = useT("admin")
  return (
    <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900">
      <div className="border-b border-gray-200 dark:border-gray-700 px-4 py-2 text-sm font-semibold text-gray-700 dark:text-gray-200">{title}</div>
      {rows.length === 0 ? (
        <PanelMessage>{t("users.no_rows")}</PanelMessage>
      ) : (
        <DataTable.Root wrapperClassName="rounded-none border-0">
          <DataTable.Body>
            {rows.map((row, rowIndex) => (
              <DataTable.Row key={rowIndex}>
                {row.map((cell, cellIndex) => (
                  <DataTable.Cell key={cellIndex}>{cell}</DataTable.Cell>
                ))}
              </DataTable.Row>
            ))}
          </DataTable.Body>
        </DataTable.Root>
      )}
    </section>
  )
}

function UsersError({ error }: { error: Error }) {
  const { t } = useT("admin")
  const message = error instanceof ApiError ? error.message : t("users.error_load")

  return <PanelMessage tone="error">{message}</PanelMessage>
}

function PanelMessage({ children, tone = "muted" }: { children: ReactNode; tone?: "muted" | "error" }) {
  return <div className={`p-4 text-sm ${tone === "error" ? "text-red-700 dark:text-red-300" : "text-gray-600 dark:text-gray-300"}`}>{children}</div>
}

function tokenSummary(user: AdminUserRow) {
  const tokens = []
  if (user.has_github_token) tokens.push("gh")
  if (user.has_claude_token) tokens.push("claude")
  if (user.has_codex_token) tokens.push("codex")
  if (user.has_muse_token) tokens.push("muse")
  if (user.has_api_token) tokens.push("api")
  return tokens.length > 0 ? tokens.join(", ") : "-"
}

function rateLimitLabel(user: AdminUserRow) {
  const rate = user.github_rate_limit
  if (!rate) return "-"
  const percent = rate.percent == null ? null : Math.round(rate.percent * 100)
  return `${rate.remaining} / ${rate.limit}${percent == null ? "" : ` (${percent}%)`}`
}

function roleLabel(role: string | null | undefined) {
  if (!role) return "Developer"
  return role.replace(/_/g, " ").replace(/\b\w/g, (match) => match.toUpperCase())
}
