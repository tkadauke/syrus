import { Panel } from "../actions/report"
import { useMutation, useQuery } from "@tanstack/react-query"
import { useState, type ReactNode } from "react"
import { useLocation } from "react-router-dom"
import { Button, Notice, Page, Section, Text, Toolbar } from "@app/components/ui"
import {
  explainSql,
  fetchAdminPerformance,
  fetchAdminPerformanceEvents,
  type AdminPerformancePayload,
  type BrowserTraceSummary,
  type PerformanceComparison,
  type PerformanceEvent,
  type SlowJobSummary,
  type SlowPhaseSummary,
  type SlowRequestSummary,
  type SqlExplainResult,
  type SqlFingerprintSummary
} from "../api/adminPerformance"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { errorMessage } from "@app/lib/errorMessage"
import { DataTable, DescriptionList } from "@app/components/ui"
import { AdminEventFilterBar, AdminDataTablePanel } from "@app/components/AdminEventLogPanel"
import {
  DataTableColumnCells,
  DataTableColumnHeaderRow,
  DataTableColumnMenu,
  useLocalStorageColumnPreferences,
  type DataTableColumnDef
} from "@app/components/dataTable"
import type { DataTableSortDirection } from "@app/components/ui/DataTable"
import { buildFlatFilterLink } from "@app/lib/flatFilterLink"

type PerformanceTab = "overview" | "browser" | "requests" | "jobs" | "sql" | "phases" | "events"
type ExplainModalTab = "visual" | "table" | "json" | "sql"
type ExplainMode = "explain" | "analyze"
type SortState = { column: string; direction: "asc" | "desc" }
type PerformanceColumnDef<TRow> = DataTableColumnDef<TRow> & { sortValue?: (row: TRow) => string | number | null | undefined }

const PERFORMANCE_TABS: PerformanceTab[] = ["overview", "browser", "requests", "jobs", "sql", "phases", "events"]
const EXPLAIN_MODAL_TABS: ExplainModalTab[] = ["visual", "table", "json", "sql"]
const OVERVIEW_ROW_LIMIT = 5

function normalizedSearch(search: string) {
  if (search) return search
  return "?revision_scope=current&since=1h"
}

function performanceFilterFields(t: (key: string) => string) {
  return [
    { name: "app_revision", label: t("performance.filter_sha"), placeholder: "abcdef123456" },
    { name: "since", label: t("performance.filter_since"), defaultValue: "1h", placeholder: "1h" },
    { name: "until", label: t("performance.filter_until"), placeholder: "2026-09-25T12:00:00Z" },
    {
      name: "revision_scope",
      label: t("performance.filter_revision_scope"),
      defaultValue: "current",
      options: [
        { value: "current", label: t("performance.current_revision") },
        { value: "all", label: t("performance.all_revisions") }
      ]
    },
    { name: "event_name", label: t("performance.filter_event"), placeholder: "syrus.performance.slow_request" },
    { name: "request_id", label: t("performance.filter_request_id") },
    { name: "trace_id", label: t("performance.filter_trace_id") },
    { name: "job_class", label: t("performance.filter_job_class"), placeholder: "PollRepositoryJob" },
    { name: "path", label: t("performance.filter_path"), placeholder: "/api/v1/app/..." },
    { name: "controller", label: t("performance.filter_controller") },
    { name: "action", label: t("performance.filter_action") },
    { name: "sql_fingerprint", label: t("performance.filter_sql_fingerprint") }
  ]
}

const performanceFilterLink = buildFlatFilterLink(
  ["app_revision", "since", "until", "revision_scope", "event_name", "request_id", "trace_id", "job_class", "path", "controller", "action", "sql_fingerprint"],
  (params) => {
    if (!params.has("revision_scope")) params.set("revision_scope", "current")
    if (!params.has("since")) params.set("since", "1h")
  }
)

export function AdminPerformance() {
  const { t } = useT("syrus_dev")
  const location = useLocation()
  const search = normalizedSearch(location.search)
  usePageTitle(t("page_title_performance"))
  const performance = useQuery({
    queryKey: ["admin", "performance", search],
    queryFn: () => fetchAdminPerformance(search)
  })

  return (
    <Page.Root aria-label={t("performance.aria")} gutter="responsive" size="wide">
      <Page.Header className="flex items-end justify-between gap-4 border-b border-border pb-4">
        <Page.HeadingGroup>
          <Text as="p" muted variant="label">
            {t("section_label")}
          </Text>
          <Page.Title className="mt-1">{t("performance.heading")}</Page.Title>
        </Page.HeadingGroup>
        <Toolbar className="shrink-0">
          <Button disabled={performance.isFetching} onClick={() => void performance.refetch()} variant="secondary">
            {performance.isFetching ? t("performance.refreshing") : t("performance.refresh")}
          </Button>
        </Toolbar>
      </Page.Header>

      <AdminEventFilterBar
        buildLink={performanceFilterLink}
        clearLabel={t("performance.clear_filters")}
        filter={performance.data?.filter}
        filterSchema={performance.data?.filter_schema}
        fields={performanceFilterFields(t)}
        search={search}
        searchLabel={t("performance.search")}
      />

      {performance.isPending ? <PanelMessage>{t("performance.loading")}</PanelMessage> : null}
      {performance.isError ? <PanelMessage tone="error">{errorMessage(performance.error, t("performance.error_load"))}</PanelMessage> : null}
      {performance.isSuccess ? <PerformanceView payload={performance.data} search={search} /> : null}
    </Page.Root>
  )
}

export default AdminPerformance

function PerformanceView({ payload, search }: { payload: AdminPerformancePayload; search: string }) {
  const { t } = useT("syrus_dev")
  const eventCount = payload.event_count
  const [activeTab, setActiveTab] = useState<PerformanceTab>("overview")
  const [explainSqlText, setExplainSqlText] = useState<string | null>(null)
  const [requestDetail, setRequestDetail] = useState<SlowRequestSummary | null>(null)
  const [browserDetail, setBrowserDetail] = useState<BrowserTraceSummary | null>(null)
  const eventParams = new URLSearchParams(search)
  if (requestDetail) {
    eventParams.set("event_name", "syrus.performance.slow_request")
    if (requestDetail.method) eventParams.set("method", requestDetail.method)
    if (requestDetail.path) eventParams.set("path", requestDetail.path)
    if (requestDetail.controller) eventParams.set("controller", requestDetail.controller)
    if (requestDetail.action) eventParams.set("action", requestDetail.action)
  } else if (browserDetail) {
    eventParams.set("event_name", "syrus.performance.browser_trace")
    eventParams.set("name", browserDetail.name)
    if (browserDetail.path) eventParams.set("path", browserDetail.path)
  }
  const eventSearch = `?${eventParams.toString()}`
  const eventDetails = useQuery({
    queryKey: ["admin", "performance", "events", eventSearch],
    queryFn: () => fetchAdminPerformanceEvents(eventSearch),
    enabled: activeTab === "events" || Boolean(requestDetail) || Boolean(browserDetail)
  })
  const events = eventDetails.data?.events ?? []
  const openExplain = (sql: string) => {
    setRequestDetail(null)
    setBrowserDetail(null)
    setExplainSqlText(sql)
  }

  const samples = payload.summaries.sql_fingerprints
    .slice(0, activeTab === "overview" ? OVERVIEW_ROW_LIMIT : undefined)
    .flatMap((row, index) =>
      row.sample_sql ? [{ id: String(index), label: [row.name, row.fingerprint].filter(Boolean).join(" · "), run: () => openExplain(row.sample_sql!) }] : []
    )
  return (
    <div className="space-y-6">
      {["overview", "sql"].includes(activeTab) && !requestDetail && !browserDetail && !explainSqlText && (
        <Panel
          id={activeTab}
          revision={JSON.stringify([activeTab, payload.summaries.sql_fingerprints])}
          title={t("commands.actions")}
          error={t("commands.error")}
          items={[
            {
              key: "explain",
              inventory: 561,
              group: t("commands.analytics"),
              label: t("commands.explain"),
              flow: "picker",
              options: samples,
              disabled: samples.length ? undefined : t("commands.noSample")
            }
          ]}
        />
      )}
      <section aria-label={t("performance.aria_summary")} className="grid gap-3 md:grid-cols-2 xl:grid-cols-5">
        <Metric title={t("performance.enabled")} value={payload.enabled ? t("performance.yes") : t("performance.no")} tone={payload.enabled ? "ok" : "warn"} />
        <Metric title={t("performance.events")} value={eventCount} context={t("performance.events_context", { max: payload.storage.max_events })} />
        <Metric
          title={t("performance.revision")}
          value={payload.revision_scope === "all" ? t("performance.all_revisions_short") : shortRevision(payload.current_revision)}
          context={payload.revision_scope === "all" ? t("performance.all_revisions_context") : t("performance.current_revision_context")}
        />
        <Metric
          title={t("performance.storage")}
          value={payload.storage.kind}
          context={t("performance.retention", { hours: Math.round(payload.storage.expires_in_seconds / 3600) })}
        />
        <Metric
          title={t("performance.thresholds")}
          value={formatMs(payload.thresholds.slow_request_ms)}
          context={t("performance.threshold_context", {
            job: formatMs(payload.thresholds.slow_job_ms),
            phase: formatMs(payload.thresholds.slow_phase_ms),
            sql: formatMs(payload.thresholds.slow_sql_ms),
            request_sql: formatMs(payload.thresholds.request_sql_duration_ms),
            request_sql_count: payload.thresholds.request_sql_count_threshold
          })}
        />
      </section>

      <Page.Nav>
        <nav aria-label={t("performance.tabs_aria")} className="flex flex-wrap gap-2">
          {PERFORMANCE_TABS.map((tab) => (
            <button className={tabButtonClass(activeTab === tab)} key={tab} onClick={() => setActiveTab(tab)} type="button">
              {t(`performance.tab_${tab}`)}
            </button>
          ))}
        </nav>
      </Page.Nav>

      {activeTab === "overview" ? (
        <>
          <RegressionTable payload={payload} />
          <BrowserTracesTable onInspect={setBrowserDetail} rows={(payload.summaries.browser_traces ?? []).slice(0, OVERVIEW_ROW_LIMIT)} />
          <SlowRequestsTable onInspect={setRequestDetail} rows={payload.summaries.slow_requests.slice(0, OVERVIEW_ROW_LIMIT)} />
          <SlowJobsTable rows={(payload.summaries.slow_jobs ?? []).slice(0, OVERVIEW_ROW_LIMIT)} />
          <SqlFingerprintsTable onExplain={openExplain} rows={payload.summaries.sql_fingerprints.slice(0, OVERVIEW_ROW_LIMIT)} />
          <SlowPhasesTable rows={payload.summaries.slow_phases.slice(0, OVERVIEW_ROW_LIMIT)} />
        </>
      ) : null}
      {activeTab === "browser" ? <BrowserTracesTable onInspect={setBrowserDetail} rows={payload.summaries.browser_traces ?? []} /> : null}
      {activeTab === "requests" ? <SlowRequestsTable onInspect={setRequestDetail} rows={payload.summaries.slow_requests} /> : null}
      {activeTab === "jobs" ? <SlowJobsTable rows={payload.summaries.slow_jobs ?? []} /> : null}
      {activeTab === "sql" ? <SqlFingerprintsTable onExplain={openExplain} rows={payload.summaries.sql_fingerprints} /> : null}
      {activeTab === "phases" ? <SlowPhasesTable rows={payload.summaries.slow_phases} /> : null}
      {activeTab === "events" ? <EventsTable rows={events} /> : null}
      {requestDetail ? <SlowRequestSqlModal events={events} onClose={() => setRequestDetail(null)} onExplain={openExplain} request={requestDetail} /> : null}
      {browserDetail ? <BrowserTraceModal events={events} onClose={() => setBrowserDetail(null)} trace={browserDetail} /> : null}
      {explainSqlText ? <SqlExplainModal initialSql={explainSqlText} onClose={() => setExplainSqlText(null)} /> : null}
    </div>
  )
}

