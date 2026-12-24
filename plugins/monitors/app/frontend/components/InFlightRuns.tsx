import { useQuery } from "@tanstack/react-query"
import { Link, useLocation } from "react-router-dom"
import { Notice } from "@app/components/ui"
import { DataTable } from "@app/components/ui"
import { RelativeTimestamp } from "@app/components/RelativeTimestamp"
import { useT } from "@app/hooks/useT"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { fetchInFlightRuns, type RunSummary } from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { ElapsedBar } from "./ElapsedBar"
import { RunStatePill } from "./RunStatePill"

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
    <DataTable.Root aria-label={t("in_flight_aria")}>
      <DataTable.Header>
        <DataTable.Row>
          <DataTable.HeadCell>{t("column_monitor")}</DataTable.HeadCell>
          <DataTable.HeadCell>{t("column_run_state")}</DataTable.HeadCell>
          <DataTable.HeadCell>{t("column_current_step")}</DataTable.HeadCell>
          <DataTable.HeadCell>{t("column_run_elapsed")}</DataTable.HeadCell>
          <DataTable.HeadCell>{t("column_step_elapsed")}</DataTable.HeadCell>
          <DataTable.HeadCell>{t("column_started")}</DataTable.HeadCell>
        </DataTable.Row>
      </DataTable.Header>
      <DataTable.Body>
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
    <DataTable.Row>
      <DataTable.Cell>
        <Link className="font-medium text-brand hover:underline" to={withRoutePrefix(`/admin/monitors/runs/${run.id}`, prefix)}>
          {run.monitor?.name ?? t("dry_run")}
        </Link>
        <div className="text-xs text-text-muted">{t(`trigger_${run.trigger}`)}</div>
      </DataTable.Cell>
      <DataTable.Cell>
        <RunStatePill state={run.state} />
      </DataTable.Cell>
      <DataTable.Cell>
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
      </DataTable.Cell>
      <DataTable.Cell>
        <ElapsedBar
          active={running}
          deadlineMs={run.deadline_ms}
          elapsedMs={run.elapsed_ms}
          label={t("run_deadline_aria", { monitor: run.monitor?.name ?? t("dry_run") })}
        />
      </DataTable.Cell>
      <DataTable.Cell>
        {step ? (
          <ElapsedBar active={running} deadlineMs={step.deadline_ms} elapsedMs={step.elapsed_ms} label={t("step_deadline_aria", { step: step.step_id })} />
        ) : (
          <span className="text-text-muted">—</span>
        )}
      </DataTable.Cell>
      <DataTable.Cell>
        <RelativeTimestamp fallback={t("not_started")} value={run.started_at ?? run.queued_at} />
      </DataTable.Cell>
    </DataTable.Row>
  )
}
