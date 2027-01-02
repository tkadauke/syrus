import { useContext, useState } from "react"
import { Link, useLocation } from "react-router-dom"
import { Button, Notice, Section, Text } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { ActionCompletion, root, useAction } from "./Editor"

type Proposal = { rule_id: number; violation_id: number; requested_outcome: string; repository: string; rendered_prompt: string; confirmation: string }
type Observations = { completed_at: string | null; resolved_by_check_at: string | null; recurrence_observed_at: string | null }
type JobLink = {
  id: number
  job_id: number
  job_ref: string
  violation_id: number
  operator_instructions?: { requested_outcome: string; version_number: number }
  observations?: Observations
}
export type JobPayload = { jobs?: JobLink[]; jobs_before?: number; filing?: Proposal }

export function FileJob({ proposal, reviewing = false }: { proposal: Proposal; reviewing?: boolean }) {
  const { t } = useT("data_invariants")
  const complete = useContext(ActionCompletion)
  const [review, setReview] = useState(reviewing)
  const action = useAction()
  const { rule_id, violation_id, confirmation, repository, requested_outcome } = proposal
  if (action.data?.status === "filed") return <Notice>{t("filed")}</Notice>
  if (!review)
    return (
      <Button variant="secondary" onClick={() => setReview(true)}>
        {t("fileJob")}
      </Button>
    )
  return (
    <div className="grid min-w-0 gap-3 break-words">
      <Text>{t("reviewJob", { repository, outcome: t(requested_outcome), id: violation_id })}</Text>
      <Text muted>{t("newJobPrompt")}</Text>
      <pre className="min-w-0 whitespace-pre-wrap [overflow-wrap:anywhere]">{proposal.rendered_prompt}</pre>
      <div className="flex flex-wrap gap-2">
        <Button
          variant="primary"
          disabled={action.isPending}
          onClick={() =>
            action.mutate({
              path: "/rules/" + rule_id + "/file_job",
              body: { violation_id, confirm: true, confirmation }
            })
          }
        >
          {t("confirmJob")}
        </Button>
        <Button variant="secondary" disabled={action.isPending} onClick={() => (complete ? complete("cancelled") : setReview(false))}>
          {t("cancelJob")}
        </Button>
      </div>
      {(action.isError || action.data?.status === "filing_failed") && <Notice tone="danger">{t("filingFailed")}</Notice>}
    </div>
  )
}

export function JobLinks({ data, showEpisodes = false }: { data: JobPayload; showEpisodes?: boolean }) {
  const { t } = useT("data_invariants")
  const { pathname, search } = useLocation()
  if (!data.filing && !data.jobs?.length) return null
  const params = new URLSearchParams(search)
  params.set("jobs_before", String(data.jobs_before))
  return (
    <Section.Root>
      <Section.Header>
        <Section.Title>{t("linkedJobs")}</Section.Title>
      </Section.Header>
      {data.filing && <FileJob key={data.filing.confirmation} proposal={data.filing} />}
      {data.jobs?.map(({ id, job_id, job_ref, violation_id, operator_instructions: request, observations }) => (
        <div key={id ?? job_id} className="grid min-w-0 gap-1 break-words border-b border-border py-3">
          <div className="flex flex-wrap gap-3">
            <Link to={"/jobs/" + job_id}>{job_ref}</Link>
            {showEpisodes && (
              <Link to={root + "/violations/" + violation_id}>
                {t("violation")} #{violation_id}
              </Link>
            )}
          </div>
          {request && <Text muted>{t("instructionLabel", { outcome: t(request.requested_outcome), version: request.version_number })}</Text>}
          {observations && (
            <>
              <Text>
                {observations.resolved_by_check_at
                  ? t("verifiedResolution", { time: new Date(observations.resolved_by_check_at).toLocaleString() })
                  : t("unverifiedResolution")}
              </Text>
              {observations.completed_at && (
                <Text muted>
                  {t("jobCompleted", { time: new Date(observations.completed_at).toLocaleString() })} ·{" "}
                  {observations.recurrence_observed_at
                    ? t("newEpisode", { time: new Date(observations.recurrence_observed_at).toLocaleString() })
                    : t("noNewEpisode")}
                </Text>
              )}
            </>
          )}
        </div>
      ))}
      {data.jobs_before && <Link to={pathname + "?" + params}>{t("older")}</Link>}
    </Section.Root>
  )
}
