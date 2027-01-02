import { useAdminSection } from "../actions/useAdminSection"
import { RelativeTimestamp } from "../components/RelativeTimestamp"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import type { ReactNode } from "react"
import { useState } from "react"
import {
  clearGithubCache,
  fetchAdminConsole,
  fetchAdminConsoleUsers,
  reapStaleRuns,
  runConsoleCommand,
  type AdminConsolePayload,
  type ConsoleAction,
  type ConsoleCommand,
  type ConsoleSettings
} from "../api/adminConsole"
import { requestRestart, type RestartComponent } from "../api/adminRestart"
import { ApiError } from "../api/client"
import { ConfirmDialog } from "../components/ConfirmDialog"
import { NoticeToast } from "../components/NoticeToast"
import { MutationError } from "../components/MutationError"
import { Select } from "../components/Select"
import { useT } from "../hooks/useT"
import { Button } from "../components/Button"
import { DataTable, Page } from "../components/ui"
import {
  DataTableColumnCells,
  DataTableColumnHeaderRow,
  DataTableColumnMenu,
  useLocalStorageColumnPreferences,
  type DataTableColumnDef
} from "../components/dataTable"

export function AdminConsole() {
  const { t } = useT("admin")
  const consoleQuery = useQuery({
    queryKey: ["admin", "console"],
    queryFn: fetchAdminConsole
  })

  return (
    <Page.Root aria-label={t("aria_console")} gutter="responsive">
      <Page.Header className="block border-b border-gray-200 dark:border-gray-700 pb-4">
        <Page.HeadingGroup>
          <p className="text-xs font-medium uppercase text-gray-500 dark:text-gray-400">{t("section_label")}</p>
          <Page.Title className="mt-1">{t("console.heading")}</Page.Title>
        </Page.HeadingGroup>
      </Page.Header>

      {consoleQuery.isPending ? <PanelMessage>{t("console.loading")}</PanelMessage> : null}
      {consoleQuery.isError ? <ConsoleError error={consoleQuery.error} /> : null}
      {consoleQuery.isSuccess ? <ConsoleView payload={consoleQuery.data} /> : null}
    </Page.Root>
  )
}

function ConsoleView({ payload }: { payload: AdminConsolePayload }) {
  useAdminSection("permissions", "restart", "reaper")
  const { t } = useT("admin")
  return (
    <>
      <section className="grid gap-4 md:grid-cols-2">
        <TogglePanel
          command={payload.settings.polling_paused ? "unpause_polling" : "pause_polling"}
          description={t("console.polling_description")}
          label={payload.settings.polling_paused ? t("console.polling_resume") : t("console.polling_pause")}
          title={t("console.polling_title")}
          value={payload.settings.polling_paused ? t("console.state_paused") : t("console.state_running")}
          warning={payload.settings.polling_paused}
        />
        <TogglePanel
          command={payload.settings.runs_paused ? "unpause_runs" : "pause_runs"}
          description={t("console.runs_description")}
          label={payload.settings.runs_paused ? t("console.runs_resume") : t("console.runs_pause")}
          title={t("console.runs_title")}
          value={payload.settings.runs_paused ? t("console.state_paused") : t("console.state_running")}
          warning={payload.settings.runs_paused}
        />
        <TogglePanel
          id="permissions"
          command={payload.settings.permissions_enforced ? "disable_permission_enforcement" : "enable_permission_enforcement"}
          description={t("console.permissions_description")}
          label={payload.settings.permissions_enforced ? t("console.permissions_disable") : t("console.permissions_enable")}
          title={t("console.permissions_title")}
          value={payload.settings.permissions_enforced ? t("console.state_enforced") : t("console.state_not_enforced")}
          warning={!payload.settings.permissions_enforced}
        />
      </section>

      <section className="grid gap-4 md:grid-cols-2">
        <ReaperPanel />
        <GithubCachePanel payload={payload} />
      </section>

      <MaintenanceSection activeRuns={payload.active_runs} />

      <ActionsTable actions={payload.recent_admin_actions} />
    </>
  )
}