function RegressionTable({ payload }: { payload: AdminPerformancePayload }) {
  const { t } = useT("syrus_dev")
  const rows = [
    ...comparisonRows(t("performance.slow_requests"), payload.baseline?.comparisons?.slow_requests ?? []),
    ...comparisonRows(t("performance.slow_jobs"), payload.baseline?.comparisons?.slow_jobs ?? []),
    ...comparisonRows(t("performance.slow_phases"), payload.baseline?.comparisons?.slow_phases ?? []),
    ...comparisonRows(t("performance.browser_traces"), payload.baseline?.comparisons?.browser_traces ?? []),
    ...comparisonRows(t("performance.sql_fingerprints"), payload.baseline?.comparisons?.sql_fingerprints ?? [])
  ]
    .filter((row) => row.status !== "unchanged")
    .slice(0, 20)

  const title = payload.baseline?.revision
    ? t("performance.regressions_with_baseline", { revision: shortRevision(payload.baseline.revision) })
    : t("performance.regressions")

  type RegressionRow = (typeof rows)[number]
  const columns: PerformanceColumnDef<RegressionRow>[] = [
    {
      key: "kind",
      label: t("performance.col_kind"),
      required: true,
      sortKey: "kind",
      sortValue: (row) => row.kind,
      cellClassName: "whitespace-nowrap font-medium text-gray-600 dark:text-gray-300",
      renderCell: (row) => row.kind
    },
    {
      key: "item",
      label: t("performance.col_item"),
      sortKey: "item",
      sortValue: (row) => row.label,
      cellClassName: "max-w-3xl font-mono text-gray-900 dark:text-gray-100",
      renderCell: (row) => (
        <div className="truncate" title={row.label}>
          {row.label}
        </div>
      )
    },
    {
      key: "status",
      label: t("performance.col_status"),
      sortKey: "status",
      sortValue: (row) => row.status,
      cellClassName: "whitespace-nowrap",
      renderCell: (row) => <span className={comparisonPillClass(row.status)}>{row.status}</span>
    },
    {
      key: "current",
      label: t("performance.col_current"),
      align: "right",
      sortKey: "current",
      sortValue: (row) => row.current_average_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => formatMs(row.current_average_duration_ms)
    },
    {
      key: "baseline",
      label: t("performance.col_baseline"),
      align: "right",
      sortKey: "baseline",
      sortValue: (row) => row.baseline_average_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => formatMs(row.baseline_average_duration_ms)
    },
    {
      key: "delta",
      label: t("performance.col_delta"),
      align: "right",
      sortKey: "delta",
      sortValue: (row) => row.delta_average_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: formatDelta
    },
    {
      key: "count",
      label: t("performance.col_count"),
      align: "right",
      sortKey: "count",
      sortValue: (row) => row.current_count,
      cellClassName: numberCellClass(),
      renderCell: (row) => `${row.current_count} / ${row.baseline_count ?? "-"}`
    }
  ]

  return (
    <ConfigurablePerformanceTable
      columns={columns}
      defaultSort={{ column: "delta", direction: "desc" }}
      empty={payload.baseline?.revision ? t("performance.no_regressions") : t("performance.no_baseline")}
      getRowKey={(row) => `${row.kind}-${row.key}`}
      rows={rows}
      storageKey="syrus.admin.performance.regressions.visible_columns"
      title={title}
    />
  )
}

function comparisonRows(kind: string, rows: PerformanceComparison[]) {
  return rows.map((row) => ({ ...row, kind }))
}

function comparisonPillClass(status: PerformanceComparison["status"]) {
  const base = "inline-flex rounded-full px-2 py-0.5 font-medium"
  if (status === "regressed") return `${base} bg-red-50 text-red-700 ring-1 ring-red-200 dark:bg-red-950/40 dark:text-red-300 dark:ring-red-800`
  if (status === "improved")
    return `${base} bg-emerald-50 text-emerald-700 ring-1 ring-emerald-200 dark:bg-emerald-950/40 dark:text-emerald-300 dark:ring-emerald-800`
  if (status === "new") return `${base} bg-amber-50 text-amber-700 ring-1 ring-amber-200 dark:bg-amber-950/40 dark:text-amber-300 dark:ring-amber-800`
  return `${base} bg-gray-100 text-gray-600 ring-1 ring-gray-200 dark:bg-gray-800 dark:text-gray-300 dark:ring-gray-700`
}

