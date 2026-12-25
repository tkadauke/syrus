import { useState } from "react"
import { useMutation, useQueryClient } from "@tanstack/react-query"
import { Link, useLocation } from "react-router-dom"
import { Button } from "@app/components/Button"
import { Input } from "@app/components/Input"
import { TonePill } from "@app/components/StatusPill"
import { useT } from "@app/hooks/useT"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import {
  acceptInvestigation,
  investigateIncident,
  rejectInvestigation,
  type IncidentEntry,
  type InvestigationEntry,
  type InvestigationProposal
} from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { RefusalList } from "./RefusalList"

// An incident's investigation: the verdict with the evidence it relied on and
// the one proposed fix, with buttons to accept or reject it. Nothing is applied
// until an operator accepts, unless the monitor files product regression fix
// Jobs itself. An inconclusive or failed investigation asks for the operator's
// own decision and is never retried.
export function InvestigationPanel({ incident, monitorId }: { incident: IncidentEntry; monitorId: number }) {
  const { t } = useT("monitors")
  const investigation = incident.investigation

  if (!investigation) {
    return incident.state === "open" && incident.can_investigate ? <StartInvestigation incidentId={incident.id} monitorId={monitorId} /> : null
  }
  return (
    <section
      aria-label={t("investigation_aria")}
      className="space-y-2 rounded-[var(--radius-panel)] border border-border p-3"
      data-investigation-id={investigation.id}
    >
      <div className="flex flex-wrap items-center gap-2">
        <span className="font-medium">{t("investigation_heading")}</span>
        <StatePill investigation={investigation} />
        {investigation.verdict ? (
          <TonePill tone={investigation.verdict === "inconclusive" ? "gray" : "amber"}>{t(`verdict_${investigation.verdict}`)}</TonePill>
        ) : null}
        <JobLink jobId={investigation.job_id} label={t("investigation_job")} />
      </div>
      {investigation.needs_decision ? (
        <p className="text-sm" role="status">
          {t(investigation.escalation_reason === "failed" ? "investigation_needs_decision_failed" : "investigation_needs_decision_inconclusive")}
        </p>
      ) : null}
      {investigation.summary ? <p className="whitespace-pre-wrap text-sm">{investigation.summary}</p> : null}
      <Evidence investigation={investigation} />
      {investigation.proposal ? (
        <Proposal incidentId={incident.id} investigation={investigation} monitorId={monitorId} proposal={investigation.proposal} />
      ) : null}
    </section>
  )
}

function StatePill({ investigation }: { investigation: InvestigationEntry }) {
  const { t } = useT("monitors")
  const tone = investigation.state === "failed" ? "red" : investigation.state === "reported" ? "green" : "blue"
  return <TonePill tone={tone}>{t(`investigation_state_${investigation.state}`)}</TonePill>
}

function JobLink({ jobId, label }: { jobId: number | null; label: string }) {
  const prefix = routePrefix(useLocation().pathname)
  if (jobId == null) return null
  return (
    <Link className="text-sm text-brand hover:underline" to={withRoutePrefix(`/jobs/${jobId}`, prefix)}>
      {label}
    </Link>
  )
}

function Evidence({ investigation }: { investigation: InvestigationEntry }) {
  const { t } = useT("monitors")
  if (investigation.evidence.length === 0) return null
  return (
    <ul aria-label={t("investigation_evidence_aria")} className="flex flex-wrap gap-2 text-xs text-text-muted">
      {investigation.evidence.map((reference) => (
        <li key={`${reference.type}-${reference.id}`}>{t(`investigation_evidence_${reference.type}`, { id: reference.id })}</li>
      ))}
    </ul>
  )
}

