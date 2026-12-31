import { Dashboard, type Report } from "./Dashboard"
import { NotificationOptions } from "./NotificationOptions"
import { LinkSource } from "./Work"
import { GroupChat } from "./GroupChat"
import { Timeline, useTimelineComposer } from "./Timeline"
import { ResponsePanel, type LiveResponse } from "./ResponsePanel"
import { Participants } from "./Participants"
import { useState } from "react"
import { Filing } from "./Filing"
import { Button } from "@app/components/Button"
import { Decisions } from "./Decisions"
import { useQuery } from "@tanstack/react-query"
import { FilterBar, type FilterSchemaField } from "@app/components/FilterBar"
import { Link, Navigate, useLocation, useSearchParams } from "react-router-dom"
import { getJson } from "@app/api/client"
import { Card, Skeleton } from "@app/components/Card"
import { CopyableSlug } from "@app/components/CopyableSlug"
import { useT } from "@app/hooks/useT"

type Summary = {
  display_id: string
  level: "L1" | "L2" | "L3" | "L4"
  title: string
  snippet?: string
  state?: string
  reason?: string
  signed?: boolean
  overdue?: number
  web_path: string
}

type Detail = Summary & {
  merged?: boolean
  canonical?: Summary
  sources?: Summary[]
  matches?: Summary[]
  response?: LiveResponse
  intake?: Record<string, string>
  lead_user_id?: number
  planned: boolean
  objective: string | null
  impact: string | null
  repositories: { id: number; slug: string }[]
}

type Update = { entry_id?: number; display_id: string; title: string; action: string; outcome: string | null; created_at: string }
type Page = {
  updates?: Update[]
  incidents: Summary[]
  next_before?: number | null
  next_offset?: number | null
  filter: Record<string, unknown>
  filter_schema: FilterSchemaField[]
}

function useIncidentData<T extends object>(path: string, listPath?: string) {
  return useQuery({
    queryKey: ["incidents", path],
    queryFn: ({ signal }) => getJson<T>(`/api/v1/app/${path}`, { signal }),
    // Keep FilterBar mounted across edits within the same incident list.
    placeholderData: (previous, query) => {
      const prior = query?.queryKey[1]
      if (listPath && typeof prior === "string" && prior.split("?")[0] === listPath && previous && "filter_schema" in previous) {
        return previous
      }
      return undefined
    },
    retry: false,
    gcTime: 0,
    refetchInterval: 30000,
    refetchOnMount: "always"
  })
}

function Heading({ record }: { record: Summary }) {
  const { t } = useT("incidents")
  return (
    <div className="flex flex-wrap items-center gap-x-3 gap-y-1 text-sm">
      <CopyableSlug slug={record.display_id} />
      <span>
        {record.level} · {t(record.level)}
      </span>
    </div>
  )
}

function Entry({ record }: { record: Summary }) {
  const { t } = useT("incidents")
  return (
    <>
      <Heading record={record} />
      <Link className="mt-1 block break-words font-medium text-brand hover:underline" to={record.web_path}>
        {record.title}
      </Link>
      {record.state && (
        <p className="mt-1 text-xs text-text-secondary">
          {[t(record.state), record.reason && t("related." + record.reason), record.signed && t("related.signed_lesson")].filter(Boolean).join(" · ")}
        </p>
      )}
      {record.snippet && <p className="mt-1 break-words text-sm text-text-secondary">{record.snippet}</p>}
    </>
  )
}