function SlowRequestsTable({ onInspect, rows }: { onInspect: (row: SlowRequestSummary) => void; rows: SlowRequestSummary[] }) {
  const { t } = useT("syrus_dev")
  const columns: PerformanceColumnDef<SlowRequestSummary>[] = [
    {
      key: "request",
      label: t("performance.col_request"),
      required: true,
      sortKey: "request",
      sortValue: (row) => `${row.method} ${row.path}`,
      cellClassName: "max-w-xl",
      renderCell: (row) => (
        <>
          <div className="font-mono text-xs text-gray-900 dark:text-gray-100">
            {row.method} {row.path}
          </div>
          <div className="mt-1 text-xs text-gray-500 dark:text-gray-400">
            {row.controller}#{row.action}
          </div>
        </>
      )
    },
    {
      key: "count",
      label: t("performance.col_count"),
      align: "right",
      sortKey: "count",
      sortValue: (row) => row.count,
      cellClassName: numberCellClass(),
      renderCell: (row) => row.count
    },
    {
      key: "total",
      label: t("performance.col_total"),
      align: "right",
      sortKey: "total",
      sortValue: (row) => row.total_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => formatMs(row.total_duration_ms)
    },
    {
      key: "avg",
      label: t("performance.col_avg"),
      align: "right",
      sortKey: "avg",
      sortValue: (row) => row.average_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => formatMs(row.average_duration_ms)
    },
    {
      key: "max",
      label: t("performance.col_max"),
      align: "right",
      sortKey: "max",
      sortValue: (row) => row.max_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => formatMs(row.max_duration_ms)
    },
    {
      key: "sql",
      label: t("performance.col_sql"),
      align: "right",
      sortKey: "sql",
      sortValue: (row) => row.average_sql_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => `${row.average_sql_count ?? "-"} / ${formatMs(row.average_sql_duration_ms)}`
    },
    {
      key: "last_seen",
      label: t("performance.col_last_seen"),
      sortKey: "last_seen",
      sortValue: (row) => row.last_seen_at ?? "",
      cellClassName: "text-gray-600 dark:text-gray-300",
      renderCell: (row) => formatDate(row.last_seen_at)
    },
    {
      key: "actions",
      label: t("performance.col_actions"),
      align: "right",
      pin: "end",
      required: true,
      cellClassName: "whitespace-nowrap",
      renderCell: (row) => (
        <button className={smallActionClass()} onClick={() => onInspect(row)} type="button">
          {t("performance.details")}
        </button>
      )
    }
  ]
  return (
    <ConfigurablePerformanceTable
      columns={columns}
      defaultSort={{ column: "total", direction: "desc" }}
      empty={t("performance.no_slow_requests")}
      getRowKey={(row) => `${row.method}-${row.path}-${row.controller}-${row.action}`}
      rows={rows}
      storageKey="syrus.admin.performance.slow_requests.visible_columns"
      title={t("performance.slow_requests")}
    />
  )
}

function SlowJobsTable({ rows }: { rows: SlowJobSummary[] }) {
  const { t } = useT("syrus_dev")
  const columns: PerformanceColumnDef<SlowJobSummary>[] = [
    {
      key: "job",
      label: t("performance.col_job"),
      required: true,
      sortKey: "job",
      sortValue: (row) => row.job_class ?? "",
      cellClassName: "max-w-xl",
      renderCell: (row) => (
        <>
          <div className="font-mono text-xs text-gray-900 dark:text-gray-100">{row.job_class ?? "-"}</div>
          {row.recent_trigger_reasons?.length ? (
            <div className="mt-1 text-xs text-gray-500 dark:text-gray-400">
              {t("performance.triggered_by", { reasons: row.recent_trigger_reasons.join(", ") })}
            </div>
          ) : null}
        </>
      )
    },
    {
      key: "queue",
      label: t("performance.col_queue"),
      sortKey: "queue",
      sortValue: (row) => row.queue_name ?? "",
      cellClassName: "whitespace-nowrap font-mono text-gray-600 dark:text-gray-300",
      renderCell: (row) => row.queue_name ?? "-"
    },
    {
      key: "count",
      label: t("performance.col_count"),
      align: "right",
      sortKey: "count",
      sortValue: (row) => row.count,
      cellClassName: numberCellClass(),
      renderCell: (row) => row.count
    },
    {
      key: "total",
      label: t("performance.col_total"),
      align: "right",
      sortKey: "total",
      sortValue: (row) => row.total_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => formatMs(row.total_duration_ms)
    },
    {
      key: "avg",
      label: t("performance.col_avg"),
      align: "right",
      sortKey: "avg",
      sortValue: (row) => row.average_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => formatMs(row.average_duration_ms)
    },
    {
      key: "max",
      label: t("performance.col_max"),
      align: "right",
      sortKey: "max",
      sortValue: (row) => row.max_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => formatMs(row.max_duration_ms)
    },
    {
      key: "sql",
      label: t("performance.col_sql"),
      align: "right",
      sortKey: "sql",
      sortValue: (row) => row.average_sql_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => `${row.average_sql_count ?? "-"} / ${formatMs(row.average_sql_duration_ms)}`
    },
    {
      key: "recent_job",
      label: t("performance.col_recent_job"),
      sortKey: "recent_job",
      sortValue: (row) => row.recent_active_job_id ?? "",
      cellClassName: "whitespace-nowrap font-mono text-gray-600 dark:text-gray-300",
      renderCell: (row) => row.recent_active_job_id ?? "-"
    },
    {
      key: "last_seen",
      label: t("performance.col_last_seen"),
      sortKey: "last_seen",
      sortValue: (row) => row.last_seen_at ?? "",
      cellClassName: "whitespace-nowrap text-gray-600 dark:text-gray-300",
      renderCell: (row) => formatDate(row.last_seen_at)
    }
  ]
  return (
    <ConfigurablePerformanceTable
      columns={columns}
      defaultSort={{ column: "total", direction: "desc" }}
      empty={t("performance.no_slow_jobs")}
      getRowKey={(row) => `${row.job_class}-${row.queue_name}`}
      rows={rows}
      storageKey="syrus.admin.performance.slow_jobs.visible_columns"
      title={t("performance.slow_jobs")}
    />
  )
}

function SlowRequestSqlModal({
  events,
  onClose,
  onExplain,
  request
}: {
  events: PerformanceEvent[]
  onClose: () => void
  onExplain: (sql: string) => void
  request: SlowRequestSummary
}) {
  const { t } = useT("syrus_dev")
  const requestEvents = events
    .filter((event) => event.event === "syrus.performance.slow_request")
    .filter(
      (event) => event.method === request.method && event.path === request.path && event.controller === request.controller && event.action === request.action
    )
    .sort((a, b) => (b.occurred_at ?? "").localeCompare(a.occurred_at ?? ""))
  const phasesByRequestId = events
    .filter((event) => event.event === "syrus.performance.slow_phase" && event.request_id)
    .reduce<Record<string, PerformanceEvent[]>>((grouped, event) => {
      const requestId = event.request_id
      if (!requestId) return grouped
      grouped[requestId] ||= []
      grouped[requestId].push(event)
      return grouped
    }, {})

  return (
    <div
      aria-label={t("performance.request_sql_modal_aria")}
      aria-modal="true"
      className="fixed inset-0 z-50 flex items-center justify-center bg-black/40 p-4"
      role="dialog"
    >
      <section className="flex max-h-[90vh] w-full max-w-6xl flex-col overflow-hidden rounded border border-gray-200 bg-white shadow-xl dark:border-gray-700 dark:bg-gray-950">
        <header className="flex items-start justify-between gap-4 border-b border-gray-200 px-5 py-4 dark:border-gray-700">
          <div className="min-w-0">
            <h2 className="text-lg font-semibold text-gray-900 dark:text-gray-100">{t("performance.request_sql_heading")}</h2>
            <p className="mt-1 truncate font-mono text-sm text-gray-600 dark:text-gray-300" title={`${request.method} ${request.path}`}>
              {request.method} {request.path}
            </p>
            <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">
              {request.controller}#{request.action}
            </p>
          </div>
          <button className={secondaryActionClass()} onClick={onClose} type="button">
            {t("performance.close")}
          </button>
        </header>
        <div className="border-b border-gray-200 px-5 py-3 text-sm text-gray-600 dark:border-gray-700 dark:text-gray-300">
          {t("performance.request_sql_help")}
        </div>
        <div className="min-h-0 flex-1 space-y-4 overflow-auto p-5">
          {requestEvents.length > 0 ? (
            requestEvents.map((event, index) => (
              <article
                className="overflow-hidden rounded border border-gray-200 dark:border-gray-700"
                key={`${event.request_id ?? event.occurred_at}-${index}`}
              >
                <div className="flex flex-wrap items-center justify-between gap-3 border-b border-gray-200 bg-gray-50 px-4 py-3 text-xs text-gray-600 dark:border-gray-700 dark:bg-gray-900 dark:text-gray-300">
                  <div className="font-mono">{event.request_id || t("performance.request_without_id")}</div>
                  <div>
                    {formatDate(event.occurred_at)} · {formatMs(event.duration_ms)} ·{" "}
                    {t("performance.sql_context", { count: event.sql_count ?? 0, duration: formatMs(event.sql_duration_ms) })} ·{" "}
                    {(event.trigger_reasons ?? []).join(", ") || "-"}
                  </div>
                </div>
                <div className="space-y-4 p-4">
                  <RequestPhasesTable onExplain={onExplain} phases={event.request_id ? (phasesByRequestId[event.request_id] ?? []) : []} />
                  <div>
                    <h3 className="mb-2 text-xs font-semibold uppercase text-gray-500 dark:text-gray-400">{t("performance.request_sql_queries")}</h3>
                    <RequestSqlTable fingerprints={event.top_sql_fingerprints ?? []} onExplain={onExplain} />
                  </div>
                </div>
              </article>
            ))
          ) : (
            <PanelMessage>{t("performance.request_sql_no_events")}</PanelMessage>
          )}
        </div>
      </section>
    </div>
  )
}

