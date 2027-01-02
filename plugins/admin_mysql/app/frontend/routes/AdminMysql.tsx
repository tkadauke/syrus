import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useActionPublisher } from "@app/pluginSdk"
import { useLocation, useNavigate } from "react-router-dom"
import { useState, type ReactNode } from "react"
import { AdminEventLogTable, AdminEventPanelMessage, type AdminEventLogTableColumn } from "@app/components/AdminEventLogPanel"
import { Checkbox } from "@app/components/Checkbox"
import { Button, Notice, Page, PageHeading, Section, SectionHeading, Text, Toolbar } from "@app/components/ui"
import { useConfirm } from "@app/hooks/useConfirm"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { useT } from "@app/hooks/useT"
import {
  reviewMysqlQuery,
  killMysqlQuery,
  fetchAdminMysql,
  type MysqlProcess,
  type MysqlSlowSqlEvent,
  type MysqlSnapshot,
  type MysqlStatementDigest
} from "../api/adminMysql"

export function AdminMysql() {
  const { t } = useT("admin_mysql")
  usePageTitle(t("page_title"))
  const location = useLocation()
  const navigate = useNavigate()
  const target = new URLSearchParams(location.hash.slice(1))
  const thread = target.get("terminate")
  const [limit, setLimit] = useState(50)
  const [hideIdle, setHideIdle] = useState(true)
  const { confirm, dialog } = useConfirm()
  const queryClient = useQueryClient()
  const liveMysql = useQuery({
    queryKey: ["admin", "mysql", "live", limit, hideIdle],
    queryFn: () => fetchAdminMysql(limit, "live", !hideIdle),
    staleTime: 0,
    refetchInterval: 10_000
  })
  const staticMysql = useQuery({
    queryKey: ["admin", "mysql", "static", limit],
    queryFn: () => fetchAdminMysql(limit, "configuration,diagnostics"),
    staleTime: 0,
    refetchInterval: 60_000
  })
  const mysql = {
    data: liveMysql.data && staticMysql.data ? ({ ...staticMysql.data, ...liveMysql.data } as MysqlSnapshot) : undefined,
    error: liveMysql.error || staticMysql.error,
    isPending: liveMysql.isPending || staticMysql.isPending,
    isError: liveMysql.isError || staticMysql.isError,
    refetch: () => Promise.all([liveMysql.refetch(), staticMysql.refetch()])
  }
  const revision = target.get("revision") ?? ""
  const review = useQuery({
    queryKey: ["admin", "mysql", "review", thread, revision],
    queryFn: () => reviewMysqlQuery(thread!, revision),
    enabled: Boolean(thread && revision),
    retry: false
  })
  const selected = review.data?.process
  useActionPublisher({ current: selected && revision ? { type: "mysql_thread", id: String(selected.id), revision } : undefined })
  const killQuery = useMutation({
    mutationFn: ({ id, revision }: { id: number; revision?: string }) => killMysqlQuery(id, revision),
    onSuccess: (result, request) => {
      if (request.revision && result.killed) navigate(location.pathname, { replace: true })
      void queryClient.invalidateQueries({ queryKey: ["admin", "mysql"] })
    }
  })

  async function onKill(process: MysqlProcess, reviewedRevision?: string) {
    const confirmed = await confirm({
      message: t("confirm_kill_query", { id: process.id }),
      destructive: true
    })
    if (!confirmed) return
    killQuery.mutate({ id: process.id, revision: reviewedRevision })
  }

  return (
    <Page.Root aria-label={t("aria_page")} gutter="responsive" size="wide">
      {dialog}
      <Page.Header className="flex flex-wrap items-start justify-between gap-4 border-b border-border pb-4">
        <div>
          <Text className="font-medium uppercase" variant="caption" tone="muted">
            {t("admin:section_label")}
          </Text>
          <PageHeading>{t("heading")}</PageHeading>
          <Page.Description className="max-w-3xl">{t("description")}</Page.Description>
        </div>
        <Toolbar>
          <label className="text-sm font-medium text-text-primary" htmlFor="mysql-limit">
            {t("rows")}
          </label>
          <select
            className="rounded border border-border bg-surface px-2 py-1 text-sm text-text-primary"
            id="mysql-limit"
            onChange={(event) => setLimit(Number(event.target.value))}
            value={limit}
          >
            {[25, 50, 100, 200].map((value) => (
              <option key={value} value={value}>
                {value}
              </option>
            ))}
          </select>
          <Button onClick={() => void mysql.refetch()} size="sm" variant="secondary">
            {t("refresh")}
          </Button>
        </Toolbar>
      </Page.Header>

      {mysql.isPending ? <Notice>{t("loading")}</Notice> : null}
      {mysql.isError ? <Notice tone="danger">{mysql.error instanceof Error ? mysql.error.message : t("error_load")}</Notice> : null}
      {killQuery.isError ? <Notice tone="danger">{killQuery.error instanceof Error ? killQuery.error.message : t("error_kill")}</Notice> : null}
      {killQuery.data && !killQuery.data.killed ? <Notice tone="danger">{killQuery.data.error?.message || t("kill_refused")}</Notice> : null}
      {killQuery.data?.killed ? <Notice tone="success">{t("killed_query", { id: killQuery.data.thread_id })}</Notice> : null}

      {thread && !review.isFetching ? (
        <Notice tone={selected ? "warning" : "danger"}>
          {selected ? (
            <Toolbar>
              <Text>
                #{selected.id} · {selected.info}
              </Text>
              <Button variant="danger" disabled={killQuery.isPending} onClick={() => void onKill(selected, revision)}>
                {t("actions.terminate")}
              </Button>
            </Toolbar>
          ) : (
            t("actions.stale")
          )}
          <Button variant="secondary" onClick={() => navigate(location.pathname, { replace: true })}>
            {t("common:cancel")}
          </Button>
        </Notice>
      ) : null}
      {mysql.data ? (
        <MysqlDashboard
          hideIdle={hideIdle}
          killingThreadId={killQuery.isPending ? killQuery.variables.id : null}
          payload={mysql.data}
          onKill={onKill}
          onToggleHideIdle={() => setHideIdle((value) => !value)}
          t={t}
        />
      ) : null}
    </Page.Root>
  )
}

