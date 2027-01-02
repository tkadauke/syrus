import { useActionPublisher } from "@app/pluginSdk"
import { useState, type ReactNode } from "react"
import { Link, useLocation, useSearchParams } from "react-router-dom"
import { Button } from "@app/components/Button"
import { Card } from "@app/components/Card"
import { CopyableSlug } from "@app/components/CopyableSlug"
import { Modal } from "@app/components/Modal"
import { useT } from "@app/hooks/useT"
import { DecisionCard, Decisions, PendingRequests, ProposalCard, usePending } from "./Decisions"
import { DetailTabs } from "./DetailTabs"
import { GroupChat } from "./GroupChat"
import type { Detail } from "./IncidentView"
import { Participants, Subscription, useTeam } from "./Participants"
import { ResponsePanel, ResponseSummary } from "./ResponsePanel"
import { Timeline, scrollToAnchor, type useTimelineComposer } from "./Timeline"
import { Work } from "./Work"
import { Graphs } from "./Graphs"
import { Review } from "./Review"

function useLocalDate() {
  const { t, i18n } = useT("incidents")
  return (value?: string) =>
    value && Number.isFinite(Date.parse(value)) ? new Date(value).toLocaleString(i18n.language, { dateStyle: "medium", timeStyle: "short" }) : t("unknownTime")
}

function Metadata({ record }: { record: Detail }) {
  const { t, i18n } = useT("incidents")
  const date = useLocalDate()
  const { data } = useTeam(record.display_id)
  const live = record.response
  const last = live?.intervals.at(-1)
  const lead =
    data?.responders?.find((person) => person.key === data.lead)?.name ||
    (live?.lead_coworker_id
      ? t("coworker", { user: live.lead_coworker_id })
      : live?.lead_user_id
        ? t("human", { user: live.lead_user_id })
        : t("report.unassigned"))
  const minutes = last?.started_at
    ? Math.floor(((last.impact_ended_at ? Date.parse(last.impact_ended_at) : Date.now()) - Date.parse(last.started_at)) / 60000)
    : NaN
  const unit = (value: number, unit: string) => value.toLocaleString(i18n.language, { style: "unit", unit, unitDisplay: "short" })
  const duration =
    minutes >= 0
      ? [minutes >= 60 && unit(Math.floor(minutes / 60), "hour"), unit(minutes % 60, "minute"), !last?.impact_ended_at && t("ongoing")]
          .filter(Boolean)
          .join(" ")
      : "—"
  const fields: [string, ReactNode][] = [
    ["lead", lead],
    [
      "resources.repository",
      record.repositories.length
        ? record.repositories.map((repo) => (
            <Link key={repo.id} className="block text-brand hover:underline" to={`/repositories/${repo.id}/plugin/incidents`}>
              {repo.slug}
            </Link>
          ))
        : "—"
    ],
    ["fields.environment", record.intake?.environment || "—"],
    record.planned
      ? ["fields.window_start", date(record.intake?.window_start)]
      : [live && live.intervals.length > 1 ? "latestStart" : "fields.started_at", date(last?.started_at)],
    record.planned ? ["fields.window_end", date(record.intake?.window_end)] : ["fields.duration", duration],
    ["visibility", live?.readers != null ? t("readers", { count: live.readers }) : "—"]
  ]
  return (
    <dl className="grid grid-cols-2 gap-2 sm:gap-4 md:grid-cols-3 xl:flex xl:justify-between">
      {fields.map(([key, value]) => (
        <div key={key} className="min-w-0">
          <dt className="text-xs text-text-secondary">{t(key)}</dt>
          <dd className="mt-1">{value}</dd>
        </div>
      ))}
    </dl>
  )
}

function Impact({ record }: { record: Detail }) {
  const { t } = useT("incidents")
  const date = useLocalDate()
  return (
    <Card>
      <h2 className="text-lg font-semibold">{t(record.planned ? "objective" : "impact")}</h2>
      <p className="mt-2 max-w-prose whitespace-pre-wrap leading-relaxed">{(record.planned ? record.objective : record.impact) || "—"}</p>
      {!record.planned &&
        record.response?.intervals.map((period, i) => {
          const points = { ...period, detected_at: i === 0 ? record.intake?.detected_at : period.detected_at }
          const keys = (["started_at", "detected_at", "mitigated_at", "impact_ended_at"] as const).filter((key) =>
            Number.isFinite(Date.parse(points[key] ?? ""))
          )
          return (
            <section key={i} className="mt-5 border-t border-border pt-4">
              <h3 className="font-semibold">
                {t("impactWindow")} {record.response!.intervals.length > 1 && i + 1}
              </h3>
              {!keys.length && (
                <p>
                  {date(period.started_at)} – {period.impact_ended_at ? date(period.impact_ended_at) : t("ongoing")}
                </p>
              )}
              <ol className="mt-5 grid grid-cols-2 gap-y-5 sm:flex">
                {keys.map((key) => (
                  <li key={key} className="relative flex-1 border-t-2 border-border pr-2 pt-3 last:border-transparent">
                    <span
                      className={`absolute -top-1.5 left-0 size-3 rounded-full border-[3px] bg-surface ${key === "started_at" ? "border-danger" : key === "detected_at" ? "border-warning" : "border-success"}`}
                    />
                    <time className="font-semibold" dateTime={points[key]}>
                      {date(points[key])}
                    </time>
                    <p className="mt-1 text-text-secondary">{t(key === "mitigated_at" ? "mitigated" : "fields." + key)}</p>
                  </li>
                ))}
              </ol>
            </section>
          )
        })}
    </Card>
  )
}

