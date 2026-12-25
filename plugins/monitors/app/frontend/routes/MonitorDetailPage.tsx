import { useState } from "react"
import { useQuery } from "@tanstack/react-query"
import { Link, useLocation } from "react-router-dom"
import { reportHandledError } from "@app/lib/handledErrorReporting"
import { Button } from "@app/components/Button"
import { RelativeTimestamp } from "@app/components/RelativeTimestamp"
import { TonePill } from "@app/components/StatusPill"
import { Notice, Page, PageHeading } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { fetchMonitor, fetchMonitorHistory, type HistoryRun, type MonitorDetail, type MonitorHistory } from "../api/monitors"
import { MONITORS_QUERY_KEY, useMonitorRunEvents } from "../api/monitorsLive"
import { DeploysList } from "../components/DeploysList"
import { IncidentsPanel } from "../components/IncidentsPanel"
import { formatPercent } from "../components/format"
<<<<<<< HEAD
import { MonitorControls } from "../components/MonitorControls"
=======
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
import { MonitorSteps } from "../components/MonitorSteps"
import { MonitorStatePill } from "../components/RunStatePill"
import { RunTimeline } from "../components/RunTimeline"
import { StepDurationChart } from "../components/StepDurationChart"
import { VersionsPanel } from "../components/VersionsPanel"

export function MonitorDetailPage({ monitorId }: { monitorId: number }) {
  const { t } = useT("monitors")
  const location = useLocation()
  const prefix = routePrefix(location.pathname)
  useMonitorRunEvents()
  const query = useQuery({ queryKey: [...MONITORS_QUERY_KEY, "monitor", monitorId], queryFn: () => fetchMonitor(monitorId), staleTime: 30_000 })
  usePageTitle(query.data?.monitor.name ?? t("monitor_page_heading"))

  return (
    <Page.Root aria-label={t("monitor_page_aria")} gutter="responsive" size="wide">
      <Page.Header>
<<<<<<< HEAD
        <Link className="text-sm text-brand hover:underline" to={withRoutePrefix("/monitors", prefix)}>
=======
        <Link className="text-sm text-brand hover:underline" to={withRoutePrefix("/admin/monitors", prefix)}>
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
          {t("back_to_monitors")}
        </Link>
        <PageHeading>{query.data?.monitor.name ?? t("monitor_page_heading")}</PageHeading>
      </Page.Header>
      {query.isPending ? <Notice>{t("loading")}</Notice> : null}
      {query.isError ? <Notice tone="danger">{t("monitor_error_loading")}</Notice> : null}
      {query.isSuccess ? <MonitorBody detail={query.data} monitorId={monitorId} /> : null}
    </Page.Root>
  )
}

function Section({ title, children }: { title: string; children: React.ReactNode }) {
  return (
    <section aria-label={title} className="space-y-3">
      <h2 className="text-base font-medium text-text-primary">{title}</h2>
      {children}
    </section>
  )
}

function Fact({ label, children }: { label: string; children: React.ReactNode }) {
  return (
    <div>
      <dt className="text-text-muted">{label}</dt>
      <dd className="text-text-primary">{children}</dd>
    </div>
  )
}