function RequestPhasesTable({ onExplain, phases }: { onExplain: (sql: string) => void; phases: PerformanceEvent[] }) {
  const { t } = useT("syrus_dev")
  const sortedPhases = [...phases].sort((a, b) => (b.duration_ms ?? 0) - (a.duration_ms ?? 0))
  if (sortedPhases.length === 0) return <PanelMessage>{t("performance.request_sql_no_phases")}</PanelMessage>

  return (
    <div>
      <h3 className="mb-2 text-xs font-semibold uppercase text-gray-500 dark:text-gray-400">{t("performance.request_sql_phases")}</h3>
      <div className="space-y-3">
        {sortedPhases.map((phase, index) => (
          <article className="overflow-hidden rounded border border-gray-200 dark:border-gray-700" key={`${phase.phase}-${phase.occurred_at}-${index}`}>
            <div className="grid gap-3 border-b border-gray-200 bg-gray-50 px-4 py-3 text-xs text-gray-600 dark:border-gray-700 dark:bg-gray-900 dark:text-gray-300 md:grid-cols-[minmax(0,1fr)_auto_auto_auto]">
              <div className="min-w-0">
                <div className="truncate font-mono text-gray-900 dark:text-gray-100" title={phase.phase ?? undefined}>
                  {phase.phase ?? "-"}
                </div>
                <div className="mt-1 truncate" title={compactJson(phase.metadata)}>
                  {compactJson(phase.metadata)}
                </div>
              </div>
              <div className="font-mono">{formatMs(phase.duration_ms)}</div>
              <div className="font-mono">
                {t("performance.phase_sql_context", {
                  total_count: phase.sql_count ?? 0,
                  total_duration: formatMs(phase.sql_duration_ms),
                  self_count: phase.self_sql_count ?? 0,
                  self_duration: formatMs(phase.self_sql_duration_ms)
                })}
              </div>
              <div className="font-mono">{formatDate(phase.occurred_at)}</div>
            </div>
            <RequestSqlTable
              fingerprints={(phase.self_top_sql_fingerprints?.length ? phase.self_top_sql_fingerprints : phase.top_sql_fingerprints) ?? []}
              onExplain={onExplain}
            />
          </article>
        ))}
      </div>
    </div>
  )
}

function RequestSqlTable({
  fingerprints,
  onExplain
}: {
  fingerprints: NonNullable<PerformanceEvent["top_sql_fingerprints"]>
  onExplain: (sql: string) => void
}) {
  const { t } = useT("syrus_dev")
  if (fingerprints.length === 0) return <PanelMessage>{t("performance.request_sql_no_fingerprints")}</PanelMessage>

  return (
    <PerformanceDataTable>
      <DataTable.Header>
        <DataTable.Row>
          <DataTable.HeadCell>{t("performance.col_sql")}</DataTable.HeadCell>
          <DataTable.HeadCell align="right">{t("performance.col_count")}</DataTable.HeadCell>
          <DataTable.HeadCell align="right">{t("performance.col_total")}</DataTable.HeadCell>
          <DataTable.HeadCell align="right">{t("performance.col_avg")}</DataTable.HeadCell>
          <DataTable.HeadCell align="right">{t("performance.col_max")}</DataTable.HeadCell>
          <DataTable.HeadCell align="right">{t("performance.col_actions")}</DataTable.HeadCell>
        </DataTable.Row>
      </DataTable.Header>
      <DataTable.Body>
        {fingerprints.map((row, index) => {
          const count = row.count ?? 0
          const total = row.total_duration_ms ?? null
          const average = total != null && count > 0 ? total / count : null
          return (
            <DataTable.Row key={`${row.fingerprint}-${index}`}>
              <DataTable.Cell className="max-w-4xl">
                <div className="text-xs font-medium text-gray-700 dark:text-gray-200">{row.name || t("performance.sql_unknown")}</div>
                <div className="mt-1 max-h-20 overflow-hidden break-words font-mono text-xs text-gray-600 dark:text-gray-300">
                  {row.sample_sql || row.fingerprint}
                </div>
              </DataTable.Cell>
              <NumberCell value={count || "-"} />
              <NumberCell value={formatMs(total)} />
              <NumberCell value={formatMs(average)} />
              <NumberCell value={formatMs(row.max_duration_ms)} />
              <DataTable.Cell align="right" className="whitespace-nowrap">
                <button className={smallActionClass()} disabled={!row.sample_sql} onClick={() => row.sample_sql && onExplain(row.sample_sql)} type="button">
                  {t("performance.explain")}
                </button>
              </DataTable.Cell>
            </DataTable.Row>
          )
        })}
      </DataTable.Body>
    </PerformanceDataTable>
  )
}

function SlowPhasesTable({ rows }: { rows: SlowPhaseSummary[] }) {
  const { t } = useT("syrus_dev")
  const columns: PerformanceColumnDef<SlowPhaseSummary>[] = [
    {
      key: "phase",
      label: t("performance.col_phase"),
      required: true,
      sortKey: "phase",
      sortValue: (row) => row.phase,
      cellClassName: "font-mono text-gray-900 dark:text-gray-100",
      renderCell: (row) => row.phase
    },
    {
      key: "count",
      label: t("performance.col_count"),
      align: "right",
      sortKey: "count",
      sortValue: (row) => row.count,
      cellClassName: numberCellClass(),
      renderCell: (row) => row.count
    },
    {
      key: "total",
      label: t("performance.col_total"),
      align: "right",
      sortKey: "total",
      sortValue: (row) => row.total_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => formatMs(row.total_duration_ms)
    },
    {
      key: "avg",
      label: t("performance.col_avg"),
      align: "right",
      sortKey: "avg",
      sortValue: (row) => row.average_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => formatMs(row.average_duration_ms)
    },
    {
      key: "max",
      label: t("performance.col_max"),
      align: "right",
      sortKey: "max",
      sortValue: (row) => row.max_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => formatMs(row.max_duration_ms)
    },
    {
      key: "metadata",
      label: t("performance.col_metadata"),
      sortKey: "metadata",
      sortValue: (row) => compactJson(row.recent_metadata),
      cellClassName: "max-w-md overflow-hidden font-mono text-gray-600 dark:text-gray-300",
      renderCell: (row) => {
        const metadata = compactJson(row.recent_metadata)
        return (
          <div className="truncate" title={metadata !== "-" ? metadata : undefined}>
            {metadata}
          </div>
        )
      }
    },
    {
      key: "last_seen",
      label: t("performance.col_last_seen"),
      sortKey: "last_seen",
      sortValue: (row) => row.last_seen_at ?? "",
      cellClassName: "whitespace-nowrap text-gray-600 dark:text-gray-300",
      renderCell: (row) => formatDate(row.last_seen_at)
    }
  ]
  return (
    <ConfigurablePerformanceTable
      columns={columns}
      defaultSort={{ column: "total", direction: "desc" }}
      empty={t("performance.no_slow_phases")}
      getRowKey={(row) => row.phase}
      rows={rows}
      storageKey="syrus.admin.performance.slow_phases.visible_columns"
      title={t("performance.slow_phases")}
    />
  )
}

