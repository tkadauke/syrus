import { Evidence, scrollToAnchor } from "./Timeline"
import { useCallback, useRef, useState } from "react"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { Link, useLocation } from "react-router-dom"
import { getJson, postJson } from "@app/api/client"
import { Button } from "@app/components/Button"
import { Checkbox } from "@app/components/Checkbox"
import { Card } from "@app/components/Card"
import { Input } from "@app/components/Input"
import { useT } from "@app/hooks/useT"
import { Filing } from "./Filing"

const path = "/api/v1/app/incident_decisions"
type Outcome = "recorded" | "attached" | "accepted" | "denied" | "withdrawn" | "superseded"
type Attribution = {
  user_id: number
  actor_kind?: string
  coworker_id?: number | null
  run_id: number | null
  created_at: string
}
export type Request = {
  id: number
  action: string
  revision: string
  source?: { display_id: string; title: string; web_path: string }
  proposal: Record<string, string | number | boolean>
  repository_ids?: number[]
  repositories?: string[]
  rationale: string
  evidence: string
  requester: Attribution
  decision: (Attribution & { outcome: Outcome; reason: string | null; result_incident_id: number | null }) | null
  can_decide: boolean
  can_withdraw: boolean
}

export function DecisionCard({ row }: { row: Request }) {
  const { t } = useT("incidents")
  const client = useQueryClient()
  const [editing, setEditing] = useState(false)
  const [reason, setReason] = useState("")
  const restricted = row.action === "sign_off" && row.proposal.follow_up === "restricted"
  const [acknowledged, setAcknowledged] = useState<string>()
  const confirmed = restricted && acknowledged === row.revision
  const decide = useMutation({
    mutationFn: (outcome: Outcome) =>
      postJson(`${path}/${row.id}/decide`, {
        outcome,
        revision: row.revision,
        reason: reason.trim() || null,
        ...(confirmed && outcome === "accepted" ? { acknowledge_restricted: true } : {})
      }),
    retry: false,
    onSuccess: () => client.invalidateQueries({ queryKey: ["incidents"] }),
    onSettled: () => client.invalidateQueries({ queryKey: ["incidentDecisions"] })
  })
  const actor = (event: Attribution) =>
    (event.coworker_id ? t("coworker", { user: event.coworker_id }) + " · " : "") +
    t(event.run_id ? "agent" : event.actor_kind === "agent" ? "chatAgent" : "human", { user: event.user_id, run: event.run_id }) +
    " · " +
    new Date(event.created_at).toLocaleString()
  const result = row.decision
  if (editing && !result && row.can_decide) return <Filing row={row} close={() => setEditing(false)} />
  return (
    <Card>
      <h3 className="font-semibold">{t(row.action)}</h3>
      {row.source && (
        <Link className="block break-words text-brand hover:underline" to={row.source.web_path}>
          {row.source.display_id} · {row.source.title}
        </Link>
      )}
      {row.action === "merge" && (
        <div className="my-2 space-y-1">
          <p>{t("mergeEffect")}</p>
          {row.proposal.different_audience && <strong>{t("differentAudience")}</strong>}
        </div>
      )}
      {row.action === "expand_audience" && <p className="mt-2">{t("exposure")}</p>}
      <p className="text-sm text-text-secondary">{actor(row.requester)}</p>
      <dl className="my-3 space-y-2">
        {Object.entries({ ...row.proposal, rationale: row.rationale, evidence: row.evidence })
          .filter(([field]) => field !== "different_audience")
          .map(([field, value]) => (
            <div key={field}>
              <dt className="text-sm text-text-secondary">{t(`fields.${field}`)}</dt>
              <dd className="whitespace-pre-wrap">
                {field === "canonical" ? (
                  <Link to={`/incidents/${value}`} className="text-brand hover:underline">
                    {value}
                  </Link>
                ) : field === "uncertainty" ? (
                  t(value === "known" ? "causeKnown" : "causeUnknown")
                ) : field === "follow_up" && (restricted || row.proposal.follow_up_id) ? (
                  t("prevention." + value)
                ) : field === "template" ? (
                  t(String(value))
                ) : field === "evidence" && row.action === "update" ? (
                  <Evidence value={row.evidence} path={row.source?.web_path} />
                ) : (
                  value
                )}
              </dd>
            </div>
          ))}
        {row.repositories && (
          <div>
            <dt>{t("audience")}</dt>
            <dd>{row.repositories.join(", ")}</dd>
          </div>
        )}
      </dl>
      {result ? (
        <div>
          <strong>{t(result.outcome)}</strong> · {actor(result)}
          {result.reason && <p>{result.reason}</p>}
          {result.result_incident_id && (
            <Link className="block text-brand hover:underline" to={`/incidents/INC-${result.result_incident_id}`}>
              INC-{result.result_incident_id}
            </Link>
          )}
        </div>
      ) : (
        <>
          <p>{t("pending")}</p>
          {(row.can_decide || row.can_withdraw) && (
            <fieldset disabled={decide.isPending} className="mt-2 min-w-0 space-y-2">
              <label className="block">
                {t("reason")}
                <Input value={reason} onChange={(e) => setReason(e.target.value)} />
              </label>
              {restricted && row.can_decide && (
                <Checkbox
                  label={t("confirmRestricted")}
                  checked={confirmed}
                  onChange={(event) => setAcknowledged(event.target.checked ? row.revision : undefined)}
                />
              )}
              <div className="flex flex-wrap gap-2">
                {row.can_decide && (
                  <>
                    {row.action === "file" ? (
                      <Button onClick={() => setEditing(true)}>{t("review")}</Button>
                    ) : (
                      <Button disabled={restricted && !confirmed} onClick={() => decide.mutate("accepted")}>
                        {t(row.action === "merge" ? "confirmMerge" : row.action === "sign_off" ? "sign_off" : "accept")}
                      </Button>
                    )}
                    <Button variant="danger" disabled={!reason.trim()} onClick={() => decide.mutate("denied")}>
                      {t(row.action === "file" ? "dismiss" : "deny")}
                    </Button>
                  </>
                )}
                {row.can_withdraw && (
                  <Button variant="secondary" onClick={() => decide.mutate("withdrawn")}>
                    {t("withdraw")}
                  </Button>
                )}
              </div>
              {decide.isError && <p role="alert">{t("failed")}</p>}
            </fieldset>
          )}
        </>
      )}
    </Card>
  )
}

