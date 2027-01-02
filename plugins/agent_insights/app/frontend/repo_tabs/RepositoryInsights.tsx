import { useActionPublisher } from "@app/pluginSdk"
import { keepPreviousData, useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useEffect, useState, type MouseEvent } from "react"
import { Link, useParams, useLocation } from "react-router-dom"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { useT } from "@app/hooks/useT"
import { useConfirm } from "@app/hooks/useConfirm"
import { RepositoryPageShell } from "@app/components/RepositoryPageShell"
import { RelativeTimestamp } from "@app/components/RelativeTimestamp"
import { Modal } from "@app/components/Modal"
import {
  acceptInsightSuggestion,
  acceptRemoveMemoryInsight,
  dismissInsightSuggestion,
  discussInsightSuggestion,
  undismissInsightSuggestion,
  fetchInsightSuggestions,
  fetchInsightSuggestion,
  saveInsightMemory,
  type InsightSuggestion,
  type InsightSuggestionsPayload,
  type PaginationMeta
} from "../api/insights"
import { errorMessage } from "@app/lib/errorMessage"
import { Button } from "@app/components/Button"
import { AdminFiltersLayout } from "@app/components/AdminFiltersLayout"
import { AdminSmartFolderNav } from "@app/components/AdminSmartFolderNav"
import { FilterBar } from "@app/components/FilterBar"
import { Notice, PageHeading, Section, SectionHeading, surfaceClasses, Text } from "@app/components/ui"
import { TonePill } from "@app/components/StatusPill"
import { InsightSlug } from "../components/InsightSlug"

export function RepositoryInsightsRoute() {
  const { t } = useT("agent_insights")
  const params = useParams()
  const location = useLocation()
  const repositoryId = params.repositoryId || ""
  const prefix = routePrefix(location.pathname)
  const page = currentPage(location.search)

  const query = useQuery({
    queryKey: ["repositories", repositoryId, "insight_suggestions", location.search],
    queryFn: () => fetchInsightSuggestions(repositoryId, location.search, page, 20),
    enabled: repositoryId.length > 0,
    placeholderData: keepPreviousData
  })
  const payload = query.data
  useActionPublisher(
    payload && !query.isPlaceholderData ? { current: { type: "insight_repository", id: String(payload.repository.id), revision: payload.repository.slug } } : {}
  )

  return (
    <RepositoryPageShell
      activeTab="agent_insights.repository"
      ariaLabel={t("aria_insights")}
      heading={
        payload ? (
          <PageHeading mono>
            <Link className="hover:underline" to={withRoutePrefix(payload.repository.repository_path, prefix)}>
              {payload.repository.slug}
            </Link>
          </PageHeading>
        ) : null
      }
      prefix={prefix}
    >
      {query.isPending ? <Notice>{t("loading")}</Notice> : null}
      {query.isError ? <Notice tone="danger">{errorMessage(query.error, t("load_error"))}</Notice> : null}
      {payload ? (
        <InsightSuggestionsList
          repositoryId={repositoryId}
          suggestions={payload.suggestions}
          meta={payload.meta}
          page={page}
          payload={payload}
          locationSearch={location.search}
          locationHash={location.hash}
          pathname={location.pathname}
          prefix={prefix}
        />
      ) : null}
    </RepositoryPageShell>
  )
}