function BrowserTracesTable({ onInspect, rows }: { onInspect: (row: BrowserTraceSummary) => void; rows: BrowserTraceSummary[] }) {
  const { t } = useT("syrus_dev")
  const columns: PerformanceColumnDef<BrowserTraceSummary>[] = [
    {
      key: "trace",
      label: t("performance.col_trace"),
      required: true,
      sortKey: "trace",
      sortValue: (row) => `${row.name} ${row.path}`,
      cellClassName: "max-w-xl",
      renderCell: (row) => (
        <>
          <div className="font-mono text-xs text-gray-900 dark:text-gray-100">{row.name}</div>
          <div className="mt-1 truncate font-mono text-xs text-gray-500 dark:text-gray-400" title={row.path ?? undefined}>
            {row.path ?? "-"}
          </div>
        </>
      )
    },
    {
      key: "count",
      label: t("performance.col_count"),
      align: "right",
      sortKey: "count",
      sortValue: (row) => row.count,
      cellClassName: numberCellClass(),
      renderCell: (row) => row.count
    },
    {
      key: "total",
      label: t("performance.col_browser_total"),
      align: "right",
      sortKey: "total",
      sortValue: (row) => row.total_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => formatMs(row.total_duration_ms)
    },
    {
      key: "avg",
      label: t("performance.col_browser_avg"),
      align: "right",
      sortKey: "avg",
      sortValue: (row) => row.average_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => formatMs(row.average_duration_ms)
    },
    {
      key: "max",
      label: t("performance.col_browser_max"),
      align: "right",
      sortKey: "max",
      sortValue: (row) => row.max_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => formatMs(row.max_duration_ms)
    },
    {
      key: "backend_api",
      label: t("performance.col_backend_api"),
      align: "right",
      sortKey: "backend_api",
      sortValue: (row) => row.average_api_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => `${formatMs(row.average_api_duration_ms)} / ${formatMs(row.max_api_duration_ms)}`
    },
    {
      key: "frontend_overhead",
      label: t("performance.col_frontend_overhead"),
      align: "right",
      sortKey: "frontend_overhead",
      sortValue: (row) => frontendOverhead(row.average_duration_ms, row.average_api_duration_ms),
      cellClassName: numberCellClass(),
      renderCell: (row) =>
        `${formatMs(frontendOverhead(row.average_duration_ms, row.average_api_duration_ms))} / ${formatMs(frontendOverhead(row.max_duration_ms, row.max_api_duration_ms))}`
    },
    {
      key: "spans",
      label: t("performance.col_spans"),
      align: "right",
      sortKey: "spans",
      sortValue: (row) => row.average_span_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => `${formatMs(row.average_span_duration_ms)} / ${formatMs(row.max_span_duration_ms)}`
    },
    {
      key: "request_ids",
      label: t("performance.col_request_ids"),
      sortKey: "request_ids",
      sortValue: (row) => row.recent_api_request_ids.join(", "),
      cellClassName: "max-w-md font-mono text-gray-600 dark:text-gray-300",
      renderCell: (row) => (
        <div className="truncate" title={row.recent_api_request_ids.join(", ")}>
          {row.recent_api_request_ids.join(", ") || "-"}
        </div>
      )
    },
    {
      key: "last_seen",
      label: t("performance.col_last_seen"),
      sortKey: "last_seen",
      sortValue: (row) => row.last_seen_at ?? "",
      cellClassName: "whitespace-nowrap text-gray-600 dark:text-gray-300",
      renderCell: (row) => formatDate(row.last_seen_at)
    },
    {
      key: "actions",
      label: t("performance.col_actions"),
      align: "right",
      pin: "end",
      required: true,
      cellClassName: "whitespace-nowrap",
      renderCell: (row) => (
        <button
          aria-label={t("performance.browser_trace_details_action", { name: row.name })}
          className={smallActionClass()}
          onClick={() => onInspect(row)}
          type="button"
        >
          {t("performance.details")}
        </button>
      )
    }
  ]
  return (
    <ConfigurablePerformanceTable
      columns={columns}
      defaultSort={{ column: "total", direction: "desc" }}
      empty={t("performance.no_browser_traces")}
      getRowKey={(row) => `${row.name}-${row.path}`}
      rows={rows}
      storageKey="syrus.admin.performance.browser_traces.visible_columns"
      title={t("performance.browser_traces")}
    />
  )
}

function BrowserTraceModal({ events, onClose, trace }: { events: PerformanceEvent[]; onClose: () => void; trace: BrowserTraceSummary }) {
  const { t } = useT("syrus_dev")
  const traceEvents = events
    .filter((event) => event.event === "syrus.performance.browser_trace")
    .filter((event) => event.name === trace.name && event.path === trace.path)
    .sort((a, b) => (b.occurred_at ?? "").localeCompare(a.occurred_at ?? ""))

  return (
    <div
      aria-label={t("performance.browser_trace_modal_aria")}
      aria-modal="true"
      className="fixed inset-0 z-50 flex items-center justify-center bg-black/40 p-4"
      role="dialog"
    >
      <section className="flex max-h-[90vh] w-full max-w-6xl flex-col overflow-hidden rounded border border-gray-200 bg-white shadow-xl dark:border-gray-700 dark:bg-gray-950">
        <header className="flex items-start justify-between gap-4 border-b border-gray-200 px-5 py-4 dark:border-gray-700">
          <div className="min-w-0">
            <h2 className="text-lg font-semibold text-gray-900 dark:text-gray-100">{t("performance.browser_trace_heading")}</h2>
            <p className="mt-1 truncate font-mono text-sm text-gray-600 dark:text-gray-300" title={trace.path ?? undefined}>
              {trace.name} · {trace.path ?? "-"}
            </p>
          </div>
          <button className={secondaryActionClass()} onClick={onClose} type="button">
            {t("performance.close")}
          </button>
        </header>
        <div className="border-b border-gray-200 px-5 py-3 text-sm text-gray-600 dark:border-gray-700 dark:text-gray-300">
          {t("performance.browser_trace_help")}
        </div>
        <div className="min-h-0 flex-1 space-y-4 overflow-auto p-5">
          {traceEvents.length > 0 ? (
            traceEvents.map((event, index) => (
              <article className="overflow-hidden rounded border border-gray-200 dark:border-gray-700" key={`${event.trace_id ?? event.occurred_at}-${index}`}>
                <div className="flex flex-wrap items-center justify-between gap-3 border-b border-gray-200 bg-gray-50 px-4 py-3 text-xs text-gray-600 dark:border-gray-700 dark:bg-gray-900 dark:text-gray-300">
                  <div className="font-mono">{event.trace_id || t("performance.trace_without_id")}</div>
                  <div>
                    {formatDate(event.occurred_at)} · {formatMs(event.duration_ms)}
                  </div>
                </div>
                <BrowserTraceDetailTables event={event} />
              </article>
            ))
          ) : (
            <PanelMessage>{t("performance.browser_trace_no_events")}</PanelMessage>
          )}
        </div>
      </section>
    </div>
  )
}

function BrowserTraceDetailTables({ event }: { event: PerformanceEvent }) {
  const { t } = useT("syrus_dev")
  return (
    <div className="space-y-4 p-4">
      <div>
        <h3 className="mb-2 text-xs font-semibold uppercase text-gray-500 dark:text-gray-400">{t("performance.browser_trace_spans")}</h3>
        <SimpleRowsTable
          empty={t("performance.browser_trace_no_spans")}
          rows={(event.spans ?? []).map((span) => ({
            [t("performance.col_name")]: span.name || "-",
            [t("performance.col_duration")]: formatMs(span.duration_ms),
            [t("performance.col_metadata")]: compactJson(span.metadata)
          }))}
        />
      </div>
      <div>
        <h3 className="mb-2 text-xs font-semibold uppercase text-gray-500 dark:text-gray-400">{t("performance.browser_trace_api")}</h3>
        <SimpleRowsTable
          empty={t("performance.browser_trace_no_api")}
          rows={(event.api_requests ?? []).map((request) => ({
            [t("performance.col_name")]: request.name || "-",
            [t("performance.col_request")]: request.path || "-",
            [t("performance.col_request_ids")]: request.request_id || "-",
            [t("performance.col_duration")]: formatMs(request.duration_ms),
            [t("performance.col_status")]: request.status ?? "-"
          }))}
        />
      </div>
    </div>
  )
}

function frontendOverhead(browserDuration: number | null | undefined, apiDuration: number | null | undefined) {
  if (browserDuration == null || apiDuration == null) return null
  return Math.max(0, browserDuration - apiDuration)
}

function SqlFingerprintsTable({ onExplain, rows }: { onExplain: (sql: string) => void; rows: SqlFingerprintSummary[] }) {
  const { t } = useT("syrus_dev")
  const columns: PerformanceColumnDef<SqlFingerprintSummary>[] = [
    {
      key: "sql",
      label: t("performance.col_sql"),
      required: true,
      sortKey: "sql",
      sortValue: (row) => row.name || row.fingerprint,
      cellClassName: "max-w-4xl",
      renderCell: (row) => (
        <>
          <div className="text-xs font-medium text-gray-700 dark:text-gray-200">{row.name || t("performance.sql_unknown")}</div>
          <div className="mt-1 max-h-16 overflow-hidden break-words font-mono text-xs text-gray-600 dark:text-gray-300">
            {row.sample_sql || row.fingerprint}
          </div>
        </>
      )
    },
    {
      key: "count",
      label: t("performance.col_count"),
      align: "right",
      sortKey: "count",
      sortValue: (row) => row.count,
      cellClassName: numberCellClass(),
      renderCell: (row) => row.count
    },
    {
      key: "total",
      label: t("performance.col_total"),
      align: "right",
      sortKey: "total",
      sortValue: (row) => row.total_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => formatMs(row.total_duration_ms)
    },
    {
      key: "avg",
      label: t("performance.col_avg"),
      align: "right",
      sortKey: "avg",
      sortValue: (row) => row.average_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => formatMs(row.average_duration_ms)
    },
    {
      key: "max",
      label: t("performance.col_max"),
      align: "right",
      sortKey: "max",
      sortValue: (row) => row.max_duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => formatMs(row.max_duration_ms)
    },
    {
      key: "actions",
      label: t("performance.col_actions"),
      align: "right",
      pin: "end",
      required: true,
      cellClassName: "whitespace-nowrap",
      renderCell: (row) => (
        <button
          className="rounded border border-gray-300 bg-white px-2.5 py-1 text-xs font-medium text-gray-700 hover:bg-gray-50 disabled:cursor-not-allowed disabled:text-gray-400 dark:border-gray-600 dark:bg-gray-900 dark:text-gray-200 dark:hover:bg-gray-800 dark:disabled:text-gray-500"
          disabled={!row.sample_sql}
          onClick={() => row.sample_sql && onExplain(row.sample_sql)}
          type="button"
        >
          {t("performance.explain")}
        </button>
      )
    }
  ]
  return (
    <ConfigurablePerformanceTable
      columns={columns}
      defaultSort={{ column: "total", direction: "desc" }}
      empty={t("performance.no_sql")}
      getRowKey={(row) => row.fingerprint}
      rows={rows}
      storageKey="syrus.admin.performance.sql_fingerprints.visible_columns"
      title={t("performance.sql_fingerprints")}
    />
  )
}