export function IncidentOverview({
  record,
  composer,
  back,
  children
}: {
  record: Detail
  composer: ReturnType<typeof useTimelineComposer>
  back: string
  children: ReactNode
}) {
  const { t } = useT("incidents")
  const { hash, state } = useLocation()
  const [params, setParams] = useSearchParams()
  const reference = record.display_id
  useActionPublisher(record.action_revision ? { current: { type: "incident", id: reference, revision: record.action_revision } } : {})
  const live = record.response
  const pending = usePending(reference)
  const resolution = pending.data?.decisions?.find((row) => row.action === "resolve" && !row.decision && (row.proposal.verification || row.proposal.risks))
  const [request, setRequest] = useState<number | "all">()
  const current = pending.data?.decisions?.find((row) => row.id === request)
  const [selected, setDocument] = useState("responseTab")
  const work = params.has("work")
  const review = params.has("review")
  const from = params.get("from")
  const ref = params.get("ref")
  const source = (from === "job" || from === "failure") && ref ? { from, ref } : undefined
  const tab = work ? "fields.evidence" : review ? "responseTab" : selected
  function select(key: string, view?: string) {
    setDocument(key)
    const next = new URLSearchParams(params)
    next.delete("graph")
    next.delete("version")
    next.delete("work")
    next.delete("review")
    if (view) next.set(view, "1")
    if (record.merged || work || review) next.set("source", "1")
    if (next.toString() !== params.toString()) setParams(next, { state, preventScrollReset: true })
  }
  const evidence = tab === "fields.evidence"
  const [showImpact, setShowImpact] = useState(false)
  function viewGraph({ id, version }: { id: number; version?: number }) {
    const next = new URLSearchParams(params)
    next.set("work", "1")
    next.set("graph", String(id))
    if (version) next.set("version", String(version))
    else next.delete("version")
    setParams(next, { state, preventScrollReset: true })
  }
  const status = live?.state ?? record.state
  return (
    <article className="min-w-0 bg-page text-sm text-text-primary [overflow-wrap:anywhere]">
      <header className="border-b border-border bg-surface">
        <div className="flex flex-wrap items-center gap-x-3 gap-y-2 border-b border-border px-4 py-2 sm:py-4 lg:px-6">
          <Link className="text-brand hover:underline" to={back}>
            {t("title")}
          </Link>
          <span aria-hidden="true">›</span>
          <CopyableSlug slug={reference} />
          <a
            href="#timeline"
            className="ml-auto text-brand lg:hidden"
            onClick={(event) => {
              event.preventDefault()
              const panel = window.document.getElementById("timeline")
              panel?.focus({ preventScroll: true })
              panel?.scrollIntoView?.({ block: "start" })
            }}
          >
            {t("activity")}
          </a>
          <div className="ml-auto flex items-center gap-4">
            <Subscription reference={reference} />
            <button className="text-text-secondary hover:text-brand" onClick={() => setRequest("all")}>
              {t("decisions")}
            </button>
          </div>
        </div>
        <div className="space-y-2 px-4 py-3 sm:space-y-4 sm:py-5 lg:px-6">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <div className="flex flex-wrap items-center gap-2 text-xs">
              {status && (
                <span
                  className={`rounded-full px-2 py-1 font-medium ${status === "active" ? "bg-danger-surface text-danger" : status === "scheduled" ? "bg-info-surface text-info" : "bg-success-surface text-success"}`}
                >
                  ● {t(status)}
                </span>
              )}
              <span className="rounded-full bg-surface-inset px-3 py-1">
                {record.level} · {t(record.level)}
              </span>
              {live?.peak_level && <span className="text-text-secondary">{t("peak", { level: live.peak_level })}</span>}
            </div>
            {live && <ResponsePanel record={record} live={live} onMergeRequested={setRequest} />}
          </div>
          <h1 className="text-xl font-bold tracking-tight sm:text-2xl">{record.title}</h1>
          <Metadata record={record} />
        </div>
      </header>
      <div className="grid items-start lg:grid-cols-[minmax(0,1fr)_clamp(20rem,24vw,28rem)]">
        <div className="min-w-0 space-y-2 p-3 sm:space-y-3 lg:px-6 lg:py-4">
          {children}
          {evidence && hash !== "#incident-decisions" ? (
            <div
              className={`flex flex-wrap items-center gap-2 text-xs ${resolution ? "rounded-lg border border-warning-border bg-warning-surface px-3 py-2" : ""}`}
            >
              {resolution && <strong className="mr-auto min-w-24 flex-1 text-sm text-warning-text">{t("resolutionPending")}</strong>}
              <button type="button" className="text-brand" aria-expanded={showImpact} onClick={() => setShowImpact(!showImpact)}>
                {t(showImpact ? "graph.hideImpact" : "graph.showImpact")}
              </button>
              {resolution && (
                <Button variant="secondary" size="sm" onClick={() => setRequest(resolution.id)}>
                  {t("reviewRequest")}
                </Button>
              )}
              {!resolution && !!pending.data?.decisions?.length && (
                <button type="button" className="text-brand" onClick={() => setRequest("all")}>
                  {t("pending")}
                </button>
              )}
            </div>
          ) : hash === "#incident-decisions" ? (
            <Decisions reference={reference} />
          ) : (
            <PendingRequests page={pending} open={setRequest} />
          )}
          {(!evidence || showImpact) && <Impact record={record} />}
          {tab === "responseTab" && !review && (
            <Graphs repositories={record.repositories} pinned key={reference} reference={reference} merged={record.merged} navigate={viewGraph} />
          )}
          <div id="incident-documents" className={evidence ? "scroll-mt-20" : "scroll-mt-20 rounded border border-border bg-surface p-4"}>
            <DetailTabs names={["responseTab", "intake", "fields.evidence", "teamTab"]} active={tab} select={(key) => select(key)} label={record.title}>
              <div className="space-y-4 pt-3 leading-relaxed">
                {tab === "responseTab" &&
                  (review ? (
                    <section ref={hash === "#timeline" ? scrollToAnchor : undefined} className="scroll-mt-24">
                      <div className="mb-3 flex flex-wrap items-center justify-between">
                        <h2 className="font-semibold">{t("fields.review")}</h2>
                        <button className="text-brand" onClick={() => select("responseTab")}>
                          ← {t("responseTab")}
                        </button>
                      </div>
                      <Review reference={reference} reveal={setRequest} />
                    </section>
                  ) : (
                    <>
                      {resolution && (
                        <div className="space-y-3 border-b border-border pb-4">
                          <button className="float-right rounded border border-border px-2 text-xs text-brand" onClick={() => setRequest(resolution.id)}>
                            {t("resolutionRequest")}
                          </button>
                          {["verification", "risks"].map(
                            (key) =>
                              resolution.proposal[key] && (
                                <div key={key}>
                                  <h3 className="font-semibold">{t("fields." + key)}</h3>
                                  <p className="mt-1 whitespace-pre-wrap">{resolution.proposal[key]}</p>
                                </div>
                              )
                          )}
                        </div>
                      )}
                      {live && <ResponseSummary live={live} />}
                      <Button variant="secondary" onClick={() => select("responseTab", "review")}>
                        {t("fields.review")}
                      </Button>
                    </>
                  ))}
                {tab === "intake" && (
                  <>
                    <dl className="space-y-4">
                      {Object.entries(record.intake ?? {}).map(([key, value]) => (
                        <div key={key}>
                          <dt className="font-semibold">{t(key === "impact_ended_at" ? "reportedEnd" : "fields." + key)}</dt>
                          <dd className="whitespace-pre-wrap">{key === "template" ? t(value) : value}</dd>
                        </div>
                      ))}
                    </dl>
                    {!record.planned && !record.intake?.cause && <p>{t("unknownCause")}</p>}
                  </>
                )}
                {tab === "fields.evidence" && (
                  <div ref={work && hash === "#timeline" ? scrollToAnchor : undefined} className="scroll-mt-24 space-y-3">
                    <Graphs
                      repositories={record.repositories}
                      key={reference}
                      reference={reference}
                      merged={record.merged}
                      target={
                        params.has("graph")
                          ? { id: Number(params.get("graph")), version: params.has("version") ? Number(params.get("version")) : undefined }
                          : undefined
                      }
                      navigate={viewGraph}
                    />
                    <h2 className="font-semibold">{t("work")}</h2>
                    {record.intake?.source_links && <p className="whitespace-pre-wrap">{record.intake.source_links}</p>}
                    <Work revision={record.action_revision} key={reference + from + ref} reference={reference} planned={record.planned} source={source} />
                  </div>
                )}
                {tab === "teamTab" && (
                  <>
                    <GroupChat reference={reference} />
                    <Participants reference={reference} repositories={record.repositories} />
                  </>
                )}
              </div>
            </DetailTabs>
          </div>
        </div>
        <Timeline
          showReport={() => {
            select("intake")
            window.document.getElementById("incident-documents")?.scrollIntoView?.({ block: "start" })
          }}
          revealReview={setRequest}
          merged={record.merged}
          reference={reference}
          composer={composer}
        />
      </div>
      <Modal
        open={!!request}
        label={t("decisions")}
        onClose={() => setRequest(undefined)}
        className="max-h-[90dvh] w-full max-w-xl overflow-y-auto rounded bg-surface p-4 [overflow-wrap:anywhere]"
      >
        {request === "all" ? <Decisions reference={reference} /> : current ? <DecisionCard row={current} /> : request && <ProposalCard id={request} />}
        <Button className="mt-3" variant="secondary" onClick={() => setRequest(undefined)}>
          {t("close")}
        </Button>
      </Modal>
    </article>
  )
}