export function IncidentList({ repositoryId }: { repositoryId?: string }) {
  const { t } = useT("incidents")
  const [params, setParams] = useSearchParams()
  const from = params.get("from")
  const ref = params.get("ref")
  const source =
    !repositoryId && from && ["job", "failure", "incident"].includes(from) && ref && /^[1-9]\d*$/.test(ref)
      ? { from, ref, relation: params.get("relation") ?? undefined }
      : undefined
  const [filing, setFiling] = useState(false)
  const { pathname } = useLocation()
  const filters = new URLSearchParams(params)
  filters.delete("before")
  filters.delete("offset")
  const query = params.get("q")
  const before = params.get("before")
  const overdue = !repositoryId && params.get("overdue") === "1"
  const path = repositoryId ? `repositories/${encodeURIComponent(repositoryId)}/incidents` : "incidents"
  const report = params.get("report") === "1"
  const page = new URLSearchParams()
  if (query) page.set("q", query)
  if (params.has("offset")) page.set("offset", params.get("offset")!)
  if (before) page.set("before", before)
  const { data, isFetching, isError } = useIncidentData<Page | Report>(
    report ? `${path}?${params}` : overdue ? "incidents?overdue=1" : page.size ? `${path}?${page}` : path,
    report || overdue ? undefined : path
  )
  if (isFetching && !data) return <Skeleton className="h-16" />
  if (isError || !data) return <p>{t("unavailable")}</p>
  if ("counts" in data) return <Dashboard data={data} />
  if (overdue) {
    return (
      <section className="mx-auto max-w-3xl space-y-4 p-4">
        <Link className="text-brand hover:underline" to="/incidents">
          {t("title")}
        </Link>
        <h1 className="text-xl font-semibold">{t("alerts.digest")}</h1>
        {data.incidents.length === 0 && <p>{t("alerts.clear")}</p>}
        {data.incidents.map((record) => (
          <Card key={record.display_id}>
            <Entry record={record} />
            <p className="text-sm">
              {t("prevention.overdue")} · {record.overdue}
            </p>
          </Card>
        ))}
      </section>
    )
  }
  return (
    <section className="mx-auto max-w-3xl space-y-4 p-4">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <h1 className="text-xl font-semibold">{t("title")}</h1>
        {!filing && !source && <Button onClick={() => setFiling(true)}>{t("file")}</Button>}
      </div>
      <Link to="?report=1" className="block font-medium text-brand hover:underline">
        {t("report.title")}
      </Link>
      {!repositoryId && <NotificationOptions />}
      {source && params.has("link") ? (
        <LinkSource source={source} />
      ) : (
        (filing || source) && (
          <Filing
            key={params.toString()}
            origin={source}
            repositoryId={repositoryId ?? params.get("repo") ?? undefined}
            close={() => {
              setFiling(false)
              if (source) setParams({})
            }}
          />
        )
      )}
      {!!data.updates?.length && (
        <Card>
          <h2 className="font-semibold">{t("updates")}</h2>
          <ul className="divide-y divide-border">
            {data.updates.map((update, index) => (
              <li key={index} className="break-words py-2 text-sm">
                <Link
                  className="text-brand hover:underline"
                  to={`/incidents/${update.display_id}${update.entry_id ? "?entry=" + update.entry_id + "#timeline" : ""}`}
                >
                  {update.display_id} · {update.title}
                </Link>
                <p>
                  {update.outcome ? `${t(update.action)} · ${t(update.outcome)}` : t(update.entry_id ? "mention" : "leadChanged")} ·{" "}
                  <time dateTime={update.created_at}>{new Date(update.created_at).toLocaleString()}</time>
                </p>
              </li>
            ))}
          </ul>
        </Card>
      )}
      {!repositoryId && !before && !query && <Decisions />}
      <p className="text-sm text-text-secondary">{t("searchHint")}</p>
      <FilterBar pathname={pathname} search={filters.toString()} filter={data.filter} filterSchema={data.filter_schema ?? []} />
      {data.incidents.length === 0 ? (
        <p>{t("empty")}</p>
      ) : (
        <Card>
          <ul className="divide-y divide-border">
            {data.incidents.map((record) => (
              <li className="py-3 first:pt-0 last:pb-0" key={record.display_id}>
                <Entry record={record} />
              </li>
            ))}
          </ul>
        </Card>
      )}
      <div className="flex gap-4 text-brand">
        {params.has("offset") && <Link to={`?${filters}`}>{t("firstResults")}</Link>}
        {data.next_offset && <Link to={`?${filters}&offset=${data.next_offset}`}>{t("moreResults")}</Link>}
        {before && <Link to="?">{t("latest")}</Link>}
        {data.next_before && <Link to={`?before=${data.next_before}`}>{t("older")}</Link>}
      </div>
    </section>
  )
}

