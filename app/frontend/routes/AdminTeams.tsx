import { Input } from "../components/Input"
import { Select } from "../components/Select"
import { Button } from "../components/Button"
import { SectionHeading } from "../components/Heading"
import { RelativeTimestamp } from "../components/RelativeTimestamp"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import type { FormEvent } from "react"
import { useMemo, useState } from "react"
import { Link, useLocation, useNavigate, useParams } from "react-router-dom"
import { ApiError } from "../api/client"
import { AdminDataTablePanel } from "../components/AdminEventLogPanel"
import { AdminFiltersLayout } from "../components/AdminFiltersLayout"
import { NoticeToast } from "../components/NoticeToast"
import { PanelMessage } from "../components/PanelMessage"
import { DataTable, Page, type DataTableSortDirection } from "../components/ui"
import {
  DataTableColumnCells,
  DataTableColumnHeaderRow,
  DataTableColumnMenu,
  useLocalStorageColumnPreferences,
  visibleColumns,
  type DataTableColumnDef
} from "../components/dataTable"
import { errorMessage } from "../lib/errorMessage"
import { useConfirm } from "../hooks/useConfirm"
import {
  addTeamMember,
  createAdminTeam,
  deleteAdminTeam,
  fetchAdminTeam,
  fetchAdminTeams,
  removeTeamMember,
  renameAdminTeam,
  updateTeamMemberRole,
  TEAM_MEMBERSHIP_ROLES,
  type AdminTeamDetailPayload,
  type AdminTeamsPayload,
  type AdminTeamRow,
  type TeamMembership,
  type TeamMembershipRole
} from "../api/adminTeams"
import { useT } from "../hooks/useT"
import { usePageTitle } from "../hooks/usePageTitle"
import { routePrefix, withRoutePrefix } from "../lib/routing"

export function AdminTeamsIndex() {
  const { t } = useT("admin")
  usePageTitle(t("page_title_teams"))
  const queryClient = useQueryClient()
  const [notice, setNotice] = useState<string | null>(null)
  const teams = useQuery({
    queryKey: ["admin", "teams"],
    queryFn: () => fetchAdminTeams()
  })

  const create = useMutation({
    mutationFn: (name: string) => createAdminTeam(name),
    onSettled: () => queryClient.invalidateQueries({ queryKey: ["admin", "plugin_pages"] }),
    onSuccess: (payload) => {
      if (payload.team) {
        queryClient.setQueryData<AdminTeamsPayload>(["admin", "teams"], (current) =>
          current ? { ...current, teams: [...current.teams, payload.team!] } : current
        )
      }
      setNotice(payload.message || null)
    }
  })

  return (
    <Page.Root aria-label={t("teams.aria_index")} gutter="responsive" size="wide">
      <Page.Header className="border-b border-gray-200 pb-4 dark:border-gray-700">
        <Page.HeadingGroup>
          <p className="text-xs font-medium uppercase text-gray-500 dark:text-gray-400">{t("section_label")}</p>
          <Page.Title className="mt-1">{t("teams.heading")}</Page.Title>
        </Page.HeadingGroup>
      </Page.Header>

      <NoticeToast message={notice} onDismiss={() => setNotice(null)} />

      {teams.isPending ? <PanelMessage>{t("teams.loading")}</PanelMessage> : null}
      {teams.isError ? <TeamsError error={teams.error} /> : null}
      {teams.isSuccess ? (
        <AdminFiltersLayout>
          <TeamsTable teams={teams.data.teams} />

          <CreateTeamForm
            error={create.isError ? errorMessage(create.error, t("teams.error_create")) : null}
            onSubmit={(name) => create.mutate(name)}
            pending={create.isPending}
          />
        </AdminFiltersLayout>
      ) : null}
    </Page.Root>
  )
}

const TEAMS_VISIBLE_COLUMNS_STORAGE_KEY = "syrus.admin.teams.visible_columns"
type TeamsSortColumn = "name" | "member_count" | "repository_count"