function MysqlDashboard({
  hideIdle,
  killingThreadId,
  onKill,
  onToggleHideIdle,
  payload,
  t
}: {
  hideIdle: boolean
  killingThreadId: number | null
  onKill: (process: MysqlProcess) => void
  onToggleHideIdle: () => void
  payload: MysqlSnapshot
  t: ReturnType<typeof useT>["t"]
}) {
  const summary = payload.connection_summary
  const activeProcesses = payload.process_list.filter((process) => process.command !== "Sleep")
  const visibleProcesses = hideIdle ? activeProcesses : payload.process_list
  return (
    <div className="space-y-6">
      <section className="grid gap-3 md:grid-cols-2 xl:grid-cols-4">
        <MetricCard
          label={t("metric_threads_running")}
          value={formatValue(summary.threads_running)}
          detail={t("metric_threads_connected", { count: formatValue(summary.threads_connected) })}
        />
        <MetricCard
          label={t("metric_connections_used")}
          value={connectionPercent(summary)}
          detail={t("metric_connections_limit", { max: formatValue(summary.max_used_connections), limit: formatValue(summary.max_connections) })}
        />
        <MetricCard
          label={t("metric_sleeping_connections")}
          value={formatValue(summary.sleeping_connections)}
          detail={t("metric_wait_timeout", { seconds: formatValue(summary.wait_timeout) })}
        />
        <MetricCard
          label={t("metric_buffer_pool")}
          value={formatBytes(Number(payload.variables.innodb_buffer_pool_size))}
          detail={t("metric_database", { database: payload.database })}
        />
      </section>

      <section className="grid gap-6 xl:grid-cols-2">
        <KeyValuePanel
          title={t("variables_heading")}
          values={{
            version: payload.variables.version,
            max_connections: payload.variables.max_connections,
            innodb_buffer_pool_size: formatBytes(Number(payload.variables.innodb_buffer_pool_size)),
            innodb_redo_log_capacity: formatBytes(Number(payload.variables.innodb_redo_log_capacity)),
            innodb_flush_log_at_trx_commit: payload.variables.innodb_flush_log_at_trx_commit,
            sync_binlog: payload.variables.sync_binlog,
            slow_query_log: payload.variables.slow_query_log,
            log_output: payload.variables.log_output,
            long_query_time: payload.variables.long_query_time,
            performance_schema: payload.variables.performance_schema
          }}
        />
        <KeyValuePanel
          title={t("counters_heading")}
          values={{
            Slow_queries: payload.status.Slow_queries,
            Created_tmp_tables: payload.status.Created_tmp_tables,
            Created_tmp_disk_tables: payload.status.Created_tmp_disk_tables,
            Handler_commit: payload.status.Handler_commit,
            Handler_rollback: payload.status.Handler_rollback,
            Innodb_row_lock_current_waits: payload.status.Innodb_row_lock_current_waits,
            Innodb_row_lock_waits: payload.status.Innodb_row_lock_waits,
            Innodb_row_lock_time: payload.status.Innodb_row_lock_time,
            Innodb_data_fsyncs: payload.status.Innodb_data_fsyncs,
            Innodb_os_log_fsyncs: payload.status.Innodb_os_log_fsyncs,
            Innodb_log_waits: payload.status.Innodb_log_waits
          }}
        />
      </section>

      <Section.Root className="overflow-hidden p-0">
        <div className="flex flex-wrap items-center justify-between gap-2 border-b border-border px-4 py-3">
          <SectionHeading>{t("process_list")}</SectionHeading>
          <div className="flex flex-wrap items-center gap-3">
            <Checkbox checked={hideIdle} label={t("hide_idle_threads", { count: summary.sleeping_connections })} onChange={onToggleHideIdle} />
            <p className="text-xs text-gray-500 dark:text-gray-400">{t("generated", { time: new Date(payload.generated_at).toLocaleString() })}</p>
          </div>
        </div>
        {visibleProcesses.length === 0 ? (
          <AdminEventPanelMessage>{hideIdle && payload.process_list.length > 0 ? t("all_threads_hidden") : t("no_processes")}</AdminEventPanelMessage>
        ) : (
          <AdminEventLogTable
            columns={processColumns(t, killingThreadId, onKill)}
            defaultSort={{ column: "time_seconds", direction: "desc" }}
            getRowKey={(process) => process.id}
            localSort
            rows={visibleProcesses}
            storageKey="syrus.admin.mysql.process_list.columns"
            tableClassName=""
          />
        )}
      </Section.Root>

      <section className="grid gap-6 xl:grid-cols-2">
        <StatementDigestPanel payload={payload} t={t} />
        <SlowSqlEventsPanel payload={payload} t={t} />
      </section>
    </div>
  )
}