function SqlExplainModal({ initialSql, onClose }: { initialSql: string; onClose: () => void }) {
  const { t } = useT("syrus_dev")
  const [activeTab, setActiveTab] = useState<ExplainModalTab>("visual")
  const [displayedMode, setDisplayedMode] = useState<ExplainMode>("explain")
  const [resultsByMode, setResultsByMode] = useState<Partial<Record<ExplainMode, SqlExplainResult>>>({})
  const mutation = useMutation({
    mutationFn: ({ mode }: { mode: ExplainMode }) => explainSql(initialSql, { analyze: mode === "analyze", timeoutMs: mode === "analyze" ? 1000 : undefined }),
    onSuccess: (nextResult, variables) => {
      setResultsByMode((current) => ({ ...current, [variables.mode]: nextResult }))
      setDisplayedMode(variables.mode)
      setActiveTab("visual")
    }
  })
  const result = resultsByMode[displayedMode] ?? null
  const explainResult = resultsByMode.explain ?? null
  const isLoading = mutation.isPending
  const analyzeSafe = explainResult?.analyze_safe === true || resultsByMode.analyze?.analyze_safe === true
  const analyzeDisabled = isLoading || explainResult == null || !analyzeSafe
  const warning = result?.placeholder_substituted ? [t("performance.explain_placeholder_warning"), ...result.warnings] : (result?.warnings ?? [])
  const showOrRun = (mode: ExplainMode) => {
    if (resultsByMode[mode]) {
      mutation.reset()
      setDisplayedMode(mode)
      setActiveTab("visual")
    } else {
      mutation.mutate({ mode })
    }
  }

  return (
    <div
      aria-label={t("performance.explain_modal_aria")}
      aria-modal="true"
      className="fixed inset-0 z-50 flex items-center justify-center bg-black/40 p-4"
      role="dialog"
    >
      <section className="flex max-h-[90vh] w-full max-w-6xl flex-col overflow-hidden rounded border border-gray-200 bg-white shadow-xl dark:border-gray-700 dark:bg-gray-950">
        <header className="flex items-start justify-between gap-4 border-b border-gray-200 px-5 py-4 dark:border-gray-700">
          <div>
            <h2 className="text-lg font-semibold text-gray-900 dark:text-gray-100">{t("performance.explain_heading")}</h2>
            <p className="mt-1 text-sm text-gray-600 dark:text-gray-300">{t("performance.explain_help")}</p>
          </div>
          <button
            className="rounded border border-gray-300 bg-white px-3 py-1.5 text-sm font-medium text-gray-700 hover:bg-gray-50 dark:border-gray-600 dark:bg-gray-900 dark:text-gray-200 dark:hover:bg-gray-800"
            onClick={onClose}
            type="button"
          >
            {t("performance.close")}
          </button>
        </header>
        <div className="flex flex-wrap items-center justify-between gap-3 border-b border-gray-200 px-5 py-3 dark:border-gray-700">
          <div className="flex flex-wrap gap-2">
            <button className={primaryActionClass()} disabled={isLoading} onClick={() => showOrRun("explain")} type="button">
              {isLoading ? t("performance.explain_running") : t("performance.run_explain")}
            </button>
            <button
              className={secondaryActionClass()}
              disabled={analyzeDisabled}
              onClick={() => showOrRun("analyze")}
              type="button"
              title={explainResult && !analyzeSafe ? explainResult.analyze_safety_reason : t("performance.run_analyze_title")}
            >
              {t("performance.run_analyze")}
            </button>
          </div>
          <div className="text-xs text-gray-500 dark:text-gray-400">
            {result ? t("performance.explain_mode_context", { mode: result.mode, adapter: result.adapter }) : t("performance.explain_not_run")}
          </div>
        </div>
        {mutation.isError ? <PanelMessage tone="error">{errorMessage(mutation.error, t("performance.explain_error"))}</PanelMessage> : null}
        {warning.length > 0 ? (
          <div className="border-b border-amber-200 bg-amber-50 px-5 py-3 text-sm text-amber-800 dark:border-amber-800 dark:bg-amber-950/40 dark:text-amber-200">
            {warning.map((item) => (
              <div key={item}>{item}</div>
            ))}
          </div>
        ) : null}
        {result ? (
          <>
            <nav aria-label={t("performance.explain_tabs_aria")} className="flex flex-wrap gap-2 border-b border-gray-200 px-5 dark:border-gray-700">
              {EXPLAIN_MODAL_TABS.map((tab) => (
                <button className={tabButtonClass(activeTab === tab)} key={tab} onClick={() => setActiveTab(tab)} type="button">
                  {t(`performance.explain_tab_${tab}`)}
                </button>
              ))}
            </nav>
            <div className="min-h-0 flex-1 overflow-auto p-5">
              {activeTab === "visual" ? <VisualPlan result={result} /> : null}
              {activeTab === "table" ? <ExplainRowsTable rows={result.rows} /> : null}
              {activeTab === "json" ? <JsonBlock value={result.json_plan ?? result.rows} /> : null}
              {activeTab === "sql" ? <SqlBlock sql={result.normalized_sql} /> : null}
            </div>
          </>
        ) : (
          <div className="overflow-auto p-5">
            <SqlBlock sql={initialSql} />
          </div>
        )}
      </section>
    </div>
  )
}

function EventsTable({ rows }: { rows: PerformanceEvent[] }) {
  const { t } = useT("syrus_dev")
  const columns: PerformanceColumnDef<PerformanceEvent>[] = [
    {
      key: "time",
      label: t("performance.col_time"),
      required: true,
      sortKey: "time",
      sortValue: (row) => row.occurred_at ?? "",
      cellClassName: "whitespace-nowrap text-gray-600 dark:text-gray-300",
      renderCell: (row) => formatDate(row.occurred_at)
    },
    {
      key: "revision",
      label: t("performance.col_revision"),
      sortKey: "revision",
      sortValue: (row) => row.app_revision ?? "",
      cellClassName: "whitespace-nowrap font-mono text-gray-600 dark:text-gray-300",
      renderCell: (row) => shortRevision(row.app_revision)
    },
    {
      key: "event",
      label: t("performance.col_event"),
      sortKey: "event",
      sortValue: (row) => row.event,
      cellClassName: "font-mono text-gray-900 dark:text-gray-100",
      renderCell: (row) => shortEvent(row.event)
    },
    {
      key: "duration",
      label: t("performance.col_duration"),
      align: "right",
      sortKey: "duration",
      sortValue: (row) => row.duration_ms,
      cellClassName: numberCellClass(),
      renderCell: (row) => formatMs(row.duration_ms)
    },
    {
      key: "context",
      label: t("performance.col_context"),
      sortKey: "context",
      sortValue: (row) => row.phase || row.path || row.job_class || row.name || row.fingerprint || "",
      cellClassName: "max-w-4xl text-gray-600 dark:text-gray-300",
      renderCell: (row) => (
        <>
          <div className="font-mono">{row.phase || row.path || row.job_class || row.name || row.fingerprint || "-"}</div>
          {row.queue_name ? (
            <div className="mt-1">{t("performance.job_context", { queue: row.queue_name, active_job_id: row.active_job_id || "-" })}</div>
          ) : null}
          {row.trigger_reasons?.length ? <div className="mt-1">{t("performance.triggered_by", { reasons: row.trigger_reasons.join(", ") })}</div> : null}
          {row.sql_count != null ? (
            <div className="mt-1">{t("performance.sql_context", { count: row.sql_count, duration: formatMs(row.sql_duration_ms) })}</div>
          ) : null}
          {row.api_requests?.length ? (
            <div className="mt-1">
              {t("performance.browser_api_context", {
                count: row.api_requests.length,
                ids:
                  row.api_requests
                    .map((request) => request.request_id)
                    .filter(Boolean)
                    .join(", ") || "-"
              })}
            </div>
          ) : null}
        </>
      )
    }
  ]
  return (
    <ConfigurablePerformanceTable
      columns={columns}
      defaultSort={{ column: "time", direction: "desc" }}
      empty={t("performance.no_events")}
      getRowKey={(row, index) => `${row.occurred_at}-${row.event}-${index}`}
      rows={rows}
      storageKey="syrus.admin.performance.events.visible_columns"
      title={t("performance.recent_events")}
    />
  )
}

type PlanNode = {
  title: string
  subtitle?: string
  risk: "low" | "medium" | "high" | "neutral"
  metrics: Array<[string, ReactNode]>
  children: PlanNode[]
}