function buildTeamsColumns(t: (key: string) => string): DataTableColumnDef<AdminTeamRow>[] {
  return [
    {
      key: "name",
      label: t("teams.col_name"),
      required: true,
      sortKey: "name",
      renderCell: (team) => (
        <Link className="text-brand underline hover:no-underline dark:text-brand-emphasis" to={`/admin/teams/${team.id}`}>
          {team.name}
        </Link>
      )
    },
    {
      key: "member_count",
      label: t("teams.col_members"),
      sortKey: "member_count",
      cellClassName: "font-mono text-gray-700 dark:text-gray-200",
      renderCell: (team) => team.member_count
    },
    {
      key: "repository_count",
      label: t("teams.col_repositories"),
      sortKey: "repository_count",
      cellClassName: "font-mono text-gray-700 dark:text-gray-200",
      renderCell: (team) => team.repository_count
    }
  ]
}

function TeamsTable({ teams }: { teams: AdminTeamRow[] }) {
  const { t } = useT("admin")
  const [sortColumn, setSortColumn] = useState<TeamsSortColumn>("name")
  const [sortDirection, setSortDirection] = useState<DataTableSortDirection>("ascending")
  const columns = buildTeamsColumns(t)
  const preferences = useLocalStorageColumnPreferences({ columns, storageKey: TEAMS_VISIBLE_COLUMNS_STORAGE_KEY })
  const colSpan = visibleColumns({ columns, order: preferences.order }).length
  const sortedTeams = useMemo(() => {
    const direction = sortDirection === "descending" ? -1 : 1
    return [...teams].sort((a, b) => {
      const left = a[sortColumn]
      const right = b[sortColumn]
      if (typeof left === "number" && typeof right === "number") return (left - right) * direction
      return String(left).localeCompare(String(right), undefined, { numeric: true, sensitivity: "base" }) * direction
    })
  }, [sortColumn, sortDirection, teams])

  function sortTo(nextColumn: string) {
    const column = nextColumn as TeamsSortColumn
    if (sortColumn === column) {
      setSortDirection((current) => (current === "ascending" ? "descending" : "ascending"))
      return
    }
    setSortColumn(column)
    setSortDirection("ascending")
  }

  const columnMenu = (
    <DataTableColumnMenu
      columns={columns}
      downLabel={t("event_log_table.column_down")}
      menuId="admin-teams-columns-menu"
      moveDownLabel={(title) => t("event_log_table.column_move_down", { title })}
      moveUpLabel={(title) => t("event_log_table.column_move_up", { title })}
      onChange={preferences.onChange}
      order={preferences.order}
      triggerAriaLabel={t("event_log_table.columns")}
      upLabel={t("event_log_table.column_up")}
      visibleLabel={t("event_log_table.visible_columns")}
    />
  )

  return (
    <AdminDataTablePanel columnSelector={columnMenu} config={{ summary: t("teams.matching", { count: teams.length }) }}>
      <DataTable.Root>
        <DataTable.Header>
          <DataTableColumnHeaderRow
            columns={columns}
            onReorder={preferences.onChange}
            onSort={sortTo}
            order={preferences.order}
            sortColumn={sortColumn}
            sortDirection={sortDirection}
          />
        </DataTable.Header>
        <DataTable.Body>
          {sortedTeams.length === 0 ? (
            <DataTable.Empty colSpan={colSpan}>{t("teams.no_match")}</DataTable.Empty>
          ) : (
            sortedTeams.map((team) => (
              <DataTable.Row key={team.id}>
                <DataTableColumnCells columns={columns} order={preferences.order} row={team} />
              </DataTable.Row>
            ))
          )}
        </DataTable.Body>
      </DataTable.Root>
    </AdminDataTablePanel>
  )
}