function InsightSuggestionsList({
  repositoryId,
  suggestions,
  meta,
  page,
  payload,
  locationSearch,
  locationHash,
  pathname,
  prefix
}: {
  repositoryId: string
  suggestions: InsightSuggestion[]
  meta: PaginationMeta
  page: number
  payload: InsightSuggestionsPayload
  locationSearch: string
  locationHash: string
  pathname: string
  prefix: string
}) {
  const { t } = useT("agent_insights")
  const firstItem = meta.total === 0 ? 0 : (page - 1) * meta.per_page + 1
  const lastItem = Math.min(page * meta.per_page, meta.total)
  const smartFolders = payload.smart_folders.map((folder) =>
    folder.i18n_key
      ? { ...folder, name: t(`smart_folder_${folder.i18n_key}`, { defaultValue: folder.name }), path: repositoryInsightFolderPath(repositoryId, folder.path) }
      : { ...folder, path: repositoryInsightFolderPath(repositoryId, folder.path) }
  )

  useEffect(() => {
    if (!locationHash) return

    const targetSlug = decodeURIComponent(locationHash.slice(1))
    if (!suggestions.some((suggestion) => suggestion.slug === targetSlug)) return

    const frame = window.requestAnimationFrame(() => {
      const target = document.getElementById(targetSlug)
      if (!(target instanceof HTMLElement)) return

      target.focus({ preventScroll: true })
      if (typeof target.scrollIntoView === "function") {
        target.scrollIntoView({ block: "center" })
      }
    })

    return () => window.cancelAnimationFrame(frame)
  }, [locationHash, suggestions])

  return (
    <AdminFiltersLayout
      filterBar={
        <FilterBar
          filter={payload.filter}
          filterSchema={payload.filter_schema}
          legacyFilterKeys={["state"]}
          pathname={pathname}
          search={locationSearch}
          suggestionSearch={{ surface: "repository_insights", subject: "agent_insight" }}
        />
      }
      mobileSummaryLabel={smartFolders.find((folder) => folder.id === payload.active_smart_folder_id)?.name ?? t("smart_folder_agent_insights_all")}
      smartFolders={
        <AdminSmartFolderNav
          activeFolderId={payload.active_smart_folder_id}
          allLabel={t("smart_folder_agent_insights_all")}
          allPath={`/repositories/${repositoryId}/plugin/insights?smart_folder_id=`}
          allowSaveWithoutActiveFolder
          ariaLabel={t("smart_folders_aria")}
          currentFilter={payload.filter}
          folders={smartFolders}
          heading={t("smart_folders_heading")}
          prefix={prefix}
          queryKey={["repositories", repositoryId, "insight_suggestions"]}
          rewriteRedirectTo={(path) => repositoryInsightFolderPath(repositoryId, path)}
          subjectType="agent_insight"
        />
      }
    >
      <div className="flex items-center justify-between gap-4">
        <SectionHeading>{t("suggestions_heading")}</SectionHeading>
        <span className="text-sm text-gray-500 dark:text-gray-400">{t("insight_count", { count: meta.total })}</span>
      </div>

      {suggestions.length === 0 ? (
        <Notice className="p-8 text-center">{t("empty")}</Notice>
      ) : (
        <div className="space-y-3">
          {suggestions.map((suggestion) => (
            <SuggestionCard canWrite={payload.repository.can_write} key={suggestion.id} repositoryId={repositoryId} suggestion={suggestion} />
          ))}
        </div>
      )}

      {meta.total_pages > 1 && (
        <div className="flex items-center justify-between text-sm text-gray-600 dark:text-gray-400">
          <span>{t("pagination_showing", { first: firstItem, last: lastItem, total: meta.total })}</span>
          <div className="flex gap-2">
            {page > 1 ? (
              <Link
                className="rounded border border-gray-300 px-3 py-1 hover:bg-gray-50 dark:border-gray-600 dark:hover:bg-gray-800"
                to={pageLink(pathname, locationSearch, page - 1, prefix)}
              >
                {t("pagination_previous")}
              </Link>
            ) : (
              <span className="rounded border border-gray-200 px-3 py-1 text-gray-300 dark:border-gray-700 dark:text-gray-600">{t("pagination_previous")}</span>
            )}
            {page < meta.total_pages ? (
              <Link
                className="rounded border border-gray-300 px-3 py-1 hover:bg-gray-50 dark:border-gray-600 dark:hover:bg-gray-800"
                to={pageLink(pathname, locationSearch, page + 1, prefix)}
              >
                {t("pagination_next")}
              </Link>
            ) : (
              <span className="rounded border border-gray-200 px-3 py-1 text-gray-300 dark:border-gray-700 dark:text-gray-600">{t("pagination_next")}</span>
            )}
          </div>
        </div>
      )}
    </AdminFiltersLayout>
  )
}

// Shared by the suggested-prompt and memory-suggestion blocks below: both render
// unbounded agent-authored text that must wrap instead of stretching the page,
// with horizontal scroll on the box itself as a fallback for unbreakable runs.
const WRAPPING_PRE_CLASSES =
  "mt-1 overflow-x-auto whitespace-pre-wrap break-words rounded bg-gray-50 p-3 text-xs text-gray-700 dark:bg-gray-800 dark:text-gray-300"

