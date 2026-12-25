import { keepPreviousData, useQuery } from "@tanstack/react-query"
import { Link, useLocation } from "react-router-dom"
import { FilterBar } from "@app/components/FilterBar"
import { RelativeTimestamp } from "@app/components/RelativeTimestamp"
import { TonePill } from "@app/components/StatusPill"
import { DataTable, Notice, Section, Text } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { errorMessage } from "@app/lib/errorMessage"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { fetchMonitors, type MonitorRow } from "../api/monitors"
import { MONITOR_STATE_TONES, RUN_STATE_TONES, formatMilliseconds, formatPercent } from "./format"
import { Sparkline } from "./Sparkline"

export const MONITORS_QUERY_KEY = ["monitors", "list"] as const

function pageSearch(search: string, page: number) {
  const params = new URLSearchParams(search.startsWith("?") ? search.slice(1) : search)
  params.set("page", String(page))
  return `?${params.toString()}`
}

function MonitorRowView({ monitor, prefix }: { monitor: MonitorRow; prefix: string }) {
  const { t } = useT("monitors")
  const last = monitor.last_run
  const latestDuration = monitor.durations_ms.length ? monitor.durations_ms[monitor.durations_ms.length - 1] : null

  return (
    <DataTable.Row data-testid={`monitor-row-${monitor.id}`}>
      <DataTable.Cell>
        <Text as="span" className="font-medium">
          {monitor.name}
        </Text>
        <Text as="div" muted variant="caption">
          {t("list_target", { target: monitor.target.name, minutes: monitor.interval_minutes })}
        </Text>
      </DataTable.Cell>
      <DataTable.Cell>
        <TonePill tone={MONITOR_STATE_TONES[monitor.state]}>{t(`state_${monitor.state}`)}</TonePill>
        {monitor.state === "disabled" && monitor.disabled_reason ? (
          <Text as="div" muted variant="caption">
            {monitor.disabled_reason}
          </Text>
        ) : null}
      </DataTable.Cell>
      <DataTable.Cell>
        {last ? (
          <Link className="inline-flex items-center gap-2 hover:underline" to={withRoutePrefix(`/monitors/runs/${last.id}`, prefix)}>
            <TonePill tone={RUN_STATE_TONES[last.state]}>{t(`run_state_${last.state}`)}</TonePill>
            <RelativeTimestamp value={last.finished_at ?? last.started_at ?? last.queued_at} />
          </Link>
        ) : (
          <Text muted>{t("list_never_run")}</Text>
        )}
      </DataTable.Cell>
      <DataTable.Cell align="right">
        <span title={t("list_pass_rate_runs", { count: monitor.runs_30d })}>{formatPercent(monitor.pass_rate_30d)}</span>
      </DataTable.Cell>
      <DataTable.Cell>
        <Sparkline
          label={t("list_sparkline_label", { latest: formatMilliseconds(latestDuration), count: monitor.durations_ms.length })}
          values={monitor.durations_ms}
        />
      </DataTable.Cell>
    </DataTable.Row>
  )
}

export function MonitorsList() {
  const { t } = useT("monitors")
  const location = useLocation()
  const prefix = routePrefix(location.pathname)
  const query = useQuery({
    queryKey: [...MONITORS_QUERY_KEY, location.search],
    queryFn: () => fetchMonitors(location.search),
    placeholderData: keepPreviousData,
    refetchInterval: 30_000
  })
  const payload = query.data

  return (
    <Section.Root>
      <Section.Header>
        <Section.Title>{t("list_heading")}</Section.Title>
      </Section.Header>
      <Section.Body padding="sm">
        {payload ? <FilterBar filter={payload.filter} filterSchema={payload.filter_schema} pathname={location.pathname} search={location.search} /> : null}
        {query.isError ? <Notice tone="danger">{t("list_error", { message: errorMessage(query.error, t("error_unknown")) })}</Notice> : null}
        {query.isPending ? <Text muted>{t("loading")}</Text> : null}
        {payload ? (
          <DataTable.Root aria-label={t("list_heading")}>
            <DataTable.Header>
              <DataTable.Row>
                <DataTable.HeadCell>{t("col_monitor")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("col_state")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("col_last_run")}</DataTable.HeadCell>
                <DataTable.HeadCell align="right">{t("col_pass_rate")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("col_duration")}</DataTable.HeadCell>
              </DataTable.Row>
            </DataTable.Header>
            <DataTable.Body>
              {payload.monitors.length === 0 ? <DataTable.Empty colSpan={5}>{t("list_empty")}</DataTable.Empty> : null}
              {payload.monitors.map((monitor) => (
                <MonitorRowView key={monitor.id} monitor={monitor} prefix={prefix} />
              ))}
            </DataTable.Body>
          </DataTable.Root>
        ) : null}
        {payload && payload.pagination.total_pages > 1 ? (
          <nav aria-label={t("pagination_label")} className="mt-3 flex items-center justify-between text-sm">
            {payload.pagination.page > 1 ? (
              <Link to={{ search: pageSearch(location.search, payload.pagination.page - 1) }}>{t("pagination_previous")}</Link>
            ) : (
              <span />
            )}
            <Text muted>{t("pagination_status", { page: payload.pagination.page, pages: payload.pagination.total_pages })}</Text>
            {payload.pagination.page < payload.pagination.total_pages ? (
              <Link to={{ search: pageSearch(location.search, payload.pagination.page + 1) }}>{t("pagination_next")}</Link>
            ) : (
              <span />
            )}
          </nav>
        ) : null}
      </Section.Body>
    </Section.Root>
  )
}