export function IncidentDetail({ reference }: { reference: string }) {
  const { t } = useT("incidents")
  const composer = useTimelineComposer()
  const [decisionRequest, setDecisionRequest] = useState<number>()
  const [params] = useSearchParams()
  const source = ["source", "entry", "media", "work", "review", "digest", "cursor"].some((key) => params.has(key))
  const { data, isFetching, isError } = useIncidentData<{ incident: Detail } | { redirect_to: string }>(
    `incidents/${encodeURIComponent(reference)}${source ? "?source=1" : ""}`
  )
  if (isFetching && !data) return <Skeleton className="h-16" />
  if (isError || !data) return <p>{t("unavailable")}</p>
  if ("redirect_to" in data) return <Navigate replace to={data.redirect_to} />
  const record = data.incident
  return (
    <article className="mx-auto max-w-3xl space-y-4 break-words p-4">
      <Link className="text-sm text-brand hover:underline" to="/incidents">
        {t("title")}
      </Link>
      {record.merged && (
        <Card>
          <p>{t("mergedSource")}</p>
          {record.canonical && <Entry record={record.canonical} />}
        </Card>
      )}
      <Heading record={record} />
      <h1 className="text-2xl font-semibold">{record.title}</h1>
      <Card>
        <h2 className="font-semibold">{record.planned ? t("objective") : t("impact")}</h2>
        <p className="mt-2 whitespace-pre-wrap">{record.planned ? record.objective : record.impact}</p>
      </Card>
      <h2 className="font-semibold">{t("repositories")}</h2>
      <ul>
        {record.repositories.map((repo) => (
          <li key={repo.id}>
            <Link className="text-brand hover:underline" to={`/repositories/${repo.id}/plugin/incidents`}>
              {repo.slug}
            </Link>
          </li>
        ))}
      </ul>
      {!!record.sources?.length && (
        <Card>
          <h2 className="font-semibold">{t("mergedSources")}</h2>
          {record.sources.map((row) => (
            <Link key={row.display_id} className="block break-words text-brand hover:underline" to={row.web_path + "?source=1"}>
              {row.display_id} · {row.title}
            </Link>
          ))}
        </Card>
      )}
      {record.response && <ResponsePanel record={record} live={record.response} onMergeRequested={setDecisionRequest} />}
      <details>
        <summary className="cursor-pointer font-semibold">{t("intake")}</summary>
        <dl className="grid gap-3 sm:grid-cols-2">
          {Object.entries(record.intake ?? {}).map(([key, value]) => (
            <div key={key} className="min-w-0">
              <dt className="text-sm text-text-secondary">{t("fields." + key)}</dt>
              <dd className="whitespace-pre-wrap">{key === "template" ? t(value) : value}</dd>
            </div>
          ))}
        </dl>
        {!record.planned && !record.intake?.cause && <p>{t("unknownCause")}</p>}
      </details>
      <GroupChat key={record.display_id} reference={record.display_id} />
      <Timeline revealReview={setDecisionRequest} planned={record.planned} merged={record.merged} reference={record.display_id} composer={composer} />
      <Decisions reference={record.display_id} revealId={decisionRequest} />
      <Participants reference={record.display_id} repositories={record.repositories} />
    </article>
  )
}

export function IncidentPreviewCard({ id, compact }: { id: number; compact?: boolean }) {
  const { t } = useT("incidents")
  const { data, isFetching, isError } = useIncidentData<{ incident: Summary }>(`incidents/${id}/preview`)
  return (
    <Card variant="preview" compact={compact}>
      {isFetching ? <Skeleton className="h-10" /> : isError || !data ? t("unavailable") : <Entry record={data.incident} />}
    </Card>
  )
}