function MonitorBody({ detail, monitorId }: { detail: MonitorDetail; monitorId: number }) {
  const { t } = useT("monitors")
  const { monitor } = detail

  return (
    <div className="space-y-8">
      <section aria-label={t("section_overview")} className="space-y-3 rounded-[var(--radius-panel)] border border-border bg-surface p-4">
        <div className="flex flex-wrap items-center gap-3">
          <MonitorStatePill state={monitor.state} />
          <span className="text-sm text-text-muted">{monitor.enabled ? t("enabled") : t("disabled")}</span>
          {monitor.version_number != null ? <span className="text-sm text-text-muted">{t("version_number", { number: monitor.version_number })}</span> : null}
          {detail.pending_versions > 0 ? <TonePill tone="amber">{t("pending_versions", { count: detail.pending_versions })}</TonePill> : null}
        </div>
        {!monitor.enabled ? (
          <Notice>
            {monitor.disabled_reason ? t("disabled_reason", { reason: monitor.disabled_reason }) : t("disabled")}
            {monitor.disabled_until ? (
              <>
                {" "}
                {t("disabled_until")} <RelativeTimestamp value={monitor.disabled_until} />
              </>
            ) : null}
          </Notice>
        ) : null}
<<<<<<< HEAD
        <MonitorControls monitor={monitor} />
=======
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
        <dl className="grid grid-cols-2 gap-x-6 gap-y-2 text-sm sm:grid-cols-4">
          <Fact label={t("fact_target")}>{monitor.target.name}</Fact>
          <Fact label={t("fact_schedule")}>
            {t("schedule_interval", { minutes: monitor.interval_minutes })}
            {monitor.after_deploy ? ` · ${t("schedule_after_deploy")}` : ""}
          </Fact>
          <Fact label={t("fact_alert_policy")}>{t(`alert_policy_${monitor.alert_policy}`, { defaultValue: monitor.alert_policy })}</Fact>
          <Fact label={t("fact_pass_rate")}>{formatPercent(monitor.pass_rate)}</Fact>
          <Fact label={t("fact_channels")}>{monitor.notification_channels.length > 0 ? monitor.notification_channels.join(", ") : "—"}</Fact>
          <Fact label={t("fact_product_regression")}>
            {t(`product_regression_${monitor.product_regression_handling}`, { defaultValue: monitor.product_regression_handling })}
          </Fact>
        </dl>
      </section>

      <Section title={t("section_deploys")}>
        <DeploysList deploys={detail.deploys_since_last_pass} label={t("deploys_since_last_pass")} />
        {detail.deploys.length > 0 ? <DeploysList deploys={detail.deploys} label={t("deploys_recent")} /> : <Notice>{t("deploys_empty")}</Notice>}
      </Section>

      <Section title={t("section_steps")}>
<<<<<<< HEAD
        <MonitorSteps monitorId={monitorId} steps={detail.steps} teardown={detail.teardown} />
=======
        <MonitorSteps steps={detail.steps} teardown={detail.teardown} />
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
      </Section>

      <HistorySections monitorId={monitorId} />

      <Section title={t("section_incidents")}>
<<<<<<< HEAD
        <IncidentsPanel incidents={detail.incidents} monitorId={monitorId} />
=======
        <IncidentsPanel incidents={detail.incidents} />
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
      </Section>

      <Section title={t("section_versions")}>
        <VersionsPanel monitorId={monitorId} />
      </Section>
    </div>
  )
}

// The timeline and the duration charts read one history query, extended a page
// at a time with the older runs the server reports.
function HistorySections({ monitorId }: { monitorId: number }) {
  const { t } = useT("monitors")
  const [older, setOlder] = useState<MonitorHistory[]>([])
  const [loadingMore, setLoadingMore] = useState(false)
  const [moreError, setMoreError] = useState(false)
  const query = useQuery({ queryKey: [...MONITORS_QUERY_KEY, "history", monitorId], queryFn: () => fetchMonitorHistory(monitorId), staleTime: 30_000 })

  if (query.isPending) return <Notice>{t("loading")}</Notice>
  if (query.isError) return <Notice tone="danger">{t("history_error_loading")}</Notice>

  const pages = [query.data, ...older]
  const runs: HistoryRun[] = pages.flatMap((page) => page.runs)
  const series = mergeSeries(pages)
  const cursor = pages[pages.length - 1].next_before_id

  async function loadMore() {
    if (cursor == null) return
    setLoadingMore(true)
    setMoreError(false)
    try {
      const page = await fetchMonitorHistory(monitorId, cursor)
      setOlder((current) => [...current, page])
    } catch (error) {
      reportHandledError(error, { surface: "monitors", operation: "load_older_history", stage: "fetch", recoverability: "retryable" })
      setMoreError(true)
    } finally {
      setLoadingMore(false)
    }
  }

  return (
    <>
      <Section title={t("section_history")}>
        <RunTimeline runs={runs} />
        {cursor != null ? (
          <Button disabled={loadingMore} onClick={() => void loadMore()} variant="secondary">
            {loadingMore ? t("loading") : t("history_load_older")}
          </Button>
        ) : null}
        {moreError ? <Notice tone="danger">{t("history_error_loading")}</Notice> : null}
      </Section>
      <Section title={t("section_durations")}>
        <StepDurationChart series={series} />
      </Section>
    </>
  )
}

// Older pages hold older points; each step's series stays oldest first.
function mergeSeries(pages: MonitorHistory[]) {
  const byStep = new Map<string, MonitorHistory["step_durations"][number]["points"]>()
  for (const page of [...pages].reverse()) {
    for (const entry of page.step_durations) byStep.set(entry.step_id, [...(byStep.get(entry.step_id) ?? []), ...entry.points])
  }
  return [...byStep.entries()].map(([step_id, points]) => ({ step_id, points }))
}