export function Decisions({ reference, revealId }: { reference?: string; revealId?: number }) {
  const { t } = useT("incidents")
  const { hash } = useLocation()
  const [page, setPage] = useState<{ before: number | null; revealId?: number }>({ before: null })
  // A new request belongs on the latest page, even when browsing older decisions.
  const before = page.revealId === revealId ? page.before : null
  const setBefore = (cursor: number | null) => setPage({ before: cursor, revealId })
  const revealed = useRef<number | undefined>(undefined)
  const reveal = useCallback(
    (card: HTMLDivElement | null) => {
      if (!card || revealed.current === revealId) return
      revealed.current = revealId
      card.scrollIntoView?.({ block: "start" })
    },
    [revealId]
  )
  const [history, setHistory] = useState(false)
  const params = new URLSearchParams()
  if (reference) params.set("incident_id", reference)
  if (history) params.set("history", "1")
  if (before) params.set("before", String(before))
  const url = params.size ? `${path}?${params}` : path
  const { data, isError } = useQuery({
    queryKey: ["incidentDecisions", url],
    queryFn: ({ signal }) => getJson<{ decisions: Request[]; state: string | null; next_before: number | null }>(url, { signal }),
    refetchInterval: 30000,
    gcTime: 0,
    retry: false
  })
  if (isError) return <p role="alert">{t("unavailable")}</p>
  if (!data?.decisions || (reference && !before && !data.decisions.length)) return null
  return (
    <section ref={hash === "#incident-decisions" ? scrollToAnchor : undefined} id="incident-decisions" className="scroll-mt-16 space-y-3 break-words">
      <h2 className="font-semibold">
        {t(reference ? "decisions" : history ? "history" : "inbox")}
        {data.state && ` · ${t(data.state)}`}
      </h2>
      {!data.decisions.length && <p>{t("noRequests")}</p>}
      {data.decisions.map((row) => (
        <div key={row.id} ref={row.id === revealId ? reveal : undefined} className="scroll-mt-16">
          <DecisionCard row={row} />
        </div>
      ))}
      <div className="flex flex-wrap gap-2">
        {!reference && (
          <Button
            variant="secondary"
            onClick={() => {
              setBefore(null)
              setHistory(!history)
            }}
          >
            {t(history ? "inbox" : "history")}
          </Button>
        )}
        {before && (
          <Button variant="secondary" onClick={() => setBefore(null)}>
            {t("latest")}
          </Button>
        )}
        {data.next_before && (
          <Button variant="secondary" onClick={() => setBefore(data.next_before)}>
            {t("olderRequests")}
          </Button>
        )}
      </div>
    </section>
  )
}

export function ProposalUnavailable() {
  const { t } = useT("incidents")
  return <p>{t("unavailable")}</p>
}

export function ProposalCard({ id }: { id: number }) {
  const { data, isError } = useQuery({
    queryKey: ["incidentDecisions", "card", id],
    queryFn: ({ signal }) => getJson<{ decision: Request }>(path + "/" + id, { signal }),
    retry: false,
    gcTime: 0,
    refetchInterval: (query) => (query.state.data?.decision?.decision ? false : 15000)
  })
  if (isError || (data?.decision && data.decision.action !== "file" && data.decision.can_decide && !data.decision.source)) return <ProposalUnavailable />
  return data?.decision ? <DecisionCard row={data.decision} /> : null
}