function CreateTeamForm({ onSubmit, pending, error }: { onSubmit: (name: string) => void; pending: boolean; error: string | null }) {
  const { t } = useT("admin")
  const [name, setName] = useState("")

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (!name.trim()) return
    onSubmit(name.trim())
    setName("")
  }

  return (
    <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
      <SectionHeading>{t("teams.create_team")}</SectionHeading>
      {error ? (
        <div className="mt-2">
          <PanelMessage tone="error">{error}</PanelMessage>
        </div>
      ) : null}
      <form className="mt-3 flex flex-wrap items-end gap-3" onSubmit={submit}>
        <label data-setting="team-create" className="block text-sm font-medium text-gray-700 dark:text-gray-300">
          {t("teams.name_label")}
          <div className="mt-1">
            <Input onChange={(event) => setName(event.target.value)} placeholder={t("teams.name_placeholder")} required type="text" value={name} />
          </div>
        </label>
        <Button disabled={pending} type="submit">
          {pending ? t("teams.creating") : t("teams.create")}
        </Button>
      </form>
    </section>
  )
}

// Keep bookmarks independent of the member's current page, including older
// bookmarks that still carry a membership_page query parameter.
function teamSearch(location: ReturnType<typeof useLocation>) {
  const member = /^#membership-(\d+)$/.exec(location.hash)
  return member ? `?membership_id=${member[1]}` : location.search
}

export function AdminTeamDetailRoute() {
  const { t } = useT("admin")
  const location = useLocation()
  const params = useParams()
  const id = params.id || ""
  const prefix = routePrefix(location.pathname)
  const team = useQuery({
    queryKey: ["admin", "teams", id, teamSearch(location)],
    queryFn: () => fetchAdminTeam(id, teamSearch(location)),
    enabled: id.length > 0
  })

  return (
    <Page.Root aria-label={t("teams.aria_detail")} gutter="responsive">
      <Page.Header className="block border-b border-gray-200 pb-4 dark:border-gray-700">
        <Link className="text-sm text-brand dark:text-brand-emphasis underline hover:no-underline" to={withRoutePrefix("/admin/teams", prefix)}>
          {t("teams.heading")}
        </Link>
        <Page.Title className="mt-2">{team.data?.team.name || `Team #${id}`}</Page.Title>
      </Page.Header>

      {team.isPending ? <PanelMessage>{t("teams.loading_team")}</PanelMessage> : null}
      {team.isError ? <TeamsError error={team.error} /> : null}
      {team.isSuccess ? <TeamDetail payload={team.data} prefix={prefix} /> : null}
    </Page.Root>
  )
}

function TeamDetail({ payload, prefix }: { payload: AdminTeamDetailPayload; prefix: string }) {
  const { t } = useT("admin")
  const { confirm, dialog } = useConfirm()
  const navigate = useNavigate()
  const queryClient = useQueryClient()
  const [notice, setNotice] = useState<string | null>(payload.message || null)
  const teamId = payload.team.id
  const queryKey = ["admin", "teams", String(teamId)] as const

  const rename = useMutation({
    mutationFn: (name: string) => renameAdminTeam(teamId, name),
    onSuccess: (updated) => {
      void queryClient.invalidateQueries({ queryKey })
      setNotice(updated.message || null)
    }
  })

  const destroy = useMutation({
    mutationFn: () => deleteAdminTeam(teamId),
    onSettled: () => queryClient.invalidateQueries({ queryKey: ["admin", "plugin_pages"] }),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: ["admin", "teams"] })
      navigate(withRoutePrefix("/admin/teams", prefix))
    }
  })

  return (
    <>
      <NoticeToast message={notice} onDismiss={() => setNotice(null)} />
      {!payload.can_manage ? <PanelMessage>{t("teams.cannot_manage")}</PanelMessage> : null}
      {rename.isError ? <PanelMessage tone="error">{errorMessage(rename.error, t("teams.error_rename"))}</PanelMessage> : null}
      {destroy.isError ? <PanelMessage tone="error">{errorMessage(destroy.error, t("teams.error_delete"))}</PanelMessage> : null}

      {payload.can_manage ? (
        <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
          <h2 className="text-sm font-semibold uppercase text-gray-500 dark:text-gray-400">{t("teams.heading")}</h2>
          <RenameTeamForm teamId={teamId} disabled={rename.isPending} initialName={payload.team.name} onSubmit={(name) => rename.mutate(name)} />
          <div className="mt-4 border-t border-gray-100 dark:border-gray-800 pt-4">
            <Button
              className="disabled:bg-red-300"
              disabled={destroy.isPending}
              onClick={async () => {
                if (await confirm({ message: t("teams.confirm_delete", { name: payload.team.name }), destructive: true })) {
                  destroy.mutate()
                }
              }}
              variant="danger"
            >
              {destroy.isPending ? t("teams.deleting") : t("teams.delete")}
            </Button>
          </div>
        </section>
      ) : null}

      <TeamMembers canManage={payload.can_manage} memberships={payload.memberships} pagination={payload.membership_pagination} teamId={teamId} />
      <TeamRepositoryGrants payload={payload} />
      {dialog}
    </>
  )
}