function StatementDigestPanel({ payload, t }: { payload: MysqlSnapshot; t: ReturnType<typeof useT>["t"] }) {
  return (
    <Section.Root className="min-w-0 overflow-hidden p-0">
      <div className="border-b border-border px-4 py-3">
        <SectionHeading>{t("statement_digests")}</SectionHeading>
        <Text variant="caption" tone="muted">
          {t("statement_digests_description")}
        </Text>
      </div>
      {!payload.statement_digests.available ? (
        <UnavailablePanel fallback={t("statement_digests_unavailable")} error={payload.statement_digests.error} />
      ) : (
        <div className="max-h-[32rem] overflow-auto">
          <AdminEventLogTable
            columns={statementDigestColumns(t)}
            defaultSort={{ column: "total_seconds", direction: "desc" }}
            getRowKey={(row) => `${row.digest_text}-${row.count}-${row.total_seconds}`}
            localSort
            rows={payload.statement_digests.rows}
            storageKey="syrus.admin.mysql.statement_digests.columns"
            tableClassName=""
          />
        </div>
      )}
    </Section.Root>
  )
}

function SlowSqlEventsPanel({ payload, t }: { payload: MysqlSnapshot; t: ReturnType<typeof useT>["t"] }) {
  return (
    <Section.Root className="min-w-0 overflow-hidden p-0">
      <div className="border-b border-border px-4 py-3">
        <SectionHeading>{t("slow_sql_events")}</SectionHeading>
        <Text variant="caption" tone="muted">
          {t("slow_sql_events_description")}
        </Text>
      </div>
      {!payload.slow_sql_events.available ? (
        <UnavailablePanel fallback={t("slow_sql_events_unavailable")} error={payload.slow_sql_events.error} />
      ) : (
        <div className="max-h-[32rem] overflow-auto">
          <AdminEventLogTable
            columns={slowSqlEventColumns(t)}
            defaultSort={{ column: "occurred_at", direction: "desc" }}
            getRowKey={(row) => `${row.occurred_at}-${row.fingerprint}-${row.duration_ms}`}
            localSort
            rows={payload.slow_sql_events.rows}
            storageKey="syrus.admin.mysql.slow_sql_events.columns"
            tableClassName=""
          />
        </div>
      )}
    </Section.Root>
  )
}

