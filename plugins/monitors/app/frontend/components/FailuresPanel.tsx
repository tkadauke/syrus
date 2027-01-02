import { PluginBacklinks } from "@app/components/PluginBacklinks"
import { useState } from "react"
import { useMutation, useQueryClient } from "@tanstack/react-query"
import { Link, useLocation } from "react-router-dom"
import { Button } from "@app/components/Button"
import { Input } from "@app/components/Input"
import { RelativeTimestamp } from "@app/components/RelativeTimestamp"
import { TonePill } from "@app/components/StatusPill"
import { useT } from "@app/hooks/useT"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { acknowledgeFailure, type FailureEntry, type FailuresPanel as FailuresPanelData } from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { DeploysList } from "./DeploysList"
import { InvestigationPanel } from "./InvestigationPanel"
import { RefusalList } from "./RefusalList"

// Each row groups confirmations with the same failing step and outcome.
export function FailuresPanel({ failures, monitorId }: { failures: FailuresPanelData; monitorId: number }) {
  const { t } = useT("monitors")
  const count = failures.open.length + failures.past.length

  return (
    <div aria-label={t("failures_aria")} className="space-y-3" role="group">
      {count === 0 ? <p className="text-sm text-text-muted">{t("failures_empty")}</p> : null}
      {failures.open.length > 0 ? (
        <ul aria-label={t("failures_open_aria")} className="space-y-2">
          {failures.open.map((failure) => (
            <FailureRow failure={failure} key={failure.id} monitorId={monitorId} />
          ))}
        </ul>
      ) : null}
      {failures.past.length > 0 ? (
        <ul aria-label={t("failures_past_aria")} className="space-y-2">
          {failures.past.map((failure) => (
            <FailureRow failure={failure} key={failure.id} monitorId={monitorId} />
          ))}
        </ul>
      ) : null}
    </div>
  )
}

// One failure: its fingerprint, its runs and, while it is open, the control to
// acknowledge it. `monitorName` is given where failures of several monitors
// are listed together.
export function FailureRow({ failure, monitorId, monitorName }: { failure: FailureEntry; monitorId: number; monitorName?: string }) {
  const { t } = useT("monitors")
  const prefix = routePrefix(useLocation().pathname)
  const [acknowledging, setAcknowledging] = useState(false)
  const open = failure.state === "open"

  return (
    <li
      className="space-y-2 break-words rounded-[var(--radius-panel)] border border-border bg-surface p-3 text-sm"
      id={`failure-${failure.id}`}
      data-failure-id={failure.id}
    >
      <div className="flex flex-wrap items-center gap-2">
        <TonePill tone={open ? "red" : "gray"}>{t(open ? "failure_state_open" : "failure_state_closed")}</TonePill>
        {monitorName ? (
          <Link className="font-medium text-brand hover:underline" to={withRoutePrefix(`/monitors/${monitorId}`, prefix)}>
            {monitorName}
          </Link>
        ) : null}
        <span className="font-medium">{t("failure_title", { step: failure.step_id, outcome: t(`outcome_${failure.outcome_code}`) })}</span>
        <span className="text-text-muted">{t("failure_confirmations", { count: failure.failure_count })}</span>
        <span className="text-text-muted">
          {t("failure_opened")} <RelativeTimestamp value={failure.opened_at} fallback={t("not_started")} />
        </span>
        {open ? null : (
          <span className="text-text-muted">
            {t("failure_closed")} <RelativeTimestamp value={failure.closed_at} fallback={t("not_started")} />
          </span>
        )}
      </div>
      <p className="flex flex-wrap gap-3 text-text-muted">
        <Link className="text-brand hover:underline" to={withRoutePrefix(`/monitors/runs/${failure.first_run_id}`, prefix)}>
          {t("failure_first_run")}
        </Link>
        <Link className="text-brand hover:underline" to={withRoutePrefix(`/monitors/runs/${failure.last_run_id}`, prefix)}>
          {t("failure_last_run")}
        </Link>
      </p>
      <DeploysList deploys={failure.deploys} label={t("deploys_before_failure")} />
      {open ? <p className="text-text-muted">{t("failure_passes", { count: failure.consecutive_passes, needed: failure.close_after_passes })}</p> : null}
      {failure.acknowledged ? (
        <p>
          <TonePill tone="blue">{t("failure_acknowledged")}</TonePill> <span>{failure.acknowledgement_reason}</span>
        </p>
      ) : null}
      <PluginBacklinks type="failure" id={failure.failure_id} />
      <InvestigationPanel failure={failure} monitorId={monitorId} />
      {open && !failure.acknowledged ? (
        acknowledging ? (
          <AcknowledgeForm failureId={failure.failure_id} monitorId={monitorId} onDone={() => setAcknowledging(false)} />
        ) : (
          <Button onClick={() => setAcknowledging(true)} variant="secondary">
            {t("failure_acknowledge")}
          </Button>
        )
      ) : null}
    </li>
  )
}

function AcknowledgeForm({ failureId, monitorId, onDone }: { failureId: number; monitorId: number; onDone: () => void }) {
  const { t } = useT("monitors")
  const queryClient = useQueryClient()
  const [reason, setReason] = useState("")
  const acknowledge = useMutation({
    mutationFn: () => acknowledgeFailure(monitorId, failureId, reason),
    onSuccess: async () => {
      await Promise.all([queryClient.invalidateQueries({ queryKey: MONITORS_QUERY_KEY }), queryClient.invalidateQueries({ queryKey: ["bootstrap"] })])
      onDone()
    }
  })

  return (
    <form
      aria-label={t("failure_acknowledge_form")}
      className="space-y-2"
      onSubmit={(event) => {
        event.preventDefault()
        acknowledge.mutate()
      }}
    >
      <div className="flex flex-wrap items-end gap-3">
        <label className="min-w-48 flex-1 space-y-1">
          <span className="text-text-muted">{t("failure_acknowledge_reason")}</span>
          <Input onChange={(event) => setReason(event.target.value)} required value={reason} />
        </label>
        <Button disabled={acknowledge.isPending || reason.trim() === ""} type="submit">
          {t("failure_acknowledge_confirm")}
        </Button>
        <Button onClick={onDone} type="button" variant="secondary">
          {t("cancel")}
        </Button>
      </div>
      {acknowledge.isError ? <RefusalList error={acknowledge.error} fallback={t("failure_acknowledge_error")} /> : null}
    </form>
  )
}
