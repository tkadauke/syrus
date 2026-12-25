import { useMutation, useQueryClient } from "@tanstack/react-query"
import { Link, useLocation } from "react-router-dom"
import { Button } from "@app/components/Button"
import { TonePill } from "@app/components/StatusPill"
import { useT } from "@app/hooks/useT"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { decideInvestigation, investigateIncident, type IncidentEntry, type InvestigationEntry, type InvestigationProposal } from "../api/monitors"
import { MONITORS_QUERY_KEY } from "../api/monitorsLive"
import { RefusalList } from "./RefusalList"

const VERDICT_TONES = { product_regression: "red", environment: "amber", provider_outage: "amber", monitor_defect: "blue", inconclusive: "gray" } as const

// What an incident shows about its investigation: the button that starts the
// one investigation, then its verdict, evidence and the one proposed fix with
// the buttons to accept or reject it. Every field is a stored value; the
// decision to show a button is the server's `can_investigate` / `can_decide`.
export function InvestigationPanel({ incident, monitorId }: { incident: IncidentEntry; monitorId: number }) {
  const { t } = useT("monitors")
  const investigation = incident.investigation

  if (!investigation) {
    if (incident.state !== "open") return null
    return incident.can_investigate ? (
      <StartInvestigation incidentId={incident.id} monitorId={monitorId} />
    ) : (
      <p className="text-text-muted">{t("investigation_unlinked")}</p>
    )
  }

  return (
    <section
      aria-label={t("investigation_aria")}
      className="space-y-2 rounded-[var(--radius-panel)] border border-border p-3"
      data-investigation-id={investigation.id}
    >
      <InvestigationHeader investigation={investigation} />
      {investigation.needs_decision ? (
        <p className="text-warning-text" role="alert">
          {t("investigation_needs_decision", { reason: t(`investigation_escalation_${investigation.escalation_reason}`) })}
        </p>
      ) : null}
      {investigation.state === "failed" ? <p className="text-text-muted">{t(`investigation_failure_${investigation.failure_code}`)}</p> : null}
      {investigation.state === "reported" ? <Report incidentId={incident.id} investigation={investigation} monitorId={monitorId} /> : null}
    </section>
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
        {t("incident_investigate")}
      </Button>
      {start.isError ? <RefusalList error={start.error} fallback={t("incident_investigate_error")} /> : null}
    </div>
  )
}

function InvestigationHeader({ investigation }: { investigation: InvestigationEntry }) {
  const { t } = useT("monitors")
  const prefix = routePrefix(useLocation().pathname)

  return (
    <div className="flex flex-wrap items-center gap-2">
      <span className="font-medium">{t("investigation_heading")}</span>
      <TonePill tone={investigation.state === "failed" ? "red" : investigation.state === "started" ? "blue" : "gray"}>
        {t(`investigation_state_${investigation.state}`)}
      </TonePill>
      {investigation.verdict ? <TonePill tone={VERDICT_TONES[investigation.verdict]}>{t(`verdict_${investigation.verdict}`)}</TonePill> : null}
      <span className="text-text-muted">{t(`investigation_started_by_${investigation.started_by}`)}</span>
      {investigation.job_id ? (
        <Link className="text-brand hover:underline" to={withRoutePrefix(`/jobs/${investigation.job_id}`, prefix)}>
          {t("investigation_job_link")}
        </Link>
      ) : null}
    </div>
  )
}

function Report({ incidentId, investigation, monitorId }: { incidentId: number; investigation: InvestigationEntry; monitorId: number }) {
  const { t } = useT("monitors")
  const prefix = routePrefix(useLocation().pathname)

  return (
    <div className="space-y-2">
      {investigation.summary ? <p>{investigation.summary}</p> : null}
      {investigation.evidence.length > 0 ? (
        <p className="text-text-muted">
          {t("investigation_evidence")}: {investigation.evidence.map((reference) => t(`evidence_${reference.kind}`, { id: reference.id })).join(", ")}
        </p>
      ) : null}
      {investigation.proposal ? <Proposal proposal={investigation.proposal} /> : null}
      {investigation.decision && investigation.decision !== "pending" ? (
        <p className="flex flex-wrap items-center gap-2">
          <TonePill tone={investigation.decision === "rejected" ? "gray" : "green"}>{t(`decision_${investigation.decision}`)}</TonePill>
          {investigation.fix_job_id ? (
            <Link className="text-brand hover:underline" to={withRoutePrefix(`/jobs/${investigation.fix_job_id}`, prefix)}>
              {t("investigation_fix_job_link")}
            </Link>
          ) : null}
        </p>
      ) : null}
      {investigation.can_decide ? <DecisionButtons incidentId={incidentId} monitorId={monitorId} /> : null}
    </div>
  )
}

function Proposal({ proposal }: { proposal: InvestigationProposal }) {
  const { t } = useT("monitors")

  return (
    <div className="space-y-1" data-proposal-kind={proposal.kind}>
      <p className="font-medium">{t(`proposal_${proposal.kind}`)}</p>
      {proposal.kind === "fix_job" ? (
        <>
          <p>{proposal.title}</p>
          <p className="whitespace-pre-wrap text-text-muted">{proposal.description}</p>
        </>
      ) : null}
      {proposal.kind === "monitor_change" ? (
        <p className="text-text-muted">
          {[proposal.definition ? t("proposal_changes_definition") : null, proposal.settings ? t("proposal_changes_settings") : null]
            .filter(Boolean)
            .join(", ")}
        </p>
      ) : null}
      {proposal.kind === "rollback" ? <p className="text-text-muted">{t("proposal_rollback_revision", { revision: proposal.revision })}</p> : null}
    </div>
  )
}

function DecisionButtons({ incidentId, monitorId }: { incidentId: number; monitorId: number }) {
  const { t } = useT("monitors")
  const queryClient = useQueryClient()
  const decide = useMutation({
    mutationFn: (decision: "accept" | "reject") => decideInvestigation(monitorId, incidentId, decision),
    onSuccess: () => queryClient.invalidateQueries({ queryKey: MONITORS_QUERY_KEY })
  })

  return (
    <div className="space-y-2">
      <div className="flex flex-wrap gap-2">
        <Button disabled={decide.isPending} onClick={() => decide.mutate("accept")}>
          {t("proposal_accept")}
        </Button>
        <Button disabled={decide.isPending} onClick={() => decide.mutate("reject")} variant="secondary">
          {t("proposal_reject")}
        </Button>
      </div>
      {decide.isError ? <RefusalList error={decide.error} fallback={t("proposal_decide_error")} /> : null}
    </div>
  )
}