function UnavailablePanel({ error, fallback }: { error?: { message: string; hint?: string; setup_sql?: string[] }; fallback: string }) {
  return (
    <div className="space-y-3 p-4">
      <Panel>
        <div className="space-y-2">
          <p className="font-medium text-gray-900 dark:text-gray-100">{error?.message || fallback}</p>
          {error?.hint ? <p>{error.hint}</p> : null}
          {error?.setup_sql?.length ? (
            <pre className="overflow-x-auto rounded bg-gray-100 p-3 font-mono text-xs text-gray-800 dark:bg-gray-900 dark:text-gray-100">
              {error.setup_sql.join("\n")}
            </pre>
          ) : null}
        </div>
      </Panel>
    </div>
  )
}

function KeyValuePanel({ title, values }: { title: string; values: Record<string, unknown> }) {
  return (
    <Section.Root className="overflow-hidden p-0">
      <SectionHeading className="border-b border-border px-4 py-3">{title}</SectionHeading>
      <dl className="grid grid-cols-1 gap-px bg-gray-100 text-sm dark:bg-gray-800 sm:grid-cols-2">
        {Object.entries(values).map(([key, value]) => (
          <div className="bg-white px-4 py-3 dark:bg-gray-950" key={key}>
            <dt className="text-xs font-semibold uppercase text-gray-500 dark:text-gray-400">{key}</dt>
            <dd className="mt-1 break-all font-mono text-gray-900 dark:text-gray-100">{formatValue(value)}</dd>
          </div>
        ))}
      </dl>
    </Section.Root>
  )
}

function MetricCard({ detail, label, value }: { detail: string; label: string; value: string }) {
  return (
    <Section.Root>
      <Text className="font-semibold uppercase" variant="caption" tone="muted">
        {label}
      </Text>
      <Text className="mt-2 text-2xl font-semibold" tone="default">
        {value}
      </Text>
      <Text className="mt-1" variant="caption" tone="muted">
        {detail}
      </Text>
    </Section.Root>
  )
}

function Panel({ children }: { children: ReactNode }) {
  return <Notice>{children}</Notice>
}

function processColumns(
  t: ReturnType<typeof useT>["t"],
  killingThreadId: number | null,
  onKill: (process: MysqlProcess) => void
): Array<AdminEventLogTableColumn<MysqlProcess>> {
  return [
    {
      key: "id",
      header: "ID",
      className: "font-mono text-gray-800 dark:text-gray-100",
      render: (process) => process.id,
      sort: "id",
      sortValue: (process) => process.id
    },
    { key: "command", header: t("col_command"), render: (process) => process.command || "-", sort: "command", sortValue: (process) => process.command || "" },
    {
      key: "time_seconds",
      header: t("col_time"),
      render: (process) => `${process.time_seconds}s`,
      sort: "time_seconds",
      sortValue: (process) => process.time_seconds
    },
    { key: "state", header: t("col_state"), render: (process) => process.state || "-", sort: "state", sortValue: (process) => process.state || "" },
    {
      key: "host",
      header: t("col_host"),
      className: "font-mono text-xs",
      render: (process) => process.host,
      sort: "host",
      sortValue: (process) => process.host
    },
    {
      key: "info",
      header: t("col_info"),
      className: "max-w-2xl truncate font-mono text-xs",
      render: (process) => <span title={process.info || ""}>{process.info || "-"}</span>,
      sort: "info",
      sortValue: (process) => process.info || ""
    },
    {
      key: "actions",
      header: <span className="sr-only">{t("col_actions")}</span>,
      label: t("col_actions"),
      pin: "end",
      render: (process) =>
        process.command && process.command !== "Sleep" ? (
          <button
            className="rounded border border-red-300 px-2 py-1 text-xs font-medium text-red-700 hover:bg-red-50 disabled:opacity-50 dark:border-red-900 dark:text-red-300 dark:hover:bg-red-950"
            disabled={killingThreadId === process.id}
            onClick={() => onKill(process)}
            type="button"
          >
            {killingThreadId === process.id ? t("killing") : t("kill_query")}
          </button>
        ) : null,
      required: true
    }
  ]
}