function RenameTeamForm({
  teamId,
  initialName,
  onSubmit,
  disabled
}: {
  teamId: number
  initialName: string
  onSubmit: (name: string) => void
  disabled: boolean
}) {
  const { t } = useT("admin")
  const [name, setName] = useState(initialName)

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (!name.trim() || name.trim() === initialName) return
    onSubmit(name.trim())
  }

  return (
    <form className="mt-3 flex flex-wrap items-end gap-3" onSubmit={submit}>
      <label data-setting={`team-name-${teamId}`} className="block text-sm font-medium text-gray-700 dark:text-gray-300">
        {t("teams.name_label")}
        <div className="mt-1">
          <Input disabled={disabled} onChange={(event) => setName(event.target.value)} required type="text" value={name} />
        </div>
      </label>
      <Button disabled={disabled} type="submit">
        {disabled ? t("teams.renaming") : t("teams.rename")}
      </Button>
    </form>
  )
}

function TeamMembers({
  teamId,
  memberships,
  pagination,
  canManage
}: {
  teamId: number
  memberships: TeamMembership[]
  pagination: AdminTeamDetailPayload["membership_pagination"]
  canManage: boolean
}) {
  const { t } = useT("admin")
  const { confirm, dialog } = useConfirm()
  const queryClient = useQueryClient()
  const location = useLocation()
  const navigate = useNavigate()
  const queryKey = ["admin", "teams", String(teamId), teamSearch(location)] as const

  function goToPage(page: number) {
    const params = new URLSearchParams(location.search)
    params.set("membership_page", String(page))
    navigate({ pathname: location.pathname, search: `?${params}` })
  }

  const updateRole = useMutation({
    mutationFn: ({ membershipId, role }: { membershipId: number; role: TeamMembershipRole }) => updateTeamMemberRole(teamId, membershipId, role),
    onSuccess: (updated) => {
      if (!updated.membership) return
      queryClient.setQueryData<AdminTeamDetailPayload>(queryKey, (current) =>
        current
          ? {
              ...current,
              memberships: current.memberships.map((membership) => (membership.id === updated.membership!.id ? updated.membership! : membership))
            }
          : current
      )
    }
  })

  const destroy = useMutation({
    mutationFn: (membership: TeamMembership) => removeTeamMember(teamId, membership.id),
    onSettled: () => queryClient.invalidateQueries({ queryKey: ["admin", "plugin_pages"] }),
    onSuccess: (_updated, removed) =>
      queryClient.setQueryData<AdminTeamDetailPayload>(queryKey, (current) =>
        current
          ? {
              ...current,
              memberships: current.memberships.filter((membership) => membership.id !== removed.id),
              membership_pagination: { ...current.membership_pagination, total: Math.max(0, current.membership_pagination.total - 1) }
            }
          : current
      )
  })

  return (
    <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900">
      <div className="border-b border-gray-200 dark:border-gray-700 px-4 py-3">
        <SectionHeading>{t("teams.members")}</SectionHeading>
      </div>

      {updateRole.isError ? (
        <div className="m-4">
          <PanelMessage tone="error">{errorMessage(updateRole.error, t("teams.error_update_role"))}</PanelMessage>
        </div>
      ) : null}
      {destroy.isError ? (
        <div className="m-4">
          <PanelMessage tone="error">{errorMessage(destroy.error, t("teams.error_remove_member"))}</PanelMessage>
        </div>
      ) : null}

      {memberships.length === 0 ? (
        <div className="m-4 rounded border border-dashed border-gray-300 dark:border-gray-600 px-4 py-8 text-center text-sm text-gray-600 dark:text-gray-400">
          {t("teams.no_members")}
        </div>
      ) : (
        <ul className="divide-y divide-gray-100 dark:divide-gray-800 px-4">
          {memberships.map((membership) => (
            <li data-setting={canManage ? `membership-${membership.id}` : undefined} className="flex items-center gap-3 py-3" key={membership.id}>
              <div className="min-w-0 flex-1">
                <div className="break-words text-sm font-medium text-gray-900 dark:text-gray-100">{membership.user.name}</div>
                <div className="break-all text-xs text-gray-500 dark:text-gray-400">{membership.user.email_address}</div>
                <div className="mt-1 text-xs text-gray-500 dark:text-gray-400">
                  {t("teams.added_at")} <RelativeTimestamp value={membership.created_at} />
                </div>
              </div>
              {canManage ? (
                <>
                  <TeamRoleSelect
                    disabled={updateRole.isPending}
                    onChange={(role) => updateRole.mutate({ membershipId: membership.id, role })}
                    value={membership.role}
                  />
                  <button
                    className="shrink-0 rounded bg-gray-100 dark:bg-gray-800 px-2 py-1 text-xs font-medium text-gray-700 dark:text-gray-300 hover:bg-gray-200 dark:hover:bg-gray-700 disabled:text-gray-300 dark:disabled:text-gray-600"
                    disabled={destroy.isPending}
                    onClick={async () => {
                      if (await confirm({ message: t("teams.confirm_remove_member", { email: membership.user.email_address }), destructive: true })) {
                        destroy.mutate(membership)
                      }
                    }}
                    type="button"
                  >
                    {t("teams.remove")}
                  </button>
                </>
              ) : (
                <span className="text-xs text-gray-500 dark:text-gray-400">{t(`teams.role_${membership.role}`)}</span>
              )}
            </li>
          ))}
        </ul>
      )}

      {pagination.total_pages > 1 ? (
        <nav aria-label={t("teams.member_pagination")} className="flex items-center justify-between border-t border-gray-100 px-4 py-3 dark:border-gray-800">
          <Button disabled={pagination.page <= 1} onClick={() => goToPage(pagination.page - 1)} size="sm" variant="secondary">
            {t("teams.previous")}
          </Button>
          <span className="text-xs text-gray-500 dark:text-gray-400">{t("teams.page", { page: pagination.page, total: pagination.total_pages })}</span>
          <Button disabled={pagination.page >= pagination.total_pages} onClick={() => goToPage(pagination.page + 1)} size="sm" variant="secondary">
            {t("teams.next")}
          </Button>
        </nav>
      ) : null}

      {canManage ? <AddMemberForm teamId={teamId} /> : null}
      {dialog}
    </section>
  )
}

