import { useQuery } from "@tanstack/react-query"
import type { ReactNode } from "react"
import { Link, useLocation } from "react-router-dom"
import { AdminFiltersLayout } from "@app/components/AdminFiltersLayout"
import { FilterBar } from "@app/components/FilterBar"
import { DataTable, Notice } from "@app/components/ui"
import { RelativeTimestamp } from "@app/components/RelativeTimestamp"
import { useT } from "@app/hooks/useT"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { fetchMonitors, type MonitorRow } from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { formatDuration, formatPercent } from "./format"
import { MonitorStatePill, RunStatePill } from "./RunStatePill"
import { Sparkline } from "./Sparkline"

const RESPONSIVE_ROW_CLASS = [
  "block h-auto rounded-[var(--radius-panel)] border border-border bg-surface py-1",
  "sm:table-row sm:h-[var(--data-table-row-min-height)] sm:rounded-none sm:border-0 sm:py-0"
].join(" ")
const RESPONSIVE_CELL_CLASS = [
  "grid min-w-0 grid-cols-[minmax(6rem,0.4fr)_minmax(0,1fr)] items-start gap-3 px-3 py-1",
  "sm:table-cell sm:px-4 sm:py-[var(--data-table-cell-py)]"
].join(" ")

// The search of the monitors list is the filter bar's query alone: the page's
// own `tab` parameter never reaches the API.
export function listSearch(search: string) {
  const params = new URLSearchParams(search.startsWith("?") ? search.slice(1) : search)
  params.delete("tab")
  const query = params.toString()
  return query ? `?${query}` : ""
}

export function MonitorsList() {
  const { t } = useT("monitors")
  const location = useLocation()
  const search = listSearch(location.search)
  const query = useQuery({ queryKey: [...MONITORS_QUERY_KEY, "list", search], queryFn: () => fetchMonitors(search), staleTime: 30_000 })

  if (query.isPending) return <Notice>{t("loading")}</Notice>
  if (query.isError) return <Notice tone="danger">{t("error_loading")}</Notice>

  return (
    <AdminFiltersLayout
      filterBar={<FilterBar filter={query.data.filter} filterSchema={query.data.filter_schema} pathname={location.pathname} search={location.search} />}
    >
      {query.data.monitors.length === 0 ? (
        <Notice>{query.data.total === 0 ? t("empty") : t("empty_filtered")}</Notice>
      ) : (
        <MonitorsTable monitors={query.data.monitors} />
      )}
    </AdminFiltersLayout>
  )
}

function MonitorsTable({ monitors }: { monitors: MonitorRow[] }) {
  const { t } = useT("monitors")

  return (
    <DataTable.Root aria-label={t("list_aria")} className="block min-w-0 sm:table sm:min-w-full" wrapperClassName="overflow-visible sm:overflow-x-auto">
      <DataTable.Header className="hidden sm:table-header-group">
        <DataTable.Row>
          <DataTable.HeadCell>{t("column_monitor")}</DataTable.HeadCell>
          <DataTable.HeadCell>{t("column_state")}</DataTable.HeadCell>
          <DataTable.HeadCell>{t("column_last_run")}</DataTable.HeadCell>
          <DataTable.HeadCell align="right">{t("column_pass_rate")}</DataTable.HeadCell>
          <DataTable.HeadCell>{t("column_duration")}</DataTable.HeadCell>
        </DataTable.Row>
      </DataTable.Header>
      <DataTable.Body className="block space-y-2 bg-transparent sm:table-row-group sm:space-y-0 sm:bg-surface">
        {monitors.map((monitor) => (
          <MonitorRowView key={monitor.id} monitor={monitor} />
        ))}
      </DataTable.Body>
    </DataTable.Root>
  )
}

function MonitorRowView({ monitor }: { monitor: MonitorRow }) {
  const { t } = useT("monitors")
  const location = useLocation()
  const prefix = routePrefix(location.pathname)
  const lastRun = monitor.last_run

  return (
<<<<<<< HEAD
    <DataTable.Row className={RESPONSIVE_ROW_CLASS}>
      <ResponsiveCell label={t("column_monitor")}>
        <div>
          <Link className="font-medium text-brand hover:underline" to={withRoutePrefix(`/monitors/${monitor.id}`, prefix)}>
            {monitor.name}
          </Link>
          <div className="text-xs text-text-muted">{t("target_and_interval", { target: monitor.target.name, minutes: monitor.interval_minutes })}</div>
        </div>
      </ResponsiveCell>
      <ResponsiveCell label={t("column_state")}>
        <div>
          <MonitorStatePill state={monitor.state} />
          {monitor.flake_count > 0 ? <div className="mt-1 text-xs text-text-muted">{t("monitor_flakes", { count: monitor.flake_count })}</div> : null}
          {!monitor.enabled && monitor.disabled_reason ? <div className="mt-1 text-xs text-text-muted">{monitor.disabled_reason}</div> : null}
        </div>
      </ResponsiveCell>
      <ResponsiveCell label={t("column_last_run")}>
=======
    <DataTable.Row>
      <DataTable.Cell>
        <Link className="font-medium text-brand hover:underline" to={withRoutePrefix(`/admin/monitors/${monitor.id}`, prefix)}>
          {monitor.name}
        </Link>
        <div className="text-xs text-text-muted">{t("target_and_interval", { target: monitor.target.name, minutes: monitor.interval_minutes })}</div>
      </DataTable.Cell>
      <DataTable.Cell>
        <MonitorStatePill state={monitor.state} />
        {monitor.flake_count > 0 ? <div className="mt-1 text-xs text-text-muted">{t("monitor_flakes", { count: monitor.flake_count })}</div> : null}
        {!monitor.enabled && monitor.disabled_reason ? <div className="mt-1 text-xs text-text-muted">{monitor.disabled_reason}</div> : null}
      </DataTable.Cell>
      <DataTable.Cell>
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
        {lastRun ? (
          <div className="flex flex-wrap items-center gap-2">
            <RunStatePill state={lastRun.state} />
            <Link className="text-brand hover:underline" to={withRoutePrefix(`/monitors/runs/${lastRun.id}`, prefix)}>
              <RelativeTimestamp value={lastRun.finished_at ?? lastRun.started_at} fallback={t("not_started")} />
            </Link>
          </div>
        ) : (
          <span className="text-text-muted">{t("never_run")}</span>
        )}
      </ResponsiveCell>
      <ResponsiveCell label={t("column_pass_rate")}>
        <div className="sm:text-right">
          <span title={t("pass_rate_runs", { count: monitor.decided_runs })}>{formatPercent(monitor.pass_rate)}</span>
        </div>
      </ResponsiveCell>
      <ResponsiveCell label={t("column_duration")}>
        <div className="flex items-center gap-3">
          <Sparkline label={t("sparkline_label", { monitor: monitor.name, count: monitor.durations_ms.length })} values={monitor.durations_ms} />
          <span className="text-xs text-text-muted">{formatDuration(lastRun?.duration_ms)}</span>
        </div>
      </ResponsiveCell>
    </DataTable.Row>
  )
}

function ResponsiveCell({ children, label }: { children: ReactNode; label: string }) {
  return (
    <DataTable.Cell className={RESPONSIVE_CELL_CLASS}>
      <span className="text-2xs font-medium uppercase tracking-wide text-text-muted sm:hidden">{label}</span>
      <div className="min-w-0">{children}</div>
    </DataTable.Cell>
  )
}