function statementDigestColumns(t: ReturnType<typeof useT>["t"]): Array<AdminEventLogTableColumn<MysqlStatementDigest>> {
  return [
    {
      key: "total_seconds",
      header: t("col_total"),
      render: (row) => formatSeconds(row.total_seconds),
      sort: "total_seconds",
      sortValue: (row) => row.total_seconds
    },
    { key: "avg_seconds", header: t("col_avg"), render: (row) => formatSeconds(row.avg_seconds), sort: "avg_seconds", sortValue: (row) => row.avg_seconds },
    { key: "max_seconds", header: t("col_max"), render: (row) => formatSeconds(row.max_seconds), sort: "max_seconds", sortValue: (row) => row.max_seconds },
    { key: "count", header: t("col_count"), render: (row) => row.count, sort: "count", sortValue: (row) => row.count },
    { key: "rows_examined", header: t("col_rows_examined"), render: (row) => row.rows_examined, sort: "rows_examined", sortValue: (row) => row.rows_examined },
    {
      key: "statement",
      header: t("col_statement"),
      className: "max-w-xl truncate font-mono text-xs",
      render: (row) => <span title={row.digest_text || ""}>{row.digest_text || "-"}</span>,
      sort: "statement",
      sortValue: (row) => row.digest_text || ""
    }
  ]
}

function slowSqlEventColumns(t: ReturnType<typeof useT>["t"]): Array<AdminEventLogTableColumn<MysqlSlowSqlEvent>> {
  return [
    {
      key: "occurred_at",
      header: t("col_time"),
      render: (row) => (row.occurred_at ? new Date(row.occurred_at).toLocaleString() : "-"),
      sort: "occurred_at",
      sortValue: (row) => row.occurred_at || ""
    },
    {
      key: "duration_ms",
      header: t("col_duration"),
      render: (row) => `${formatValue(row.duration_ms)} ms`,
      sort: "duration_ms",
      sortValue: (row) => row.duration_ms
    },
    {
      key: "source",
      header: t("col_source"),
      render: (row) => (row.controller ? `${row.controller}#${row.action || "?"}` : row.job_class || row.phase || row.name || "-")
    },
    {
      key: "sql",
      header: "SQL",
      className: "max-w-xl truncate font-mono text-xs",
      render: (row) => <span title={row.sql || ""}>{row.sql || "-"}</span>,
      sort: "sql",
      sortValue: (row) => row.sql || ""
    }
  ]
}

function connectionPercent(summary: MysqlSnapshot["connection_summary"]) {
  if (!summary.threads_connected || !summary.max_connections) return "-"
  return `${Math.round((summary.threads_connected / summary.max_connections) * 100)}%`
}

function formatBytes(value: number) {
  if (!Number.isFinite(value) || value <= 0) return "-"
  const units = ["B", "KiB", "MiB", "GiB", "TiB"]
  let current = value
  let index = 0
  while (current >= 1024 && index < units.length - 1) {
    current /= 1024
    index += 1
  }
  return `${current.toFixed(index === 0 ? 0 : 1)} ${units[index]}`
}

function formatSeconds(value: number | null) {
  if (value == null) return "-"
  return `${value.toFixed(value >= 10 ? 1 : 3)}s`
}

function formatValue(value: unknown) {
  if (value == null || value === "") return "-"
  return String(value)
}

export default AdminMysql