function SuggestionCard({ canWrite, repositoryId, suggestion }: { canWrite: boolean; repositoryId: string; suggestion: InsightSuggestion }) {
  const { t } = useT("agent_insights")
  const queryClient = useQueryClient()
  const { confirm, dialog: confirmDialog } = useConfirm()
  const location = useLocation()
  const [expanded, setExpanded] = useState(location.hash === "#" + suggestion.slug)
  useActionPublisher(
    expanded && location.hash === "#" + suggestion.slug && suggestion.action_revision
      ? { focus: { type: "insight", id: String(suggestion.id), revision: suggestion.action_revision } }
      : {}
  )
  const [showEvidence, setShowEvidence] = useState(false)
  const [showAcceptForm, setShowAcceptForm] = useState(false)
  const [acceptSuggestion, setAcceptSuggestion] = useState<InsightSuggestion | null>(null)
  const [notice, setNotice] = useState<string | null>(null)
  const [error, setError] = useState<string | null>(null)
  const detailQuery = useQuery({
    queryKey: ["insight_suggestion", suggestion.id],
    queryFn: () => fetchInsightSuggestion(suggestion.id),
    enabled: expanded
  })
  const detail = detailQuery.data?.suggestion ?? suggestion
  const canCreateJob = suggestion.proposal_type === "create_job"

  const queryKey = ["repositories", repositoryId, "insight_suggestions"]

  async function openAcceptForm() {
    try {
      const payload = await queryClient.fetchQuery({
        queryKey: ["insight_suggestion", suggestion.id],
        queryFn: () => fetchInsightSuggestion(suggestion.id)
      })
      setAcceptSuggestion(payload.suggestion)
      setShowAcceptForm(true)
      setError(null)
    } catch (fetchError) {
      setError(errorMessage(fetchError, t("load_error")))
    }
  }

  const dismissMutation = useMutation({
    mutationFn: () => dismissInsightSuggestion(suggestion.id),
    onSuccess: (data) => {
      setNotice(data.message)
      setError(null)
      queryClient.invalidateQueries({ queryKey })
    },
    onError: (err) => setError(errorMessage(err, t("dismiss_error")))
  })

  const undismissMutation = useMutation({
    mutationFn: () => undismissInsightSuggestion(suggestion.id),
    onSuccess: (data) => {
      setNotice(data.message)
      setError(null)
      queryClient.invalidateQueries({ queryKey })
    },
    onError: (err) => setError(errorMessage(err, t("undismiss_error")))
  })

  const saveMemoryMutation = useMutation({
    mutationFn: () => saveInsightMemory(suggestion.id),
    onSuccess: (data) => {
      setNotice(data.message)
      setError(null)
      updateCachedSuggestion(queryClient, queryKey, data.suggestion)
      queryClient.invalidateQueries({ queryKey })
    },
    onError: (err) => setError(errorMessage(err, t("save_memory_error")))
  })

  const acceptRemoveMemoryMutation = useMutation({
    mutationFn: () => acceptRemoveMemoryInsight(suggestion.id),
    onSuccess: (data) => {
      setNotice(data.message)
      setError(null)
      queryClient.invalidateQueries({ queryKey })
    },
    onError: (err) => setError(errorMessage(err, t("remove_memory_error")))
  })

  const discussMutation = useMutation({
    mutationFn: () => discussInsightSuggestion(suggestion.id),
    onSuccess: (data) => {
      setError(null)
      window.open(data.redirect_to, "_blank")
    },
    onError: (err) => setError(errorMessage(err, t("discuss_error")))
  })

  async function handleDismiss() {
    const confirmed = await confirm({
      message: t("dismiss_confirm_message"),
      confirmLabel: t("dismiss"),
      destructive: true
    })
    if (confirmed) dismissMutation.mutate()
  }

  function handleCardClick(event: MouseEvent<HTMLElement>) {
    if (isInteractiveClickTarget(event.target)) return

    setExpanded((v) => {
      if (v) setShowEvidence(false)
      return !v
    })
  }

  return (
    <article
      className={surfaceClasses("panel", "none", "cursor-pointer scroll-mt-24 focus:outline-none focus:ring-2 focus:ring-brand")}
      id={suggestion.slug}
      onClick={handleCardClick}
      tabIndex={-1}
    >
      {confirmDialog}
      <div className="p-4">
        <div className="flex items-start justify-between gap-3">
          <div className="min-w-0 flex-1">
            <div className="flex flex-wrap items-center gap-2">
              <InsightSlug className="text-xs font-semibold text-brand dark:text-brand-emphasis" slug={suggestion.slug} />
              <SeverityPill severity={suggestion.severity} />
              <ProposalPill proposalType={suggestion.proposal_type} />
              <TonePill tone="gray">{suggestion.category}</TonePill>
              <Text as="span" variant="caption" tone="muted">
                {t("confidence", { pct: Math.round(suggestion.confidence * 100) })}
                <span aria-hidden="true"> · </span>
                <span className="sr-only">{t("age_label")} </span>
                <RelativeTimestamp value={suggestion.created_at} />
              </Text>
              {suggestion.state !== "pending" && <StatePill state={suggestion.state} />}
              {suggestion.state === "accepted" && suggestion.created_job && (
                <Link className="text-xs text-brand-emphasis underline hover:no-underline dark:text-brand-emphasis" to={suggestion.created_job.job_path}>
                  {suggestion.created_job.slug}
                </Link>
              )}
            </div>
            <SectionHeading as="h3" className="mt-1.5">
              {suggestion.title}
            </SectionHeading>
          </div>
          <Button
            className="shrink-0"
            onClick={() => {
              if (expanded) setShowEvidence(false)
              setExpanded((v) => !v)
            }}
            size="sm"
            variant="secondary"
          >
            {expanded ? t("collapse") : t("expand")}
          </Button>
        </div>

        {expanded && (
          <div className="mt-3 space-y-3 border-t border-gray-100 pt-3 dark:border-gray-800">
            {detail.suggested_prompt && (
              <div>
                <p className="text-xs font-medium uppercase text-gray-500 dark:text-gray-400">{t("suggested_prompt_label")}</p>
                <pre className={WRAPPING_PRE_CLASSES}>{detail.suggested_prompt}</pre>
              </div>
            )}
            {detail.memory_suggestion && (
              <div>
                <p className="text-xs font-medium uppercase text-gray-500 dark:text-gray-400">{t("memory_suggestion_label")}</p>
                <pre className={WRAPPING_PRE_CLASSES}>{detail.memory_suggestion}</pre>
              </div>
            )}
            {suggestion.proposal_type === "remove_memory" && (
              <div className="rounded border border-red-200 bg-red-50 p-3 dark:border-red-900/50 dark:bg-red-950/20">
                <p className="text-xs font-medium uppercase text-red-700 dark:text-red-300">{t("remove_memory_label", { id: suggestion.target_memory_id })}</p>
                {detail.stale_memory_text && (
                  <pre className="mt-1 overflow-x-auto whitespace-pre-wrap break-words rounded bg-white p-3 text-xs text-red-900 ring-1 ring-red-100 dark:bg-gray-950 dark:text-red-200 dark:ring-red-900/60">
                    {detail.stale_memory_text}
                  </pre>
                )}
                {detail.stale_memory_evidence && (
                  <p className="mt-2 whitespace-pre-wrap break-words text-xs text-red-800 dark:text-red-200">{detail.stale_memory_evidence}</p>
                )}
              </div>
            )}
            {suggestion.state === "retired" && (
              <div className="rounded border border-gray-200 bg-gray-50 p-3 text-xs text-gray-600 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-300">
                <p className="font-medium text-gray-700 dark:text-gray-200">{t("retired_heading")}</p>
                {detail.retired_reason && <p className="mt-1 whitespace-pre-wrap break-words">{detail.retired_reason}</p>}
                {suggestion.superseded_by_insight_id && <p className="mt-1">{t("superseded_by_insight_label", { id: suggestion.superseded_by_insight_id })}</p>}
                {suggestion.superseded_by_job_slug && <p className="mt-1">{t("superseded_by_job_label", { slug: suggestion.superseded_by_job_slug })}</p>}
              </div>
            )}
            {suggestion.proposal_type === "revise_existing_insight" && suggestion.target_insight_id && (
              <div className="rounded border border-gray-200 bg-gray-50 p-3 text-xs text-gray-600 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-300">
                <p className="font-medium text-gray-700 dark:text-gray-200">{t("legacy_revision_heading")}</p>
                <p className="mt-1">{t("legacy_revision_body", { id: suggestion.target_insight_id })}</p>
              </div>
            )}
            {suggestion.created_job && (
              <div className="text-xs text-gray-600 dark:text-gray-400">
                {t("created_job_label")}:{" "}
                <Link className="underline hover:no-underline" to={suggestion.created_job.job_path}>
                  {suggestion.created_job.slug}
                </Link>
              </div>
            )}
            {(detail.evidence?.length ?? detail.evidence_count ?? 0) > 0 && (
              <div>
                <button
                  className="flex items-center gap-1 text-xs text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200"
                  onClick={() => setShowEvidence((v) => !v)}
                  type="button"
                >
                  <svg className={`h-3 w-3 transition-transform ${showEvidence ? "rotate-90" : ""}`} fill="none" stroke="currentColor" viewBox="0 0 24 24">
                    <path d="M9 5l7 7-7 7" strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} />
                  </svg>
                  {t("evidence_heading", { count: detail.evidence?.length ?? detail.evidence_count ?? 0 })}
                </button>
                {showEvidence && (
                  <div className="mt-2 overflow-x-auto">
                    <table className="w-full text-xs">
                      <thead>
                        <tr className="border-b border-gray-200 text-left text-gray-500 dark:border-gray-700 dark:text-gray-400">
                          <th className="pb-1 pr-4 font-medium">{t("evidence_col_job")}</th>
                          <th className="pb-1 pr-4 font-medium">{t("evidence_col_finding")}</th>
                          <th className="pb-1 font-medium">{t("evidence_col_transcript")}</th>
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-gray-100 dark:divide-gray-800">
                        {(detail.evidence ?? []).map((ev, idx) => (
                          <tr key={idx}>
                            <td className="py-1 pr-4 align-top">
                              {ev.job_path ? (
                                <Link className="text-brand-emphasis underline hover:no-underline dark:text-brand-emphasis" to={ev.job_path}>
                                  #{ev.job_id}
                                </Link>
                              ) : (
                                <span className="text-gray-400">—</span>
                              )}
                            </td>
                            <td className="py-1 pr-4 align-top text-gray-700 dark:text-gray-300">{ev.kind || <span className="text-gray-400">—</span>}</td>
                            <td className="py-1 align-top">
                              {ev.run_transcript_path ? (
                                <Link className="text-gray-500 underline hover:no-underline dark:text-gray-400" to={ev.run_transcript_path}>
                                  {t("evidence_transcript")}
                                </Link>
                              ) : (
                                <span className="text-gray-400">—</span>
                              )}
                            </td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                  </div>
                )}
              </div>
            )}
          </div>
        )}

        {notice && <p className="mt-2 text-xs text-green-700 dark:text-green-400">{notice}</p>}
        {error && <p className="mt-2 text-xs text-red-700 dark:text-red-400">{error}</p>}

        {suggestion.state === "pending" && (
          <div className="mt-3 flex flex-wrap gap-2 border-t border-gray-100 pt-3 dark:border-gray-800">
            {canWrite && suggestion.proposal_type === "remove_memory" ? (
              <Button disabled={acceptRemoveMemoryMutation.isPending} onClick={() => acceptRemoveMemoryMutation.mutate()} size="sm" variant="danger">
                {acceptRemoveMemoryMutation.isPending ? t("removing_memory") : t("accept_remove_memory")}
              </Button>
            ) : canWrite && canCreateJob ? (
              <Button disabled={showAcceptForm} onClick={() => void openAcceptForm()} size="sm" variant="primary">
                {t("accept")}
              </Button>
            ) : null}
            <Button disabled={discussMutation.isPending} onClick={() => discussMutation.mutate()} size="sm" variant="secondary">
              {discussMutation.isPending ? t("discussing") : t("discuss_in_new_chat")}
            </Button>
            {canWrite && (
              <Button disabled={dismissMutation.isPending} onClick={handleDismiss} size="sm" variant="secondary">
                {dismissMutation.isPending ? t("dismissing") : t("dismiss")}
              </Button>
            )}
            {canWrite && suggestion.has_memory_suggestion && (
              <Button disabled={saveMemoryMutation.isPending} onClick={() => saveMemoryMutation.mutate()} size="sm" variant="secondary">
                {saveMemoryMutation.isPending ? t("saving_memory") : t("save_as_memory")}
              </Button>
            )}
          </div>
        )}

        {suggestion.state === "accepted" && (
          <div className="mt-3 flex flex-wrap gap-2 border-t border-gray-100 pt-3 dark:border-gray-800">
            <Button disabled={discussMutation.isPending} onClick={() => discussMutation.mutate()} size="sm" variant="secondary">
              {discussMutation.isPending ? t("discussing") : t("discuss_in_new_chat")}
            </Button>
            {canWrite && suggestion.has_memory_suggestion && (
              <Button disabled={saveMemoryMutation.isPending} onClick={() => saveMemoryMutation.mutate()} size="sm" variant="secondary">
                {saveMemoryMutation.isPending ? t("saving_memory") : t("save_as_memory")}
              </Button>
            )}
          </div>
        )}

        {suggestion.state === "dismissed" && (
          <div className="mt-3 flex flex-wrap gap-2 border-t border-gray-100 pt-3 dark:border-gray-800">
            <Button disabled={discussMutation.isPending} onClick={() => discussMutation.mutate()} size="sm" variant="secondary">
              {discussMutation.isPending ? t("discussing") : t("discuss_in_new_chat")}
            </Button>
            {canWrite && (
              <Button disabled={undismissMutation.isPending} onClick={() => undismissMutation.mutate()} size="sm" variant="secondary">
                {undismissMutation.isPending ? t("undismissing") : t("undismiss")}
              </Button>
            )}
          </div>
        )}
      </div>

      {canWrite && showAcceptForm && acceptSuggestion && suggestion.state === "pending" && (
        <AcceptSuggestionModal
          onClose={() => {
            setShowAcceptForm(false)
            setAcceptSuggestion(null)
          }}
          onError={(msg) => setError(msg)}
          onSuccess={(msg) => {
            setShowAcceptForm(false)
            setAcceptSuggestion(null)
            setNotice(msg)
            queryClient.invalidateQueries({ queryKey })
          }}
          suggestion={acceptSuggestion}
        />
      )}
    </article>
  )
}

function updateCachedSuggestion(queryClient: ReturnType<typeof useQueryClient>, queryKey: string[], updated: InsightSuggestion) {
  queryClient.setQueriesData<InsightSuggestionsPayload>({ queryKey }, (current) => {
    if (!current) return current

    const previous = current.suggestions.find((candidate) => candidate.id === updated.id)
    if (!previous) return current

    const activeState = current.meta.state
    const belongsInCurrentList = activeState === "all" || updated.state === activeState
    const suggestions = belongsInCurrentList
      ? current.suggestions.map((candidate) => (candidate.id === updated.id ? updated : candidate))
      : current.suggestions.filter((candidate) => candidate.id !== updated.id)
    const total = current.meta.total + (belongsInCurrentList ? 0 : -1)
    const counts = { ...current.meta.counts }

    if (previous.state !== updated.state) {
      counts[previous.state] = Math.max(0, counts[previous.state] - 1)
      counts[updated.state] += 1
    }

    return {
      ...current,
      suggestions,
      meta: {
        ...current.meta,
        total: Math.max(0, total),
        total_pages: Math.max(1, Math.ceil(Math.max(0, total) / current.meta.per_page)),
        counts: { ...current.meta.counts, ...counts }
      }
    }
  })
}

function AcceptSuggestionModal({
  suggestion,
  onClose,
  onSuccess,
  onError
}: {
  suggestion: InsightSuggestion
  onClose: () => void
  onSuccess: (message: string) => void
  onError: (message: string) => void
}) {
  const { t } = useT("agent_insights")
  const [prompt, setPrompt] = useState(suggestion.suggested_prompt || "")

  const mutation = useMutation({
    mutationFn: () =>
      acceptInsightSuggestion(suggestion.id, {
        createJob: true,
        prompt
      }),
    onSuccess: (data) => {
      onSuccess(data.job ? t("accepted_with_job", { slug: data.job.slug }) : t("accepted"))
    },
    onError: (err) => onError(errorMessage(err, t("accept_error")))
  })

  return (
    <Modal
      backdropClassName="fixed inset-0 z-50 flex h-[100dvh] w-[100dvw] items-stretch justify-center bg-gray-950/40 p-0 sm:items-center sm:p-4"
      className="flex h-[100dvh] w-[100dvw] flex-col overflow-hidden bg-white shadow-2xl sm:h-auto sm:max-h-[calc(100dvh-2rem)] sm:w-[min(92dvw,32rem)] sm:rounded-lg dark:bg-gray-950"
      closeOnBackdropClick={!mutation.isPending}
      closeOnEscape={!mutation.isPending}
      label={t("accept_heading")}
      onClose={onClose}
      open
    >
      <header className="flex shrink-0 items-center border-b border-gray-200 px-5 py-4 dark:border-gray-800">
        <h2 className="text-sm font-semibold text-gray-900 dark:text-gray-100">{t("accept_heading")}</h2>
      </header>

      <div className="min-h-0 flex-1 overflow-auto px-5 py-4">
        <label className="block text-xs font-medium uppercase text-gray-500 dark:text-gray-400" htmlFor="accept-suggestion-prompt">
          {t("prompt_label")}
        </label>
        <textarea
          className="mt-1 w-full rounded border border-gray-300 p-2 text-sm text-gray-900 dark:border-gray-600 dark:bg-gray-900 dark:text-gray-100"
          id="accept-suggestion-prompt"
          onChange={(e) => setPrompt(e.target.value)}
          rows={10}
          value={prompt}
        />
        {mutation.isError && <p className="mt-2 text-xs text-red-700 dark:text-red-400">{errorMessage(mutation.error, t("accept_error"))}</p>}
      </div>

      <div className="flex shrink-0 justify-end gap-2 border-t border-gray-200 px-5 py-4 dark:border-gray-800">
        <Button onClick={onClose} variant="secondary">
          {t("cancel")}
        </Button>
        <Button disabled={mutation.isPending || !prompt.trim()} onClick={() => mutation.mutate()} variant="primary">
          {mutation.isPending ? t("confirming") : t("confirm_accept")}
        </Button>
      </div>
    </Modal>
  )
}

function SeverityPill({ severity }: { severity: string }) {
  const { t } = useT("agent_insights")
  const tone = severity === "high" ? "red" : severity === "medium" ? "amber" : "gray"
  return <TonePill tone={tone}>{t(`severity_${severity}`)}</TonePill>
}

function ProposalPill({ proposalType }: { proposalType: InsightSuggestion["proposal_type"] }) {
  const { t } = useT("agent_insights")
  const tone = proposalType === "remove_memory" ? "red" : proposalType === "save_memory" ? "green" : "gray"
  return <TonePill tone={tone}>{t(`proposal_${proposalType}`)}</TonePill>
}

function StatePill({ state }: { state: string }) {
  const { t } = useT("agent_insights")
  return <TonePill tone={state === "accepted" ? "green" : "gray"}>{t(`state_${state}`)}</TonePill>
}

function isInteractiveClickTarget(target: EventTarget | null) {
  return (
    target instanceof Element &&
    Boolean(target.closest("a, button, input, label, select, textarea, [role='button'], [role='link'], [data-insight-card-interactive]"))
  )
}

// Default export is what the plugin component loaders require
// (app/frontend/pluginRepoPageTabs.tsx and siblings resolve
// `<plugin>/<Component>` to this module and read `.default`).
export default RepositoryInsightsRoute

function currentPage(search: string) {
  const parsed = Number(new URLSearchParams(search).get("page") || "1")
  return Number.isFinite(parsed) && parsed > 0 ? parsed : 1
}

function pageLink(pathname: string, search: string, page: number, prefix: string) {
  const params = new URLSearchParams(search)
  params.set("page", String(page))
  return withRoutePrefix(`${pathname}?${params.toString()}`, prefix)
}

function repositoryInsightFolderPath(repositoryId: string, path: string) {
  const suffix = path.includes("?") ? path.slice(path.indexOf("?")) : ""
  return `/repositories/${repositoryId}/plugin/insights${suffix}`
}
