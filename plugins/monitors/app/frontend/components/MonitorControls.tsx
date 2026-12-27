import { useState } from "react"
import { useMutation, useQueryClient } from "@tanstack/react-query"
import { Link, useLocation, useNavigate } from "react-router-dom"
import { Button } from "@app/components/Button"
import { Notice } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { disableMonitor, enableMonitor, runMonitorNow, type MonitorSettings, type SaveOutcome } from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { DisableForm } from "./DisableForm"
import { RefusalList } from "./RefusalList"

// Edit, run now, and disable or enable the whole monitor.
export function MonitorControls({ monitor }: { monitor: MonitorSettings }) {
  const { t } = useT("monitors")
  const navigate = useNavigate()
  const prefix = routePrefix(useLocation().pathname)
  const queryClient = useQueryClient()
  const [disabling, setDisabling] = useState(false)
  const [outcome, setOutcome] = useState<SaveOutcome | null>(null)
  const refresh = () => queryClient.invalidateQueries({ queryKey: MONITORS_QUERY_KEY })

  const runNow = useMutation({
    mutationFn: () => runMonitorNow(monitor.id),
    onSuccess: async ({ run }) => {
      await refresh()
      navigate(withRoutePrefix(`/monitors/runs/${run.id}`, prefix))
    }
  })
  const disable = useMutation({
    mutationFn: (body: Parameters<typeof disableMonitor>[1]) => disableMonitor(monitor.id, body),
    onSuccess: async (saved) => {
      setDisabling(false)
      setOutcome(saved)
      await refresh()
    }
  })
  const enable = useMutation({
    mutationFn: () => enableMonitor(monitor.id),
    onSuccess: async () => {
      setOutcome(null)
      await refresh()
    }
  })

  return (
    <div aria-label={t("controls_aria")} className="space-y-3" role="group">
      <div className="flex flex-wrap items-center gap-2">
        <Link className="text-sm text-brand hover:underline" to={withRoutePrefix(`/monitors/${monitor.id}/edit`, prefix)}>
          {t("edit_monitor")}
        </Link>
        <Button disabled={runNow.isPending} onClick={() => runNow.mutate()} variant="secondary">
          {runNow.isPending ? t("run_now_pending") : t("run_now")}
        </Button>
        {monitor.enabled ? (
          <Button disabled={disabling} onClick={() => setDisabling(true)} variant="secondary">
            {t("disable_monitor")}
          </Button>
        ) : (
          <Button disabled={enable.isPending} onClick={() => enable.mutate()} variant="secondary">
            {t("enable_monitor")}
          </Button>
        )}
      </div>
      {runNow.isError ? <RefusalList error={runNow.error} fallback={t("run_now_error")} /> : null}
      {outcome?.held_for_approval ? <Notice tone="warning">{t("monitor_change_held", { number: outcome.version?.number ?? 0 })}</Notice> : null}
      {enable.isError ? <RefusalList error={enable.error} fallback={t("enable_error")} /> : null}
      {disabling ? (
        <DisableForm
          error={disable.error}
          label={t("disable_monitor_form")}
          noExpiryHint={t("disable_monitor_no_expiry_hint")}
          onCancel={() => setDisabling(false)}
          onSubmit={(body) => disable.mutate(body)}
          pending={disable.isPending}
        />
      ) : null}
    </div>
  )
}