function StartInvestigation({ incidentId, monitorId }: { incidentId: number; monitorId: number }) {
  const { t } = useT("monitors")
  const queryClient = useQueryClient()
  const start = useMutation({
    mutationFn: () => investigateIncident(monitorId, incidentId),
    onSuccess: () => queryClient.invalidateQueries({ queryKey: MONITORS_QUERY_KEY })
  })

  return (
    <div className="space-y-2">
      <Button disabled={start.isPending} onClick={() => start.mutate()} variant="secondary">
        {t("investigation_start")}
      </Button>
      {start.isError ? <RefusalList error={start.error} fallback={t("investigation_start_error")} /> : null}
    </div>
  )
}

function proposalSummary(proposal: InvestigationProposal, t: (key: string, options?: Record<string, unknown>) => string) {
  switch (proposal.kind) {
    case "fix_job":
      return { title: proposal.title, detail: proposal.description }
    case "monitor_change":
      return { title: t("proposal_monitor_change"), detail: proposal.reason }
    case "rollback":
      return { title: t("proposal_rollback", { revision: proposal.new_revision, previous: proposal.old_revision ?? "—" }), detail: proposal.reason }
  }
}

function Proposal({
  incidentId,
  investigation,
  monitorId,
  proposal
}: {
  incidentId: number
  investigation: InvestigationEntry
  monitorId: number
  proposal: InvestigationProposal
}) {
  const { t } = useT("monitors")
  const queryClient = useQueryClient()
  const [rejecting, setRejecting] = useState(false)
  const [reason, setReason] = useState("")
  const refresh = () => queryClient.invalidateQueries({ queryKey: MONITORS_QUERY_KEY })
  const accept = useMutation({ mutationFn: () => acceptInvestigation(monitorId, incidentId), onSuccess: refresh })
  const reject = useMutation({
    mutationFn: () => rejectInvestigation(monitorId, incidentId, reason),
    onSuccess: async () => {
      await refresh()
      setRejecting(false)
    }
  })
  const summary = proposalSummary(proposal, t)
  const pending = investigation.proposal_state === "proposed"

  return (
    <div aria-label={t("proposal_aria")} className="space-y-2 text-sm" role="group">
      <div className="flex flex-wrap items-center gap-2">
        <span className="font-medium">{t("proposal_heading")}</span>
        <TonePill tone="gray">{t(`proposal_kind_${proposal.kind}`)}</TonePill>
        {investigation.proposal_state ? <TonePill tone={pending ? "blue" : "gray"}>{t(`proposal_state_${investigation.proposal_state}`)}</TonePill> : null}
        <JobLink jobId={investigation.filed_job_id} label={t("proposal_filed_job")} />
      </div>
      <p className="font-medium">{summary.title}</p>
      <p className="whitespace-pre-wrap text-text-muted">{summary.detail}</p>
      {investigation.proposal_decision_reason ? <p className="text-text-muted">{investigation.proposal_decision_reason}</p> : null}
      {pending ? (
        rejecting ? (
          <form
            aria-label={t("proposal_reject_form")}
            className="flex flex-wrap items-end gap-3"
            onSubmit={(event) => {
              event.preventDefault()
              reject.mutate()
            }}
          >
            <label className="min-w-48 flex-1 space-y-1">
              <span className="text-text-muted">{t("proposal_reject_reason")}</span>
              <Input onChange={(event) => setReason(event.target.value)} value={reason} />
            </label>
            <Button disabled={reject.isPending} type="submit">
              {t("proposal_reject_confirm")}
            </Button>
            <Button onClick={() => setRejecting(false)} type="button" variant="secondary">
              {t("cancel")}
            </Button>
          </form>
        ) : (
          <div className="flex flex-wrap gap-2">
            <Button disabled={accept.isPending} onClick={() => accept.mutate()} variant="primary">
              {t("proposal_accept")}
            </Button>
            <Button onClick={() => setRejecting(true)} variant="secondary">
              {t("proposal_reject")}
            </Button>
          </div>
        )
      ) : null}
      {accept.isError ? <RefusalList error={accept.error} fallback={t("proposal_accept_error")} /> : null}
      {reject.isError ? <RefusalList error={reject.error} fallback={t("proposal_reject_error")} /> : null}
    </div>
  )
}
