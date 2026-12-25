import { useQuery, useQueryClient } from "@tanstack/react-query"
import { useCallback } from "react"
import { Link, useLocation } from "react-router-dom"
import { TonePill } from "@app/components/StatusPill"
import { DataTable, Notice, Section, Text } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { errorMessage } from "@app/lib/errorMessage"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { fetchInFlight, type InFlightPayload, type InFlightRun, type LiveEvent } from "../api/monitors"
import { useMonitorsLive } from "../hooks/useMonitorsLive"
import { useNow } from "../hooks/useNow"
import { MONITORS_QUERY_KEY } from "./MonitorsList"
import { RUN_STATE_TONES, formatDuration } from "./format"

export const IN_FLIGHT_QUERY_KEY = ["monitors", "in_flight"] as const

// The seconds a run has been going, on the server's clock: the difference
// between the server's time stamp and the run's start, plus what has passed
// here since the stamp arrived.
function elapsedSeconds(run: InFlightRun, received: number, now: number) {
  const start = Date.parse(run.started_at ?? run.queued_at ?? run.server_time)
  const serverNow = Date.parse(run.server_time) + (now - received)
  return Math.max(0, (serverNow - start) / 1000)
}

// A run with the local time its server time stamp arrived.
export type TimedRun = InFlightRun & { received_at: number }
type TimedPayload = Omit<InFlightPayload, "runs"> & { runs: TimedRun[] }

export function applyLiveRun(current: TimedPayload | undefined, run: TimedRun): TimedPayload {
  const runs = (current?.runs ?? []).filter((candidate) => candidate.id !== run.id)
  const active = run.state === "queued" || run.state === "running"
  return { server_time: run.server_time, runs: active ? [...runs, run].sort((left, right) => left.id - right.id) : runs }
}

function Progress({ elapsed, deadline, label }: { elapsed: number; deadline: number | null; label: string }) {
  if (deadline == null) return <Text as="span">{formatDuration(elapsed)}</Text>

  const over = elapsed > deadline
  const percent = Math.min(100, Math.round((elapsed / deadline) * 100))
  return (
    <div className="flex min-w-40 flex-col gap-1">
      <Text as="span" tone={over ? "danger" : undefined}>
        {label}
      </Text>
      <div
        aria-valuemax={Math.round(deadline)}
        aria-valuemin={0}
        aria-valuenow={Math.min(Math.round(elapsed), Math.round(deadline))}
        className="h-1.5 w-full rounded bg-surface-subtle"
        role="progressbar"
      >
        <div className={`h-full rounded ${over ? "bg-danger-text" : "bg-brand"}`} style={{ width: `${percent}%` }} />
      </div>
    </div>
  )
}

export function InFlightRuns() {
  const { t } = useT("monitors")
  const location = useLocation()
  const prefix = routePrefix(location.pathname)
  const queryClient = useQueryClient()
  const now = useNow(1000)
  const query = useQuery<TimedPayload>({
    queryKey: IN_FLIGHT_QUERY_KEY,
    queryFn: async () => {
      const payload = await fetchInFlight()
      return { ...payload, runs: payload.runs.map((run) => ({ ...run, received_at: Date.now() })) }
    }
  })

  const onEvent = useCallback(
    (event: LiveEvent) => {
      if (event.type !== "run") return
      queryClient.setQueryData<TimedPayload>(IN_FLIGHT_QUERY_KEY, (current) => applyLiveRun(current, { ...event.run, received_at: Date.now() }))
      // A run that ended changes the list's state, last run and pass rate.
      if (event.run.state !== "queued" && event.run.state !== "running") queryClient.invalidateQueries({ queryKey: MONITORS_QUERY_KEY })
    },
    [queryClient]
  )
  useMonitorsLive(onEvent)

  const runs = query.data?.runs ?? []

  return (
    <Section.Root>
      <Section.Header>
        <Section.Title>{t("in_flight_heading")}</Section.Title>
        <Section.Description>{t("in_flight_count", { count: runs.length })}</Section.Description>
      </Section.Header>
      <Section.Body padding="sm">
        {query.isError ? <Notice tone="danger">{t("in_flight_error", { message: errorMessage(query.error, t("error_unknown")) })}</Notice> : null}
        {query.data && runs.length === 0 ? <Text muted>{t("in_flight_empty")}</Text> : null}
        {runs.length > 0 ? (
          <DataTable.Root aria-label={t("in_flight_heading")}>
            <DataTable.Header>
              <DataTable.Row>
                <DataTable.HeadCell>{t("col_monitor")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("col_state")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("col_current_step")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("col_elapsed")}</DataTable.HeadCell>
              </DataTable.Row>
            </DataTable.Header>
            <DataTable.Body>
              {runs.map((run) => {
                const elapsed = elapsedSeconds(run, run.received_at ?? now, now)
                return (
                  <DataTable.Row data-testid={`in-flight-run-${run.id}`} key={run.id}>
                    <DataTable.Cell>
                      <Link className="font-medium hover:underline" to={withRoutePrefix(`/monitors/runs/${run.id}`, prefix)}>
                        {run.monitor?.name ?? t("dry_run_name", { target: run.target?.name ?? "" })}
                      </Link>
                      <Text as="div" muted variant="caption">
                        {t(`trigger_${run.trigger}`, { defaultValue: run.trigger })}
                      </Text>
                    </DataTable.Cell>
                    <DataTable.Cell>
                      <TonePill tone={RUN_STATE_TONES[run.state]}>{t(`run_state_${run.state}`)}</TonePill>
                    </DataTable.Cell>
                    <DataTable.Cell>
                      {run.current_step
                        ? t("in_flight_step", { number: run.current_step.number, total: run.steps_total, step: run.current_step.id })
                        : run.state === "queued"
                          ? t("in_flight_waiting")
                          : t("in_flight_finishing")}
                    </DataTable.Cell>
                    <DataTable.Cell>
                      <Progress
                        deadline={run.deadline_seconds}
                        elapsed={elapsed}
                        label={
                          run.deadline_seconds == null
                            ? ""
                            : t("in_flight_elapsed", { elapsed: formatDuration(elapsed), deadline: formatDuration(run.deadline_seconds) })
                        }
                      />
                    </DataTable.Cell>
                  </DataTable.Row>
                )
              })}
            </DataTable.Body>
          </DataTable.Root>
        ) : null}
      </Section.Body>
    </Section.Root>
  )
}
