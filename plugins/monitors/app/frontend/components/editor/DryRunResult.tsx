import { useQuery } from "@tanstack/react-query"
import { Notice } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { fetchMonitorRun, isInFlight, type RunInspection } from "../../api/monitors"
import { MONITORS_QUERY_KEY } from "../../api/monitorsLive"
import { Inspection } from "../../routes/MonitorRunInspector"

// The dry run the editor started, refetched while it is in flight.
export function useDryRun(runId: number | null) {
  return useQuery({
    queryKey: [...MONITORS_QUERY_KEY, "run", runId],
    queryFn: () => fetchMonitorRun(runId as number),
    enabled: runId !== null,
    refetchInterval: (state) => (state.state.data && !isInFlight(state.state.data.run.state) ? false : 1500)
  })
}

// The result of a dry run, in the run inspector's layout: every step's
// outcome, expected and actual values and evidence.
export function DryRunResult({ inspection, loading, failed }: { inspection: RunInspection | undefined; loading: boolean; failed: boolean }) {
  const { t } = useT("monitors")

  if (failed) return <Notice tone="danger">{t("run_error_loading")}</Notice>
  if (loading || !inspection) return <Notice>{t("loading")}</Notice>
  return (
    <section aria-label={t("editor_dry_run_result_aria")} className="space-y-3">
      <h2 className="text-base font-medium text-text-primary">{t("editor_dry_run_result")}</h2>
      <Inspection inspection={inspection} runAgain={false} />
    </section>
  )
}
