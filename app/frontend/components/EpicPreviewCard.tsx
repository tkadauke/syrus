import { forwardRef, type KeyboardEvent, type ReactNode } from "react"
import { useQuery } from "@tanstack/react-query"
import { Link } from "react-router-dom"
import type { EpicPreviewPayload } from "../api/epics"
import { fetchEpicPreview } from "../api/epics"
import { useT } from "../hooks/useT"
import { resolveEpicStatus, resolveJobStatus, type EpicStage, type WorkStatusPayload } from "../lib/workStatus"
import { renderLightMarkdown } from "../lib/Markdown"
import { stripEpicMarker } from "../lib/stripEpicMarker"
import { Card, Skeleton } from "./Card"
import { CopyableSlug } from "./CopyableSlug"
import { EpicDeploymentStagePipeline } from "./DeploymentStagePipeline"
import { WorkStatusPill, WorkStatusProgress } from "./WorkStatus"

const ATTENTION_ORDER: Record<string, number> = {
  failed: 0,
  landing_failed: 0,
  blocked_by_epic: 1,
  triaging: 2,
  open: 3,
  running: 3,
  implemented: 4,
  approved: 5,
  landing: 5,
  merged: 6,
  closed: 7,
  preempted: 7
}

// Lower number = more urgent / shown first
export function EpicPreviewCard({ id, compact = false, slug }: { id: number; compact?: boolean; slug?: string }) {
  const { t } = useT("epics")
  const epicRef = slug ?? String(id)
  const { data, isPending } = useQuery({
    queryKey: ["epics", epicRef, "preview"],
    queryFn: ({ signal }) => fetchEpicPreview(epicRef, { signal }),
    staleTime: 30_000
  })

  if (isPending) return <EpicPreviewSkeleton />
  if (!data) return null

  const { epic, jobs } = data
  const description = stripEpicMarker(epic.description) ?? ""
  const epicPath = epic.epic_path ?? `/epics/${epicRef}`
  const totalCount = epic.jobs_count

  const previewJobs = [...jobs].sort((a, b) => (ATTENTION_ORDER[a.state] ?? 3) - (ATTENTION_ORDER[b.state] ?? 3)).slice(0, 5)

  return (
    <Card compact={compact} variant="preview">
      <div className="mb-2 flex flex-wrap items-center gap-2 [&_[data-work-tone]]:whitespace-normal">
        <CopyableSlug className="text-xs" slug={epic.display_number} />
        <WorkStatusPill status={resolveEpicStatus(epic)} />
      </div>
      <Link className={`mb-2 text-sm font-medium text-text-primary hover:underline ${compact ? "line-clamp-1" : "line-clamp-2"}`} to={epicPath}>
        {epic.title}
      </Link>
      {!compact && data.deployment_stages?.length ? <EpicDeploymentStagePipeline stages={data.deployment_stages} /> : null}
      {!compact && totalCount > 0 && (
        <div className="mb-3">
          <WorkStatusProgress counts={data.work_status_counts ?? data.state_counts} total={totalCount} />
        </div>
      )}
      {!compact && description && <p className="mb-3 line-clamp-4 break-words text-xs text-text-secondary">{renderLightMarkdown(description)}</p>}
      {!compact && previewJobs.length > 0 && (
        <ul className="mb-3 space-y-1">
          {previewJobs.map((job: EpicPreviewPayload["jobs"][number]) => (
            <li key={job.id}>
              <Link className="flex min-w-0 items-center gap-2 rounded text-xs text-text-secondary hover:bg-surface-raised" to={`/jobs/${job.id}`}>
                <WorkStatusPill status={resolveJobStatus(job)} />
                <span className="truncate">{job.title}</span>
              </Link>
            </li>
          ))}
        </ul>
      )}
      {!compact && (
        <Link className="text-xs text-brand hover:underline dark:text-brand-emphasis" to={epicPath}>
          {t("preview_see_more")}
        </Link>
      )}
    </Card>
  )
}

// Compact variant for use in graph/dependency views. Fixed width, 1-line
// title and state badge only — no data fetching required.
export const EpicCompactCard = forwardRef<
  HTMLDivElement,
  { label: string; state: string; workStatus?: WorkStatusPayload<EpicStage>; isFocal?: boolean; onClick?: () => void; renderSlug?: (slug: string) => ReactNode }
>(({ label, state, workStatus, isFocal = false, onClick, renderSlug }, ref) => {
  const spaceIdx = label.indexOf(" ")
  const slug = spaceIdx === -1 ? label : label.slice(0, spaceIdx)
  const title = spaceIdx === -1 ? "" : label.slice(spaceIdx + 1)
  const interactiveProps = onClick
    ? {
        "aria-label": label,
        onKeyDown: (event: KeyboardEvent<HTMLDivElement>) => {
          if (event.target !== event.currentTarget) return
          if (event.key === "Enter" || event.key === " ") {
            event.preventDefault()
            onClick()
          }
        },
        role: "link",
        tabIndex: 0
      }
    : {}

  return (
    <div
      className={[
        "w-48 cursor-pointer rounded-lg border bg-surface p-3 text-left shadow-sm transition-shadow hover:shadow-md",
        isFocal ? "border-text-primary ring-2 ring-text-primary" : "border-border"
      ].join(" ")}
      data-testid="epic-compact-card"
      onClick={onClick}
      ref={ref}
      {...interactiveProps}
    >
      <div className="mb-1 flex flex-wrap items-center gap-1.5 [&_[data-work-tone]]:whitespace-normal">
        {renderSlug ? renderSlug(slug) : <span className="shrink-0 font-mono text-xs text-text-muted">{slug}</span>}
        <WorkStatusPill status={resolveEpicStatus({ state, work_status: workStatus })} />
      </div>
      {title && <p className="truncate text-xs text-text-secondary">{title}</p>}
    </div>
  )
})
EpicCompactCard.displayName = "EpicCompactCard"

export function EpicPreviewSkeleton() {
  return (
    <Card variant="preview">
      <div className="mb-2 flex items-center gap-2">
        <Skeleton className="h-3 w-16" />
        <Skeleton className="h-4 w-20 rounded-full" />
      </div>
      <div className="mb-2">
        <Skeleton className="h-4 w-3/4" />
      </div>
      <Skeleton className="mb-3 h-1.5 w-full rounded-full" />
      <div className="mb-3 space-y-1">
        <Skeleton className="h-3 w-full" />
        <Skeleton className="h-3 w-full" />
        <Skeleton className="h-3 w-2/3" />
      </div>
    </Card>
  )
}
