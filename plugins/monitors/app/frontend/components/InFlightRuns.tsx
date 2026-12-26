import { useQuery } from "@tanstack/react-query"
import type { ReactNode } from "react"
import { Link, useLocation } from "react-router-dom"
import { DataTable, Notice } from "@app/components/ui"
import { RelativeTimestamp } from "@app/components/RelativeTimestamp"
import { useT } from "@app/hooks/useT"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { fetchInFlightRuns, type RunSummary } from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { ElapsedBar } from "./ElapsedBar"
import { RunStatePill } from "./RunStatePill"

const RESPONSIVE_ROW_CLASS = [
  "block h-auto rounded-[var(--radius-panel)] border border-border bg-surface py-1",
  "sm:table-row sm:h-[var(--data-table-row-min-height)] sm:rounded-none sm:border-0 sm:py-0"
].join(" ")
const RESPONSIVE_CELL_CLASS = [
  "grid min-w-0 grid-cols-[minmax(6rem,0.4fr)_minmax(0,1fr)] items-start gap-3 px-3 py-1",
  "sm:table-cell sm:px-4 sm:py-[var(--data-table-cell-py)]"
].join(" ")

// Runs executing now: the step each is on, and how long the run and that step
// have taken against their deadlines. Live updates arrive over Action Cable
// (see useMonitorRunEvents), so this does not poll.
export function InFlightRuns() {
  const { t } = useT("monitors")
  const query = useQuery({ queryKey: [...MONITORS_QUERY_KEY, "in_flight"], queryFn: fetchInFlightRuns, staleTime: 30_000 })

  if (query.isPending) return <Notice>{t("loading")}</Notice>
  if (query.isError) return <Notice tone="danger">{t("error_loading")}</Notice>
  if (query.data.runs.length === 0) return <Notice>{t("in_flight_empty")}</Notice>

  return (
    <DataTable.Root aria-label={t("in_flight_aria")} className="block min-w-0 sm:table sm:min-w-full" wrapperClassName="overflow-visible sm:overflow-x-auto">
      <DataTable.Header className="hidden sm:table-header-group">
        <DataTable.Row>
          <DataTable.HeadCell>{t("column_monitor")}</DataTable.HeadCell>
          <DataTable.HeadCell>{t("column_run_state")}</DataTable.HeadCell>
          <DataTable.HeadCell>{t("column_current_step")}</DataTable.HeadCell>
          <DataTable.HeadCell>{t("column_run_elapsed")}</DataTable.HeadCell>
          <DataTable.HeadCell>{t("column_step_elapsed")}</DataTable.HeadCell>
          <DataTable.HeadCell>{t("column_started")}</DataTable.HeadCell>
        </DataTable.Row>
      </DataTable.Header>
      <DataTable.Body className="block space-y-2 bg-transparent sm:table-row-group sm:space-y-0 sm:bg-surface">
        {query.data.runs.map((run) => (
          <InFlightRow key={run.id} run={run} />
        ))}
      </DataTable.Body>
    </DataTable.Root>
  )
}

function InFlightRow({ run }: { run: RunSummary }) {
  const { t } = useT("monitors")
  const location = useLocation()
  const prefix = routePrefix(location.pathname)
  const running = run.state === "running"
  const step = run.current_step

  return (
    <DataTable.Row className={RESPONSIVE_ROW_CLASS}>
      <ResponsiveCell label={t("column_monitor")}>
        <div>
          <Link className="font-medium text-brand hover:underline" to={withRoutePrefix(`/monitors/runs/${run.id}`, prefix)}>
            {run.monitor?.name ?? t("dry_run")}
          </Link>
          <div className="text-xs text-text-muted">{t(`trigger_${run.trigger}`)}</div>
        </div>
      </ResponsiveCell>
      <ResponsiveCell label={t("column_run_state")}>
        <RunStatePill state={run.state} />
      </ResponsiveCell>
      <ResponsiveCell label={t("column_current_step")}>
        {step ? (
          <div>
            <span className="font-mono text-xs">{step.step_id}</span>
            <div className="text-xs text-text-muted">
              {t("step_progress", { current: Math.min(run.completed_steps + 1, run.total_steps), total: run.total_steps })}
              {step.phase === "teardown" ? ` · ${t("phase_teardown")}` : ""}
            </div>
          </div>
        ) : (
          <span className="text-text-muted">{running ? t("between_steps") : t("waiting_for_worker")}</span>
        )}
      </ResponsiveCell>
      <ResponsiveCell label={t("column_run_elapsed")}>
        <ElapsedBar
          active={running}
          deadlineMs={run.deadline_ms}
          elapsedMs={run.elapsed_ms}
          label={t("run_deadline_aria", { monitor: run.monitor?.name ?? t("dry_run") })}
        />
      </ResponsiveCell>
      <ResponsiveCell label={t("column_step_elapsed")}>
        {step ? (
          <ElapsedBar active={running} deadlineMs={step.deadline_ms} elapsedMs={step.elapsed_ms} label={t("step_deadline_aria", { step: step.step_id })} />
        ) : (
          <span className="text-text-muted">—</span>
        )}
      </ResponsiveCell>
      <ResponsiveCell label={t("column_started")}>
        <RelativeTimestamp fallback={t("not_started")} value={run.started_at ?? run.queued_at} />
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
