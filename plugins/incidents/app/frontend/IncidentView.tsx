import { Dashboard, type Report } from "./Dashboard"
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
import type { FilterSchemaField } from "@app/components/FilterBar"
import type { AdminSmartFolderPayload } from "@app/api/adminSmartFolders"
import { sidebarFolderQueryKey } from "@app/api/smartFolders"
import { AdminSmartFolderNav } from "@app/components/AdminSmartFolderNav"
import { SmartFolderFilterBar } from "@app/components/SmartFolderFilterBar"
import { linkFromSearch } from "@app/components/filterBar/helpers"
import { routePrefix } from "@app/lib/routing"
import { useMediaQuery } from "@app/routes/dashboard/components"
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

type ListRecord = Summary & {
  repository_slugs: string[]
  lead_user_id: number | null
  lead_coworker_id: number | null
  last_activity_at: string
}

type Update = { entry_id?: number; display_id: string; title: string; action: string; outcome: string | null; created_at: string }
type Page = AdminSmartFolderPayload & {
  updates?: Update[]
  incidents: ListRecord[]
  next_before?: number | null
  next_offset?: number | null
  filter: Record<string, unknown>
  filter_schema: FilterSchemaField[]
}

function useIncidentData<T extends object>(path: string, listPath?: string) {
  const { search } = useLocation()
  // Share the global list response with the sidebar, including polling and folder mutations.
  const sidebar = listPath === "incidents"
  return useQuery({
    queryKey: sidebar ? sidebarFolderQueryKey("incidents.index", search) : ["incidents", path],
    queryFn: ({ signal }) => getJson<T>(`/api/v1/app/${path}`, { signal }),
    // Keep FilterBar mounted across edits within the same incident list.
    placeholderData: (previous, query) => {
      const prior = query?.queryKey[2] === "incidents.index" ? "incidents" : query?.queryKey[1]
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

function ResultRow({ record }: { record: ListRecord }) {
  const { t, i18n } = useT("incidents")
  const { pathname, search } = useLocation()
  const lead = record.lead_coworker_id
    ? t("coworker", { user: record.lead_coworker_id })
    : record.lead_user_id
      ? t("human", { user: record.lead_user_id })
      : t("report.unassigned")
  return (
    <li className="grid items-center gap-x-4 gap-y-1 py-3 first:pt-0 last:pb-0 lg:grid-cols-[2fr_1fr_1fr]">
      <div>
        <div className="flex flex-wrap items-center gap-2 text-xs">
          <span className="rounded bg-surface-muted px-1.5 py-0.5 font-semibold" title={t(record.level)}>
            {record.level}
          </span>
          <CopyableSlug slug={record.display_id} />
          {record.state && <span className="text-text-secondary">{t(record.state)}</span>}
        </div>
        <Link className="mt-1 block font-medium text-brand hover:underline" state={{ incidentList: pathname + search }} to={record.web_path}>
          {record.title}
        </Link>
        {(record.reason || record.signed) && (
          <p className="text-xs text-text-secondary">
            {[record.reason && t("related." + record.reason), record.signed && t("related.signed_lesson")].filter(Boolean).join(" · ")}
          </p>
        )}
        {record.snippet && <p className="text-text-secondary">{record.snippet}</p>}
      </div>
      <p>
        <span className="sr-only">{t("repositories")} </span>
        {record.repository_slugs?.join(", ")}
      </p>
      <div className="flex flex-wrap gap-x-3 gap-y-1 text-xs text-text-secondary lg:flex-col">
        <span>
          {t("lead")} · {lead}
        </span>
        {record.last_activity_at && (
          <time dateTime={record.last_activity_at}>
            {t("lastActivity")} · {new Date(record.last_activity_at).toLocaleString(i18n.language, { dateStyle: "medium", timeStyle: "short" })}
          </time>
        )}
      </div>
    </li>
  )
}

function RecentUpdates() {
  const { t } = useT("incidents")
  const { data, isError } = useIncidentData<Page>("incidents")
  if (isError) return <p role="alert">{t("unavailable")}</p>
  if (!data) return <Skeleton className="h-16" />
  return (
    <>
      <h1 className="text-xl font-semibold">{t("updates")}</h1>
      {data.updates?.length ? (
        <Card>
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
      ) : (
        <p>{t("noUpdates")}</p>
      )}
    </>
  )
}

export function IncidentList({ repositoryId }: { repositoryId?: string }) {
  const { t } = useT("incidents")
  const { pathname, hash } = useLocation()
  const [params] = useSearchParams()
  const view = hash === "#incident-decisions" ? "requests" : params.get("view")
  if (!repositoryId && (view === "requests" || view === "updates") && !params.has("from") && !params.has("report")) {
    const back = new URLSearchParams(params)
    back.delete("view")
    return (
      <section className="mx-auto max-w-3xl space-y-4 p-4 [overflow-wrap:anywhere]">
        <Link className="text-sm text-brand hover:underline" to={{ pathname, search: back.toString() }}>
          {t("title")}
        </Link>
        {view === "requests" ? <Decisions /> : <RecentUpdates />}
      </section>
    )
  }
  return <Results repositoryId={repositoryId} />
}

function Results({ repositoryId }: { repositoryId?: string }) {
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
  const desktop = useMediaQuery("(min-width: 1024px)", true)
  const before = params.get("before")
  const overdue = !repositoryId && params.get("overdue") === "1"
  const path = repositoryId ? `repositories/${encodeURIComponent(repositoryId)}/incidents` : "incidents"
  const report = params.get("report") === "1"
  const page = new URLSearchParams()
  for (const key of ["smart_folder_id", "q"]) if (params.has(key)) page.set(key, params.get(key)!)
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
  const folders = data.smart_folders ?? []
  const active = folders.find((folder) => folder.id === data.active_smart_folder_id)
  const folderNav = (
    <AdminSmartFolderNav
      activeFolderId={data.active_smart_folder_id}
      allowSaveWithoutActiveFolder
      ariaLabel={t("folders")}
      currentFilter={data.filter}
      folders={folders}
      heading={t("folders")}
      prefix={routePrefix(pathname)}
      queryKey={repositoryId ? ["incidents"] : ["sidebar", "smart_folders", "incidents.index"]}
      rewriteRedirectTo={repositoryId ? (url) => pathname.replace(/^\/app-shell/, "") + new URL(url, window.location.origin).search : undefined}
      savedHeading={data.saved_folder_heading}
      subjectType="incident"
    />
  )
  const reportParams = new URLSearchParams({ report: "1" })
  if (params.size) reportParams.set("list", params.toString())
  function linkWith(base: URLSearchParams, key: string, value: string | number) {
    const next = new URLSearchParams(base)
    next.set(key, String(value))
    return "?" + next
  }
  return (
    <section className="mx-auto min-w-0 max-w-6xl space-y-3 p-4">
      <div className="flex flex-wrap items-center gap-x-4 gap-y-2">
        <h1 className="mr-auto text-xl font-semibold">{t("title")}</h1>
        {!filing && !source && (
          <>
            <details className="text-sm text-brand">
              <summary className="cursor-pointer font-medium hover:underline">{t("views")}</summary>
              <nav aria-label={t("views")} className="flex flex-wrap gap-x-4 gap-y-2 py-2">
                {!repositoryId && (
                  <>
                    <Link className="hover:underline" to={linkWith(params, "view", "requests")}>
                      {t("inbox")}
                    </Link>
                    <Link className="hover:underline" to={linkWith(params, "view", "updates")}>
                      {t("updates")}
                    </Link>
                  </>
                )}
                <Link className="hover:underline" to={"?" + reportParams}>
                  {t("report.title")}
                </Link>
              </nav>
            </details>
            <Button onClick={() => setFiling(true)}>{t("file")}</Button>
          </>
        )}
      </div>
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
              if (source) {
                const back = new URLSearchParams(params)
                for (const key of ["from", "ref", "relation", "link"]) back.delete(key)
                setParams(back)
              }
            }}
          />
        )
      )}
      {!desktop && folders.length > 0 && (
        <details key={active?.id} className="group rounded border border-border bg-surface">
          <summary className="flex cursor-pointer items-center justify-between gap-3 px-4 py-3 text-sm font-medium">
            <span className="min-w-0 truncate">{active?.name ?? t("allIncidents")}</span>
            <span aria-hidden="true" className="group-open:rotate-180">
              ⌄
            </span>
          </summary>
          <div className="border-t border-border p-4">{folderNav}</div>
        </details>
      )}
      <div className={repositoryId && desktop ? "grid grid-cols-[16rem_minmax(0,1fr)] gap-4" : ""}>
        {repositoryId && desktop && folderNav}
        <div className="min-w-0 space-y-3">
          <SmartFolderFilterBar
            pathname={pathname}
            search={filters.toString()}
            filter={data.filter}
            filterSchema={data.filter_schema ?? []}
            smartFolders={folders}
            activeSmartFolderId={data.active_smart_folder_id}
            buildLink={linkFromSearch}
          />
          {data.incidents.length === 0 ? (
            <p>{t("empty")}</p>
          ) : (
            <Card>
              <ul className="divide-y divide-border text-sm [overflow-wrap:anywhere]">
                {data.incidents.map((record) => (
                  <ResultRow key={record.display_id} record={record} />
                ))}
              </ul>
            </Card>
          )}
          <div className="flex gap-4 text-brand">
            {params.has("offset") && <Link to={`?${filters}`}>{t("firstResults")}</Link>}
            {data.next_offset && <Link to={linkWith(filters, "offset", data.next_offset)}>{t("moreResults")}</Link>}
            {before && <Link to={`?${filters}`}>{t("latest")}</Link>}
            {data.next_before && <Link to={linkWith(filters, "before", data.next_before)}>{t("older")}</Link>}
          </div>
        </div>
      </div>
    </section>
  )
}

export function IncidentDetail({ reference }: { reference: string }) {
  const { t } = useT("incidents")
  const { state } = useLocation()
  const composer = useTimelineComposer()
  const [decisionRequest, setDecisionRequest] = useState<number>()
  const [params] = useSearchParams()
  const source = ["source", "entry", "media", "work", "review", "digest", "cursor"].some((key) => params.has(key))
  const { data, isFetching, isError } = useIncidentData<{ incident: Detail } | { redirect_to: string }>(
    `incidents/${encodeURIComponent(reference)}${source ? "?source=1" : ""}`
  )
  if (isFetching && !data) return <Skeleton className="h-16" />
  if (isError || !data) return <p>{t("unavailable")}</p>
  if ("redirect_to" in data) return <Navigate replace state={state} to={data.redirect_to} />
  const record = data.incident
  return (
    <article className="mx-auto max-w-3xl space-y-4 break-words p-4">
      <Link className="text-sm text-brand hover:underline" to={state?.incidentList ?? "/incidents"}>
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