function TeamRoleSelect({ value, onChange, disabled }: { value: TeamMembershipRole; onChange: (role: TeamMembershipRole) => void; disabled: boolean }) {
  const { t } = useT("admin")
  return (
    <Select disabled={disabled} fullWidth={false} onChange={(event) => onChange(event.target.value as TeamMembershipRole)} value={value}>
      {TEAM_MEMBERSHIP_ROLES.map((role) => (
        <option key={role} value={role}>
          {t(`teams.role_${role}`)}
        </option>
      ))}
    </Select>
  )
}

function AddMemberForm({ teamId }: { teamId: number }) {
  const { t } = useT("admin")
  const queryClient = useQueryClient()
  const [email, setEmail] = useState("")
  const [role, setRole] = useState<TeamMembershipRole>("member")

  const create = useMutation({
    mutationFn: () => addTeamMember(teamId, { email, role }),
    onSettled: () => queryClient.invalidateQueries({ queryKey: ["admin", "plugin_pages"] }),
    onSuccess: (updated) => {
      if (updated.membership) {
        queryClient.setQueriesData<AdminTeamDetailPayload>({ queryKey: ["admin", "teams", String(teamId)] }, (current) =>
          current
            ? {
                ...current,
                memberships:
                  current.memberships.length < current.membership_pagination.per_page ? [...current.memberships, updated.membership!] : current.memberships,
                membership_pagination: { ...current.membership_pagination, total: current.membership_pagination.total + 1 }
              }
            : current
        )
      }
      setEmail("")
      setRole("member")
    }
  })

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    create.mutate()
  }

  return (
    <div className="border-t border-gray-100 dark:border-gray-800 p-4">
      <SectionHeading as="h3">{t("teams.add_member")}</SectionHeading>
      {create.isError ? (
        <div className="mt-2">
          <PanelMessage tone="error">{errorMessage(create.error, t("teams.error_add_member"))}</PanelMessage>
        </div>
      ) : null}
      <form className="mt-3 flex flex-wrap items-end gap-3" onSubmit={submit}>
        <label data-setting={`team-email-${teamId}`} className="block text-sm font-medium text-gray-700 dark:text-gray-300">
          {t("teams.email_label")}
          <div className="mt-1">
            <Input onChange={(event) => setEmail(event.target.value)} placeholder={t("teams.email_placeholder")} required type="email" value={email} />
          </div>
        </label>
        <label data-setting={`team-role-${teamId}`} className="block text-sm font-medium text-gray-700 dark:text-gray-300">
          {t("teams.role_label")}
          <div className="mt-1">
            <TeamRoleSelect disabled={create.isPending} onChange={setRole} value={role} />
          </div>
        </label>
        <Button disabled={create.isPending} type="submit">
          {create.isPending ? t("teams.adding") : t("teams.add")}
        </Button>
      </form>
    </div>
  )
}