function TogglePanel({
  id,
  title,
  description,
  value,
  label,
  command,
  warning
}: {
  title: string
  description: string
  value: string
  label: string
  id?: string
  command: ConsoleCommand
  warning: boolean
}) {
  const { t } = useT("admin")
  const queryClient = useQueryClient()
  const mutation = useMutation({
    mutationFn: () => runConsoleCommand(command),
    onSuccess: (payload) => {
      queryClient.setQueryData<AdminConsolePayload>(["admin", "console"], (current) => (current ? { ...current, ...payload } : current))
      void queryClient.invalidateQueries({ queryKey: ["admin", "overview"] })
    },
    onError: () => queryClient.invalidateQueries({ queryKey: ["admin", "console"] })
  })

  return (
    <section id={id} className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
      <div className="flex items-start justify-between gap-4">
        <div>
          <h2 className="font-medium text-gray-900 dark:text-gray-100">{title}</h2>
          <p className="mt-1 max-w-prose text-xs text-gray-600 dark:text-gray-300">{description}</p>
          <p className="mt-3 text-xs">
            {t("console.state")}{" "}
            <span
              className={`rounded px-2 py-0.5 font-mono uppercase ${warning ? "bg-amber-100 dark:bg-amber-950/60 text-amber-700 dark:text-amber-300" : "bg-emerald-100 dark:bg-emerald-950/60 text-emerald-700 dark:text-emerald-300"}`}
            >
              {value}
            </span>
          </p>
        </div>
        <button
          className={`rounded px-3 py-1.5 text-sm font-medium text-white disabled:cursor-not-allowed ${warning ? "bg-emerald-600 dark:bg-emerald-500 hover:bg-emerald-500 dark:hover:bg-emerald-400 disabled:bg-emerald-300 dark:disabled:bg-emerald-900" : "bg-amber-600 dark:bg-amber-500 hover:bg-amber-500 dark:hover:bg-amber-400 disabled:bg-amber-300 dark:disabled:bg-amber-900"}`}
          disabled={mutation.isPending}
          onClick={() => mutation.mutate()}
          type="button"
        >
          {mutation.isPending ? t("console.saving") : label}
        </button>
      </div>
      {mutation.isError ? <MutationError error={mutation.error} fallback={t("console.mutation_error")} /> : null}
    </section>
  )
}

function ReaperPanel() {
  const { t } = useT("admin")
  const queryClient = useQueryClient()
  const mutation = useMutation({
    mutationFn: reapStaleRuns,
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: ["admin", "queue"] })
      void queryClient.invalidateQueries({ queryKey: ["admin", "overview"] })
      void queryClient.invalidateQueries({ queryKey: ["admin", "stuck"] })
    }
  })

  return (
    <section id="reaper" className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
      <div className="flex items-start justify-between gap-4">
        <div>
          <h2 className="font-medium text-gray-900 dark:text-gray-100">{t("console.reap_heading")}</h2>
          <p className="mt-1 max-w-prose text-xs text-gray-600 dark:text-gray-300">{t("console.reap_description")}</p>
        </div>
        <Button className="shrink-0" disabled={mutation.isPending} onClick={() => mutation.mutate()} variant="danger">
          {mutation.isPending ? t("console.running") : t("console.reap_now")}
        </Button>
      </div>
      {mutation.isError ? <p className="mt-2 text-xs text-red-700 dark:text-red-300">{t("console.reap_error")}</p> : null}
    </section>
  )
}