function VisualPlan({ result }: { result: SqlExplainResult }) {
  const { t } = useT("syrus_dev")
  const nodes = planNodes(result)
  if (nodes.length === 0) {
    return <PanelMessage>{t("performance.explain_no_visual")}</PanelMessage>
  }

  return (
    <div className="space-y-3">
      {result.mode === "analyze" ? <PanelMessage>{t("performance.analyze_notice", { timeout: result.timeout_ms ?? "-" })}</PanelMessage> : null}
      <div className="space-y-3">
        {nodes.map((node, index) => (
          <PlanNodeCard key={`${node.title}-${index}`} node={node} />
        ))}
      </div>
    </div>
  )
}

function PlanNodeCard({ depth = 0, node }: { depth?: number; node: PlanNode }) {
  return (
    <div className={`${depth > 0 ? "ml-5 border-l border-gray-200 pl-4 dark:border-gray-700" : ""}`}>
      <article className={`rounded border p-3 ${planRiskClass(node.risk)}`}>
        <div className="flex flex-wrap items-start justify-between gap-3">
          <div>
            <h3 className="font-mono text-sm font-semibold">{node.title}</h3>
            {node.subtitle ? <p className="mt-1 font-mono text-xs opacity-80">{node.subtitle}</p> : null}
          </div>
          <span className="rounded-full bg-white/70 px-2 py-0.5 text-xs font-medium uppercase dark:bg-black/20">{node.risk}</span>
        </div>
        {node.metrics.length > 0 ? (
          <DescriptionList.Root className="mt-3 sm:grid-cols-2 lg:grid-cols-4" density="compact">
            {node.metrics.map(([label, value]) => (
              <DescriptionList.Item
                className="rounded bg-white/70 px-2 py-1 dark:bg-black/20"
                descriptionClassName="break-words font-mono text-xs"
                key={label}
                label={label}
                termClassName="text-[11px] opacity-70"
              >
                {value ?? "-"}
              </DescriptionList.Item>
            ))}
          </DescriptionList.Root>
        ) : null}
      </article>
      {node.children.length > 0 ? (
        <div className="mt-3 space-y-3">
          {node.children.map((child, index) => (
            <PlanNodeCard depth={depth + 1} key={`${child.title}-${index}`} node={child} />
          ))}
        </div>
      ) : null}
    </div>
  )
}

function ExplainRowsTable({ rows }: { rows: Array<Record<string, unknown>> }) {
  const { t } = useT("syrus_dev")
  const columns = Array.from(new Set(rows.flatMap((row) => Object.keys(row))))
  if (rows.length === 0 || columns.length === 0) return <PanelMessage>{t("performance.explain_no_rows")}</PanelMessage>

  return (
    <DataTable.Root className="text-xs" density="compact">
      <DataTable.Header>
        <DataTable.Row>
          {columns.map((column) => (
            <DataTable.HeadCell key={column}>{column}</DataTable.HeadCell>
          ))}
        </DataTable.Row>
      </DataTable.Header>
      <DataTable.Body>
        {rows.map((row, index) => (
          <DataTable.Row key={index}>
            {columns.map((column) => (
              <DataTable.Cell className="max-w-xl whitespace-pre-wrap break-words font-mono text-gray-700 dark:text-gray-200" key={column}>
                {stringValue(row[column])}
              </DataTable.Cell>
            ))}
          </DataTable.Row>
        ))}
      </DataTable.Body>
    </DataTable.Root>
  )
}

function JsonBlock({ value }: { value: unknown }) {
  return (
    <pre className="max-h-[60vh] overflow-auto rounded border border-gray-200 bg-gray-50 p-4 text-xs text-gray-800 dark:border-gray-700 dark:bg-gray-900 dark:text-gray-100">
      {JSON.stringify(value, null, 2)}
    </pre>
  )
}

function SqlBlock({ sql }: { sql: string }) {
  return (
    <pre className="max-h-[60vh] overflow-auto whitespace-pre-wrap rounded border border-gray-200 bg-gray-50 p-4 font-mono text-xs text-gray-800 dark:border-gray-700 dark:bg-gray-900 dark:text-gray-100">
      {sql}
    </pre>
  )
}

function planNodes(result: SqlExplainResult): PlanNode[] {
  if (result.json_plan) return nodesFromJsonPlan(result.json_plan)
  if (result.rows.length > 0 && result.rows.some((row) => row.table || row.type || row.key || row.rows)) {
    return result.rows.map((row) => nodeFromExplainRow(row))
  }
  return result.rows.map((row, index) => {
    const text = Object.values(row)
      .map((value) => stringValue(value))
      .join(" ")
    return {
      title: `Step ${index + 1}`,
      subtitle: text,
      risk: text.match(/\btable scan\b|rows=\d{5,}/i) ? "high" : "neutral",
      metrics: [],
      children: []
    }
  })
}

function nodesFromJsonPlan(plan: Record<string, unknown>): PlanNode[] {
  const root = plan.query_block
  if (isRecord(root)) return [nodeFromJsonRecord("query_block", root)]
  return [nodeFromJsonRecord("plan", plan)]
}

function nodeFromJsonRecord(label: string, record: Record<string, unknown>): PlanNode {
  if (isRecord(record.table)) return tableNode(record.table)
  const children: PlanNode[] = []
  for (const key of [
    "nested_loop",
    "query_block",
    "ordering_operation",
    "grouping_operation",
    "duplicates_removal",
    "attached_subqueries",
    "materialized_from_subquery"
  ]) {
    const value = record[key]
    if (Array.isArray(value)) {
      value.forEach((item, index) => {
        if (isRecord(item)) children.push(nodeFromJsonRecord(`${key}[${index}]`, item))
      })
    } else if (isRecord(value)) {
      children.push(nodeFromJsonRecord(key, value))
    }
  }

  return {
    title: humanPlanLabel(label),
    risk: "neutral",
    metrics: compactMetrics(record, ["select_id", "cost_info", "used_columns"]),
    children
  }
}

function tableNode(table: Record<string, unknown>): PlanNode {
  const accessType = stringValue(table.access_type)
  const rowsExamined = table.rows_examined_per_scan ?? table.rows_produced_per_join
  const title = table.table_name ? `Table ${stringValue(table.table_name)}` : "Table access"
  const key = table.key || table.possible_keys
  return {
    title,
    subtitle: accessType ? `access: ${accessType}` : undefined,
    risk: accessRisk(accessType),
    metrics: [
      ["access", accessType || "-"],
      ["key", stringValue(key) || "-"],
      ["rows", stringValue(rowsExamined) || "-"],
      ["filtered", stringValue(table.filtered) || "-"],
      ["cost", costSummary(table.cost_info) || "-"],
      ["condition", stringValue(table.attached_condition) || "-"]
    ],
    children: isRecord(table.materialized_from_subquery) ? [nodeFromJsonRecord("materialized_from_subquery", table.materialized_from_subquery)] : []
  }
}

function nodeFromExplainRow(row: Record<string, unknown>): PlanNode {
  const accessType = stringValue(row.type)
  return {
    title: row.table ? `Table ${stringValue(row.table)}` : "Explain row",
    subtitle: row.select_type ? stringValue(row.select_type) : undefined,
    risk: accessRisk(accessType),
    metrics: [
      ["access", accessType || "-"],
      ["key", stringValue(row.key) || "-"],
      ["possible keys", stringValue(row.possible_keys) || "-"],
      ["rows", stringValue(row.rows) || "-"],
      ["filtered", stringValue(row.filtered) || "-"],
      ["extra", stringValue(row.Extra ?? row.extra) || "-"]
    ],
    children: []
  }
}

function compactMetrics(record: Record<string, unknown>, keys: string[]): Array<[string, ReactNode]> {
  return keys.filter((key) => record[key] != null).map((key) => [humanPlanLabel(key), stringValue(record[key])])
}

function accessRisk(accessType: string) {
  const normalized = accessType.toLowerCase()
  if (normalized === "all") return "high"
  if (["index", "range", "index_merge"].includes(normalized)) return "medium"
  if (["system", "const", "eq_ref", "ref"].includes(normalized)) return "low"
  return "neutral"
}

function planRiskClass(risk: PlanNode["risk"]) {
  if (risk === "high") return "border-red-200 bg-red-50 text-red-900 dark:border-red-800 dark:bg-red-950/40 dark:text-red-100"
  if (risk === "medium") return "border-amber-200 bg-amber-50 text-amber-900 dark:border-amber-800 dark:bg-amber-950/40 dark:text-amber-100"
  if (risk === "low") return "border-emerald-200 bg-emerald-50 text-emerald-900 dark:border-emerald-800 dark:bg-emerald-950/40 dark:text-emerald-100"
  return "border-gray-200 bg-white text-gray-900 dark:border-gray-700 dark:bg-gray-900 dark:text-gray-100"
}

function humanPlanLabel(value: string) {
  return value.replace(/_/g, " ").replace(/\b\w/g, (char) => char.toUpperCase())
}

function costSummary(value: unknown) {
  if (!isRecord(value)) return stringValue(value)
  return stringValue(value.query_cost ?? value.read_cost ?? value.eval_cost)
}