function TeamRepositoryGrants({ payload }: { payload: AdminTeamDetailPayload }) {
  const { t } = useT("admin")
  return (
    <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900">
      <div className="border-b border-gray-200 dark:border-gray-700 px-4 py-3">
        <SectionHeading>{t("teams.repository_grants")}</SectionHeading>
        <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{t("teams.repository_grants_description")}</p>
      </div>
      {payload.repository_grants.length === 0 ? (
        <div className="m-4 rounded border border-dashed border-gray-300 dark:border-gray-600 px-4 py-8 text-center text-sm text-gray-600 dark:text-gray-400">
          {t("teams.no_repository_grants")}
        </div>
      ) : (
        <ul className="divide-y divide-gray-100 dark:divide-gray-800 px-4">
          {payload.repository_grants.map((grant) => (
            <li className="flex items-center justify-between gap-3 py-3" key={grant.id}>
              <span className="text-sm font-mono text-gray-900 dark:text-gray-100">{grant.repository.slug}</span>
              <span className="text-xs font-medium uppercase text-gray-500 dark:text-gray-400">{grant.role}</span>
            </li>
          ))}
        </ul>
      )}
    </section>
  )
}

function TeamsError({ error }: { error: Error }) {
  const { t } = useT("admin")
  const message = error instanceof ApiError ? error.message : t("teams.error_load")

  return <PanelMessage tone="error">{message}</PanelMessage>
}
