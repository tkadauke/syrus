import { useState } from "react"
import { useMutation, useQueryClient } from "@tanstack/react-query"
import { Link, useLocation, useNavigate } from "react-router-dom"
import { Button } from "@app/components/Button"
import { useT } from "@app/hooks/useT"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { disableMonitor, enableMonitor, refusalsOf, runMonitorNow, type MonitorSettings, type Refusal } from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { DisableForm } from "./DisableForm"
import { RefusalList } from "./editor/RefusalList"

// The operator controls of the monitor page: edit, run now, and disable or
// enable the whole monitor with a reason and an optional expiry. Each is a
// rule-service call, so a run now while one is in flight is refused with the
// run in the way, shown here as a typed refusal.
export function MonitorControls({ monitor }: { monitor: MonitorSettings }) {
  const { t } = useT("monitors")
  const navigate = useNavigate()
  const prefix = routePrefix(useLocation().pathname)
  const queryClient = useQueryClient()
  const [disabling, setDisabling] = useState(false)
  const [refusals, setRefusals] = useState<Refusal[]>([])
  const refresh = () => queryClient.invalidateQueries({ queryKey: MONITORS_QUERY_KEY })

  const runNow = useMutation({
    mutationFn: () => runMonitorNow(monitor.id),
    onMutate: () => setRefusals([]),
    onSuccess: async ({ run }) => {
      await refresh()
      navigate(withRoutePrefix(`/monitors/runs/${run.id}`, prefix))
    },
    onError: (error) => setRefusals(refusalsOf(error))
  })
  const disable = useMutation({
    mutationFn: (input: { reason: string; until?: string | null }) => disableMonitor(monitor.id, input),
    onMutate: () => setRefusals([]),
    onSuccess: async () => {
      setDisabling(false)
      await refresh()
    },
    onError: (error) => setRefusals(refusalsOf(error))
  })
  const enable = useMutation({
    mutationFn: () => enableMonitor(monitor.id),
    onMutate: () => setRefusals([]),
    onSuccess: refresh,
    onError: (error) => setRefusals(refusalsOf(error))
  })

  return (
    <div aria-label={t("controls_aria")} className="space-y-3" role="group">
      <div className="flex flex-wrap items-center gap-2">
        <Link className="text-sm text-brand hover:underline" to={withRoutePrefix(`/monitors/${monitor.id}/edit`, prefix)}>
          {t("controls_edit")}
        </Link>
        <Button disabled={runNow.isPending} onClick={() => runNow.mutate()} variant="secondary">
          {runNow.isPending ? t("controls_run_now_pending") : t("controls_run_now")}
        </Button>
        {monitor.enabled ? (
          <Button disabled={disabling} onClick={() => setDisabling(true)} variant="secondary">
            {t("controls_disable")}
          </Button>
        ) : (
          <Button disabled={enable.isPending} onClick={() => enable.mutate()} variant="secondary">
            {t("controls_enable")}
          </Button>
        )}
      </div>
      {disabling ? (
        <DisableForm idPrefix="monitor-disable" onCancel={() => setDisabling(false)} onSubmit={(input) => disable.mutate(input)} pending={disable.isPending} />
      ) : null}
      <RefusalList refusals={refusals} />
    </div>
  )
}