function stringValue(value: unknown): string {
  if (value == null) return ""
  if (typeof value === "string") return value
  if (typeof value === "number" || typeof value === "boolean") return String(value)
  return JSON.stringify(value)
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value)
}

function primaryActionClass() {
  return "rounded bg-gray-900 px-3 py-2 text-sm font-medium text-white hover:bg-gray-800 disabled:cursor-not-allowed disabled:bg-gray-400 dark:bg-gray-100 dark:text-gray-900 dark:hover:bg-gray-200"
}

function secondaryActionClass() {
  return "rounded border border-gray-300 bg-white px-3 py-2 text-sm font-medium text-gray-700 hover:bg-gray-50 disabled:cursor-not-allowed disabled:text-gray-400 dark:border-gray-600 dark:bg-gray-900 dark:text-gray-200 dark:hover:bg-gray-800 dark:disabled:text-gray-500"
}

function smallActionClass() {
  return "rounded border border-gray-300 bg-white px-2.5 py-1 text-xs font-medium text-gray-700 hover:bg-gray-50 disabled:cursor-not-allowed disabled:text-gray-400 dark:border-gray-600 dark:bg-gray-900 dark:text-gray-200 dark:hover:bg-gray-800 dark:disabled:text-gray-500"
}

function tabButtonClass(active: boolean) {
  return active
    ? "rounded border border-gray-900 bg-gray-900 px-3 py-1.5 text-sm font-semibold text-white dark:border-gray-100 dark:bg-gray-100 dark:text-gray-900"
    : "rounded border border-gray-200 bg-white px-3 py-1.5 text-sm font-medium text-gray-600 hover:bg-gray-50 hover:text-gray-900 dark:border-gray-700 dark:bg-gray-900 dark:text-gray-300 dark:hover:bg-gray-800 dark:hover:text-gray-100"
}

function ConfigurablePerformanceTable<TRow>({
  columns,
  defaultSort,
  empty,
  getRowKey,
  rows,
  storageKey,
  title
}: {
  columns: PerformanceColumnDef<TRow>[]
  defaultSort: SortState
  empty: string
  getRowKey: (row: TRow, index: number) => string
  rows: TRow[]
  storageKey: string
  title: string
}) {
  const { t } = useT("syrus_dev")
  const [sort, setSort] = useState<SortState>(defaultSort)
  const preferences = useLocalStorageColumnPreferences({ columns, storageKey })
  const sortedRows = sortRows(rows, columns, sort)
  const sortDirection: DataTableSortDirection = sort.direction === "asc" ? "ascending" : "descending"

  function toggleSort(column: string) {
    setSort((current) => ({ column, direction: current.column === column && current.direction === "asc" ? "desc" : "asc" }))
  }

  const columnMenu =
    rows.length > 0 ? (
      <DataTableColumnMenu
        columns={columns}
        downLabel={t("performance.column_down")}
        menuId={`${storageKey}-columns-menu`}
        moveDownLabel={(label) => t("performance.column_move_down", { label })}
        moveUpLabel={(label) => t("performance.column_move_up", { label })}
        onChange={preferences.onChange}
        order={preferences.order}
        triggerAriaLabel={t("performance.columns")}
        upLabel={t("performance.column_up")}
        visibleLabel={t("performance.visible_columns")}
      />
    ) : null

  return (
    <AdminDataTablePanel columnSelector={columnMenu} config={{ summary: title, meta: t("performance.table_count", { count: rows.length }) }}>
      {rows.length === 0 ? (
        <PanelMessage>{empty}</PanelMessage>
      ) : (
        <DataTable.Root density="compact" wrapperClassName="rounded-none border-0">
          <DataTable.Header>
            <DataTableColumnHeaderRow
              columns={columns}
              onReorder={preferences.onChange}
              onSort={toggleSort}
              order={preferences.order}
              sortColumn={sort.column}
              sortDirection={sortDirection}
            />
          </DataTable.Header>
          <DataTable.Body>
            {sortedRows.map((row, index) => (
              <DataTable.Row key={getRowKey(row, index)}>
                <DataTableColumnCells columns={columns} order={preferences.order} row={row} />
              </DataTable.Row>
            ))}
          </DataTable.Body>
        </DataTable.Root>
      )}
    </AdminDataTablePanel>
  )
}

// Keep the generic signatures on separate lines so the JSX copy audit can distinguish them from text.
// prettier-ignore
function sortRows<TRow>(
  rows: TRow[],
  columns: PerformanceColumnDef<TRow>[],
  sort: SortState
) {
  const column = columns.find((candidate) => candidate.sortKey === sort.column || candidate.key === sort.column)
  if (!column) return rows
  const direction = sort.direction === "asc" ? 1 : -1
  return [...rows].sort((a, b) => compareSortValues(sortValue(column, a), sortValue(column, b)) * direction)
}

// prettier-ignore
function sortValue<TRow>(
  column: PerformanceColumnDef<TRow>,
  row: TRow
) {
  return column.sortValue ? column.sortValue(row) : ""
}

function compareSortValues(a: string | number | null | undefined, b: string | number | null | undefined) {
  if (a == null && b == null) return 0
  if (a == null) return -1
  if (b == null) return 1
  if (typeof a === "number" && typeof b === "number") return a - b
  return String(a).localeCompare(String(b))
}

function SimpleRowsTable({ empty, rows }: { empty: string; rows: Array<Record<string, ReactNode>> }) {
  const columns = Array.from(new Set(rows.flatMap((row) => Object.keys(row))))
  if (rows.length === 0 || columns.length === 0) return <PanelMessage>{empty}</PanelMessage>

  return (
    <DataTable.Root density="compact">
      <DataTable.Header>
        <DataTable.Row>
          {columns.map((column) => (
            <DataTable.HeadCell key={column}>{column}</DataTable.HeadCell>
          ))}
        </DataTable.Row>
      </DataTable.Header>
      <DataTable.Body>
        {rows.map((row, index) => (
          <DataTable.Row key={index}>
            {columns.map((column) => (
              <DataTable.Cell className="max-w-3xl break-words font-mono text-gray-700 dark:text-gray-200" key={column}>
                {row[column]}
              </DataTable.Cell>
            ))}
          </DataTable.Row>
        ))}
      </DataTable.Body>
    </DataTable.Root>
  )
}

function Metric({ context, title, tone = "idle", value }: { context?: string; title: string; tone?: "idle" | "ok" | "warn"; value: ReactNode }) {
  const toneClass = tone === "ok" ? "border-success/30 bg-success/10" : tone === "warn" ? "border-warning/30 bg-warning/10" : ""
  const valueTone = tone === "ok" ? "success" : tone === "warn" ? "warning" : "default"

  return (
    <Section.Root className={toneClass}>
      <Text className="font-medium uppercase" variant="caption" tone="muted">
        {title}
      </Text>
      <Text className="mt-2 text-2xl font-semibold" tone={valueTone}>
        {value}
      </Text>
      {context ? (
        <Text className="mt-1" variant="caption" tone="muted">
          {context}
        </Text>
      ) : null}
    </Section.Root>
  )
}

function NumberCell({ value }: { value: ReactNode }) {
  return (
    <DataTable.Cell align="right" className="whitespace-nowrap font-mono text-gray-700 dark:text-gray-200">
      {value}
    </DataTable.Cell>
  )
}

function numberCellClass() {
  return "whitespace-nowrap font-mono text-gray-700 dark:text-gray-200"
}

function PerformanceDataTable({ children }: { children: ReactNode }) {
  return (
    <DataTable.Root density="compact" wrapperClassName="rounded-none border-0">
      {children}
    </DataTable.Root>
  )
}

function PanelMessage({ children, tone = "muted" }: { children: ReactNode; tone?: "muted" | "error" }) {
  return <Notice tone={tone === "error" ? "danger" : "neutral"}>{children}</Notice>
}

function formatMs(value: number | null | undefined) {
  if (value == null) return "-"
  if (value >= 1000) return `${(value / 1000).toFixed(2)}s`
  return `${Math.round(value)}ms`
}

function formatDate(value: string | null | undefined) {
  if (!value) return "-"
  return new Date(value).toLocaleString()
}

function formatDelta(row: PerformanceComparison) {
  const delta = row.delta_average_duration_ms
  if (delta == null) return "-"
  const sign = delta > 0 ? "+" : ""
  const percent = row.delta_percent == null ? "" : ` (${sign}${row.delta_percent.toFixed(1)}%)`
  return `${sign}${formatMs(delta)}${percent}`
}

function compactJson(value: Record<string, unknown> | null | undefined) {
  if (!value || Object.keys(value).length === 0) return "-"
  return JSON.stringify(value)
}

function shortEvent(value: string) {
  return value.replace("syrus.performance.", "")
}

function shortRevision(value: string | null | undefined) {
  if (!value) return "-"
  return value.length > 12 ? value.slice(0, 12) : value
}