function GithubCachePanel({ payload }: { payload: AdminConsolePayload }) {
  const { t } = useT("admin")
  const queryClient = useQueryClient()
  const [userId, setUserId] = useState("")
  const users = useQuery({
    queryKey: ["admin", "console", "users"],
    queryFn: fetchAdminConsoleUsers,
    staleTime: 60_000
  })
  const mutation = useMutation({
    mutationFn: () => clearGithubCache(userId),
    onSuccess: (updated) => {
      queryClient.setQueryData<AdminConsolePayload>(["admin", "console"], (current) => (current ? { ...current, ...updated } : current))
    }
  })

  return (
    <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
      <h2 className="font-medium text-gray-900 dark:text-gray-100">{t("console.github_cache_heading")}</h2>
      <p className="mt-1 max-w-prose text-xs text-gray-600 dark:text-gray-300">{t("console.github_cache_description")}</p>
      <div className="mt-4 flex flex-col gap-2 sm:flex-row sm:items-center">
        <Select fullWidth={false} onChange={(event) => setUserId(event.target.value)} value={userId}>
          <option value="">{t("console.all_users")}</option>
          {(users.data?.users ?? payload.users ?? []).map((user) => (
            <option key={user.id} value={user.id}>
              {user.email_address}
            </option>
          ))}
        </Select>
        <Button disabled={mutation.isPending} onClick={() => mutation.mutate()} variant="primary">
          {mutation.isPending ? t("console.clearing") : t("console.clear_cache")}
        </Button>
      </div>
      <NoticeToast message={mutation.data?.message || null} onDismiss={() => mutation.reset()} />
      {mutation.isError ? <p className="mt-2 text-xs text-red-700 dark:text-red-300">{t("console.clear_error")}</p> : null}
    </section>
  )
}

function MaintenanceSection({ activeRuns }: { activeRuns: number }) {
  const { t } = useT("admin")

  return (
    <section id="restart" className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900">
      <div className="border-b border-gray-200 dark:border-gray-700 bg-gray-50 dark:bg-gray-800 px-4 py-2 text-xs font-medium uppercase text-gray-500 dark:text-gray-400">
        {t("console.maintenance_heading")}
      </div>
      <p className="px-4 pt-3 text-xs text-gray-600 dark:text-gray-300">{t("console.maintenance_description")}</p>
      <div className="grid gap-4 p-4 md:grid-cols-3">
        <RestartPanel activeRuns={activeRuns} component="web" description={t("console.restart_web_description")} title={t("console.restart_web_title")} />
        <RestartPanel
          activeRuns={activeRuns}
          component="worker"
          description={t("console.restart_worker_description")}
          title={t("console.restart_worker_title")}
        />
        <RestartPanel activeRuns={activeRuns} component="all" description={t("console.restart_all_description")} title={t("console.restart_all_title")} />
      </div>
    </section>
  )
}

function RestartPanel({ component, title, description, activeRuns }: { component: RestartComponent; title: string; description: string; activeRuns: number }) {
  const { t } = useT("admin")
  const [confirming, setConfirming] = useState(false)
  const warnActiveRuns = component !== "web" && activeRuns > 0
  const mutation = useMutation({
    mutationFn: () => requestRestart(component, warnActiveRuns)
  })

  return (
    <div className="rounded border border-gray-200 dark:border-gray-700 p-3">
      <h3 className="text-sm font-medium text-gray-900 dark:text-gray-100">{title}</h3>
      <p className="mt-1 text-xs text-gray-600 dark:text-gray-300">{description}</p>
      <Button className="mt-3" disabled={mutation.isPending} onClick={() => setConfirming(true)} variant="danger">
        {title}
      </Button>
      {mutation.isSuccess ? <NoticeToast message={t("console.restart_success")} onDismiss={() => mutation.reset()} /> : null}
      {mutation.isError ? (
        <p className="mt-2 text-xs text-red-700 dark:text-red-300">
          {mutation.error instanceof ApiError ? mutation.error.message : t("console.restart_error")}
        </p>
      ) : null}
      <ConfirmDialog
        confirmLabel={warnActiveRuns ? t("console.restart_force_confirm") : t("console.restart_confirm_button")}
        destructive
        message={warnActiveRuns ? t("console.restart_confirm_with_runs", { count: activeRuns }) : t("console.restart_confirm")}
        onCancel={() => setConfirming(false)}
        onConfirm={() => {
          setConfirming(false)
          mutation.mutate()
        }}
        open={confirming}
      />
    </div>
  )
}

