<<<<<<< HEAD
import { useState } from "react"
import { useMutation, useQueryClient } from "@tanstack/react-query"
import { Link, useLocation } from "react-router-dom"
import { Button } from "@app/components/Button"
import { Input } from "@app/components/Input"
import { RelativeTimestamp } from "@app/components/RelativeTimestamp"
import { TonePill } from "@app/components/StatusPill"
import { useT } from "@app/hooks/useT"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { acknowledgeIncident, type IncidentEntry, type IncidentsPanel as IncidentsPanelData } from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { DeploysList } from "./DeploysList"
import { RefusalList } from "./RefusalList"

// Open and past incidents of a monitor. An incident opens on a confirmed
// failure, is extended by further confirmed failures with the same fingerprint
// (failing step and outcome code) and closes after two passing runs in a row.
export function IncidentsPanel({ incidents, monitorId }: { incidents: IncidentsPanelData; monitorId: number }) {
=======
import { useT } from "@app/hooks/useT"
import type { IncidentsPanel as IncidentsPanelData } from "../api/monitors"

// Open and past incidents of a monitor. Incident records are added with
// confirmation and incidents; until a monitor has any, the panel is empty.
export function IncidentsPanel({ incidents }: { incidents: IncidentsPanelData }) {
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
  const { t } = useT("monitors")
  const count = incidents.open.length + incidents.past.length

  return (
<<<<<<< HEAD
    <div aria-label={t("incidents_aria")} className="space-y-3" role="group">
      {count === 0 ? <p className="text-sm text-text-muted">{t("incidents_empty")}</p> : null}
      {incidents.open.length > 0 ? (
        <ul aria-label={t("incidents_open_aria")} className="space-y-2">
          {incidents.open.map((incident) => (
            <IncidentRow incident={incident} key={incident.id} monitorId={monitorId} />
          ))}
        </ul>
      ) : null}
      {incidents.past.length > 0 ? (
        <ul aria-label={t("incidents_past_aria")} className="space-y-2">
          {incidents.past.map((incident) => (
            <IncidentRow incident={incident} key={incident.id} monitorId={monitorId} />
          ))}
        </ul>
      ) : null}
    </div>
  )
}

// One incident: its fingerprint, its runs and, while it is open, the control to
// acknowledge it. `monitorName` is given where incidents of several monitors
// are listed together.
export function IncidentRow({ incident, monitorId, monitorName }: { incident: IncidentEntry; monitorId: number; monitorName?: string }) {
  const { t } = useT("monitors")
  const prefix = routePrefix(useLocation().pathname)
  const [acknowledging, setAcknowledging] = useState(false)
  const open = incident.state === "open"

  return (
    <li className="space-y-2 rounded-[var(--radius-panel)] border border-border bg-surface p-3 text-sm" data-incident-id={incident.id}>
      <div className="flex flex-wrap items-center gap-2">
        <TonePill tone={open ? "red" : "gray"}>{t(open ? "incident_state_open" : "incident_state_closed")}</TonePill>
        {monitorName ? (
          <Link className="font-medium text-brand hover:underline" to={withRoutePrefix(`/monitors/${monitorId}`, prefix)}>
            {monitorName}
          </Link>
        ) : null}
        <span className="font-medium">{t("incident_title", { step: incident.step_id, outcome: t(`outcome_${incident.outcome_code}`) })}</span>
        <span className="text-text-muted">{t("incident_failures", { count: incident.failure_count })}</span>
        <span className="text-text-muted">
          {t("incident_opened")} <RelativeTimestamp value={incident.opened_at} fallback={t("not_started")} />
        </span>
        {open ? null : (
          <span className="text-text-muted">
            {t("incident_closed")} <RelativeTimestamp value={incident.closed_at} fallback={t("not_started")} />
          </span>
        )}
      </div>
      <p className="flex flex-wrap gap-3 text-text-muted">
        <Link className="text-brand hover:underline" to={withRoutePrefix(`/monitors/runs/${incident.first_run_id}`, prefix)}>
          {t("incident_first_run")}
        </Link>
        <Link className="text-brand hover:underline" to={withRoutePrefix(`/monitors/runs/${incident.last_run_id}`, prefix)}>
          {t("incident_last_run")}
        </Link>
      </p>
      <DeploysList deploys={incident.deploys} label={t("deploys_before_incident")} />
      {open ? <p className="text-text-muted">{t("incident_passes", { count: incident.consecutive_passes, needed: incident.close_after_passes })}</p> : null}
      {incident.acknowledged ? (
        <p>
          <TonePill tone="blue">{t("incident_acknowledged")}</TonePill> <span>{incident.acknowledgement_reason}</span>
        </p>
      ) : null}
      {open && !incident.acknowledged ? (
        acknowledging ? (
          <AcknowledgeForm incidentId={incident.id} monitorId={monitorId} onDone={() => setAcknowledging(false)} />
        ) : (
          <Button onClick={() => setAcknowledging(true)} variant="secondary">
            {t("incident_acknowledge")}
          </Button>
        )
      ) : null}
    </li>
  )
}

function AcknowledgeForm({ incidentId, monitorId, onDone }: { incidentId: number; monitorId: number; onDone: () => void }) {
  const { t } = useT("monitors")
  const queryClient = useQueryClient()
  const [reason, setReason] = useState("")
  const acknowledge = useMutation({
    mutationFn: () => acknowledgeIncident(monitorId, incidentId, reason),
    onSuccess: async () => {
      await queryClient.invalidateQueries({ queryKey: MONITORS_QUERY_KEY })
      onDone()
    }
  })

  return (
    <form
      aria-label={t("incident_acknowledge_form")}
      className="space-y-2"
      onSubmit={(event) => {
        event.preventDefault()
        acknowledge.mutate()
      }}
    >
      <div className="flex flex-wrap items-end gap-3">
        <label className="min-w-48 flex-1 space-y-1">
          <span className="text-text-muted">{t("incident_acknowledge_reason")}</span>
          <Input onChange={(event) => setReason(event.target.value)} required value={reason} />
        </label>
        <Button disabled={acknowledge.isPending || reason.trim() === ""} type="submit">
          {t("incident_acknowledge_confirm")}
        </Button>
        <Button onClick={onDone} type="button" variant="secondary">
          {t("cancel")}
        </Button>
      </div>
      {acknowledge.isError ? <RefusalList error={acknowledge.error} fallback={t("incident_acknowledge_error")} /> : null}
    </form>
  )
}
=======
    <div aria-label={t("incidents_aria")} role="group">
      {count === 0 ? <p className="text-sm text-text-muted">{t("incidents_empty")}</p> : null}
    </div>
  )
}
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
