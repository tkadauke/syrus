import { useQuery } from "@tanstack/react-query"
import { useId, useState, type MouseEvent } from "react"
import { Link, useNavigate } from "react-router-dom"
import type { WorkflowAgentQuestion } from "../api/agentQuestions"
import { fetchJobDetail, type JobRecord } from "../api/jobs"
import { useCopyToClipboard } from "../hooks/useCopyToClipboard"
import { useT } from "../hooks/useT"
import { normalizeJobDetailPayload, useEntitySelector } from "../lib/entityStore"
import { Markdown } from "../lib/Markdown"
import { withRoutePrefix } from "../lib/routing"
import { RepositoryIcon } from "../routes/appChromeV2/icons"
import { CopyIcon } from "./CopyableSlug"
import { SlugHoverCard } from "./SlugHoverCard"

const focusClass = "rounded focus-visible:ring-2 focus-visible:ring-brand"
const linkClass = `${focusClass} hover:underline`

type Props = {
  question: WorkflowAgentQuestion
  prefix: string
  onNavigate?: () => void
  navigateTo?: (to: string) => void
}

export function QuestionContext({ question, prefix, onNavigate, navigateTo }: Props) {
  const { t } = useT("nav")
  const [expanded, setExpanded] = useState(false)
  const descriptionId = useId()
  const navigate = useNavigate()
  const followLink = navigateTo ?? navigate
  const { epic } = question
  const jobPath = withRoutePrefix(question.job_path, prefix)

  // Preview links are rendered through a portal, but their clicks still reach this header.
  function handleNavigation(event: MouseEvent<HTMLElement>) {
    if (event.defaultPrevented || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return
    const link = (event.target as Element).closest("a")
    const href = link?.getAttribute("href")
    if (!href?.startsWith("/") || href.startsWith("//") || link?.target || link?.hasAttribute("download")) return
    // Touch slug triggers own their first tap. Only route the SPA destinations
    // shown here and in preview cards, leaving server redirects to the browser.
    if (link?.closest("[data-slug-tap-preview]")) return
    const to = withRoutePrefix(href, prefix)
    if (!/^\/(repositories|jobs|epics)\//.test(to.slice(prefix.length))) return
    onNavigate?.()
    if (navigateTo || to !== href) {
      event.preventDefault()
      followLink(to)
    }
  }

  return (
    <header className="space-y-1" onClickCapture={handleNavigation}>
      <Link
        className={`${linkClass} flex w-fit max-w-full items-center gap-1 font-mono text-xs text-text-muted hover:text-brand`}
        to={withRoutePrefix(question.repository_path, prefix)}
      >
        <RepositoryIcon />
        <span className="min-w-0 wrap-anywhere">{question.repository_slug}</span>
      </Link>
      <div className="grid grid-cols-[minmax(6rem,max-content)_minmax(0,1fr)] items-start gap-x-1 text-sm">
        {epic && (
          <>
            <PreviewSlug kind="epic" id={epic.number} slug={epic.slug} href={withRoutePrefix(epic.path, prefix)} />
            <span className="pt-0.5 text-text-secondary wrap-anywhere">{epic.title}</span>
          </>
        )}
        <PreviewSlug kind="job" id={question.job_id} slug={question.job_slug} href={jobPath} />
        <Link className={`${linkClass} pt-0.5 font-bold text-text-primary wrap-anywhere`} to={jobPath}>
          {question.job_title || question.job_slug}
        </Link>
      </div>
      <button
        aria-controls={descriptionId}
        aria-expanded={expanded}
        className={`${linkClass} flex min-h-7 items-center gap-1 text-sm font-semibold text-brand`}
        onClick={() => setExpanded(!expanded)}
        type="button"
      >
        <svg aria-hidden="true" className={`h-4 w-4 ${expanded ? "rotate-90" : ""}`} fill="none" viewBox="0 0 20 20">
          <path d="m7 5 5 5-5 5" stroke="currentColor" strokeWidth="1.5" />
        </svg>
        {expanded ? t("question_inbox.hide_description") : t("question_inbox.show_description")}
      </button>
      <div hidden={!expanded} id={descriptionId}>
        {expanded && <JobDescription id={question.job_id} />}
      </div>
    </header>
  )
}

function PreviewSlug({ kind, id, slug, href }: { kind: "job" | "epic"; id: number; slug: string; href: string }) {
  const { t } = useT("nav")
  const { t: common } = useT("common")
  const { copy, copied } = useCopyToClipboard()
  return (
    <div className="flex items-center text-xs">
      <SlugHoverCard kind={kind} id={id} href={href} previewOnClick>
        <button aria-label={t("question_inbox.preview", { slug })} className={`${linkClass} min-h-6 font-mono font-semibold text-brand`} type="button">
          {slug}
        </button>
      </SlugHoverCard>
      <button
        aria-label={common("copy.copy_to_clipboard", { slug })}
        className={`${focusClass} inline-flex size-6 items-center justify-center text-text-muted hover:text-text-primary`}
        onClick={() => copy(slug)}
        title={copied ? common("copy.copied") : common("copy.copy", { slug })}
        type="button"
      >
        <CopyIcon className={`size-3.5 ${copied ? "text-success-text" : ""}`} />
      </button>
    </div>
  )
}

function JobDescription({ id }: { id: number }) {
  const { t } = useT("nav")
  const cached = useEntitySelector<JobRecord, string | null | undefined>("jobs", id, (entity) => entity?.fields.issue_body)
  const { data, isPending, isError } = useQuery({
    queryKey: ["jobs", String(id)],
    queryFn: async ({ signal }) => normalizeJobDetailPayload(await fetchJobDetail(String(id), "", { signal }), "question_description"),
    enabled: cached === undefined,
    staleTime: 30_000
  })
  const body = cached === undefined ? data?.job.issue_body : cached
  return (
    <div className="overflow-x-auto border-l-[3px] border-border bg-surface-subtle px-3 py-2 text-sm text-text-secondary wrap-anywhere">
      {body?.trim() ? (
        <Markdown text={body} />
      ) : (
        <p role="status">
          {body === undefined && isPending
            ? t("question_inbox.loading_description")
            : isError
              ? t("question_inbox.failed_description")
              : t("question_inbox.empty_description")}
        </p>
      )}
    </div>
  )
}