const CONSOLE_ACTIONS_VISIBLE_COLUMNS_STORAGE_KEY = "syrus.admin.console.actions.visible_columns"

function buildConsoleActionsColumns(t: (key: string) => string): DataTableColumnDef<ConsoleAction>[] {
  return [
    {
      key: "when",
      label: t("console.col_when"),
      required: true,
      cellClassName: "whitespace-nowrap text-xs text-gray-600 dark:text-gray-300",
      renderCell: (action) => <RelativeTimestamp value={action.performed_at} />
    },
    { key: "operator", label: t("console.col_operator"), cellClassName: "text-xs text-gray-700 dark:text-gray-200", renderCell: (action) => action.user_email },
    { key: "action", label: t("console.col_action"), cellClassName: "font-mono text-xs", renderCell: (action) => action.action },
    {
      key: "params",
      label: t("console.col_params"),
      cellClassName: "font-mono text-xs text-gray-500 dark:text-gray-400",
      renderCell: (action) => JSON.stringify(action.params).slice(0, 200)
    }
  ]
}

function ActionsTable({ actions }: { actions: ConsoleAction[] }) {
  const { t } = useT("admin")
  const columns = buildConsoleActionsColumns(t)
  const preferences = useLocalStorageColumnPreferences({ columns, storageKey: CONSOLE_ACTIONS_VISIBLE_COLUMNS_STORAGE_KEY })

  return (
    <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900">
      <div className="flex items-center justify-between gap-3 border-b border-gray-200 dark:border-gray-700 bg-gray-50 dark:bg-gray-800 px-4 py-2 text-xs font-medium uppercase text-gray-500 dark:text-gray-400">
        {t("console.recent_actions")}
        {actions.length > 0 ? (
          <DataTableColumnMenu
            columns={columns}
            downLabel={t("event_log_table.column_down")}
            menuId="admin-console-actions-columns-menu"
            moveDownLabel={(title) => t("event_log_table.column_move_down", { title })}
            moveUpLabel={(title) => t("event_log_table.column_move_up", { title })}
            onChange={preferences.onChange}
            order={preferences.order}
            triggerAriaLabel={t("event_log_table.columns")}
            upLabel={t("event_log_table.column_up")}
            visibleLabel={t("event_log_table.visible_columns")}
          />
        ) : null}
      </div>
      {actions.length === 0 ? (
        <PanelMessage>{t("console.no_actions")}</PanelMessage>
      ) : (
        <DataTable.Root>
          <DataTable.Header>
            <DataTableColumnHeaderRow columns={columns} onReorder={preferences.onChange} order={preferences.order} />
          </DataTable.Header>
          <DataTable.Body>
            {actions.map((action) => (
              <DataTable.Row key={action.id}>
                <DataTableColumnCells columns={columns} order={preferences.order} row={action} />
              </DataTable.Row>
            ))}
          </DataTable.Body>
        </DataTable.Root>
      )}
    </section>
  )
}

function ConsoleError({ error }: { error: Error }) {
  const { t } = useT("admin")
  const message = error instanceof ApiError ? error.message : t("console.error_load")

  return <PanelMessage tone="error">{message}</PanelMessage>
}

function PanelMessage({ children, tone = "muted" }: { children: ReactNode; tone?: "muted" | "error" }) {
  return <div className={`p-4 text-sm ${tone === "error" ? "text-red-700 dark:text-red-300" : "text-gray-600 dark:text-gray-300"}`}>{children}</div>
}
