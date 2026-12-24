import { useQuery } from "@tanstack/react-query"
import { Notice } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { fetchMonitorRun, isInFlight } from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { Inspection } from "../routes/MonitorRunInspector"

// The dry run of the draft, in the run inspector's layout: every step's
// outcome with expected and actual values, evidence and timings. It refreshes
// while the run is in flight so each step appears as it lands.
export function DryRunPanel({ runId }: { runId: number }) {
  const { t } = useT("monitors")
  const query = useQuery({
    queryKey: [...MONITORS_QUERY_KEY, "run", runId],
    queryFn: () => fetchMonitorRun(runId),
    refetchInterval: (current) => (!current.state.data || isInFlight(current.state.data.run.state) ? 1500 : false)
  })

  return (
    <section aria-label={t("dry_run_result_aria")} className="space-y-3">
      <h2 className="text-base font-medium text-text-primary">{t("dry_run_result_heading")}</h2>
      {query.isPending ? <Notice>{t("loading")}</Notice> : null}
      {query.isError ? <Notice tone="danger">{t("run_error_loading")}</Notice> : null}
      {query.isSuccess ? (
        <>
          <Notice tone={query.data.run.state === "passed" ? "success" : isInFlight(query.data.run.state) ? "info" : "danger"}>
            {t(`dry_run_state_${query.data.run.state}`)}
          </Notice>
          <Inspection embedded inspection={query.data} />
        </>
      ) : null}
    </section>
  )
}
