import { RelativeTimestamp } from "../../components/RelativeTimestamp"
import { formatRelativeDate } from "../../lib/relativeTime"
import { useQuery } from "@tanstack/react-query"
import type { FormEvent } from "react"
import { CloseIcon } from "../../components/CloseIcon"
import { CopyableSlug } from "../../components/CopyableSlug"
import { SlugHoverCard } from "../../components/SlugHoverCard"
import { StatusPill } from "../../components/StatusPill"
import { Button, buttonClasses } from "../../components/Button"
import { Input } from "../../components/Input"
import { Notice, Pill, Section, surfaceClasses, Text, Timeline, type NoticeTone } from "../../components/ui"
import { errorMessage } from "../../lib/errorMessage"
import { formatBytes } from "../../lib/format"
import {
  fetchJobAttachmentContent,
  fetchJobTimeline,
  type JobAttachment,
  type JobDependency,
  type JobDependencyTarget,
  type JobDetailPayload
} from "../../api/jobs"
import type { ChatToolGroupItem } from "../../api/chats"
import { FilePreviewModal } from "../../components/FilePreviewModal"
import { DocumentPreviewModal, isImageContentType, isPreviewableTextContentType } from "../../components/DocumentPreviewModal"
import { CommandButton, useJobCommand } from "./command"
import { jobSlug } from "./formatting"
import type { HTMLAttributes, ReactNode, UIEvent } from "react"
import { useEffect, useLayoutEffect, useRef, useState } from "react"
import { Link, useLocation } from "react-router-dom"
import { TranscriptMessageRow } from "../../components/TranscriptMessageRow"
import { ChatAssistantMarkdownSurface, SharedMessageRenderer, SystemMessage, ToolGroup } from "../chat/MessageCards"
import type { JobRun, fetchJobRunArtifacts } from "../../api/jobs"
import { useT } from "../../hooks/useT"
export { AgentDiff } from "../../components/diff/ReviewableDiff"
import { withRoutePrefix } from "./formatting"
import { formatElapsed, humanize } from "./stepModel"
import { coalesceTranscriptLogs, isRunTranscriptAtBottom, scrollRunTranscriptToBottom } from "./transcript"
import { transcriptRenderItems } from "./transcriptRenderItems"

// Shared presentational micro-components extracted from JobDetail.tsx: the small
// pill/panel primitives, the live-elapsed hook, the active/queued Run banner, and
// the run-transcript log stream. Kept in a leaf module so both the route file and
// the workflow/step/run render subtree can import them without a circular edge.

export function SmallPill({
  children,
  tone = "neutral",
  wrap = false,
  ...props
}: { children: ReactNode; tone?: "neutral" | "info" | "warning" | "danger" | "success"; wrap?: boolean } & HTMLAttributes<HTMLSpanElement>) {
  return (
    <Pill tone={tone} wrap={wrap} {...props}>
      {children}
    </Pill>
  )
}

export function PanelMessage({ children, tone = "muted" }: { children: ReactNode; tone?: "muted" | "error" | "success" }) {
  const tones = {
    error: "danger",
    success: "success",
    muted: "neutral"
  } as const
  return <Notice tone={tones[tone]}>{children}</Notice>
}

// Live wall-clock, ticking every second while `active`. Used so a
// queued/running Run's elapsed time updates in place.
export function useNow(active: boolean) {
  const [now, setNow] = useState(() => Date.now())
  useEffect(() => {
    if (!active) return undefined
    const id = window.setInterval(() => setNow(Date.now()), 1000)
    return () => window.clearInterval(id)
  }, [active])
  return now
}

const queueWaitPresentation: Record<NonNullable<JobRun["queue_wait"]>["kind"], { tone: NoticeTone; link?: "pending" | "workers" | "repair" }> = {
  ready_waiting_for_slot: { tone: "info", link: "pending" },
  ready_no_consumer: { tone: "warning", link: "pending" },
  concurrency_blocked: { tone: "warning", link: "pending" },
  scheduled: { tone: "info", link: "pending" },
  claimed_not_started: { tone: "info", link: "workers" },
  no_run_job: { tone: "info" },
  no_live_workers: { tone: "warning", link: "workers" },
  start_blocked: { tone: "warning" },
  host_admission_deferred: { tone: "warning", link: "workers" },
  unknown: { tone: "neutral", link: "pending" }
}

export function ActiveRunBanner({ run }: { run: JobRun }) {
  const { t } = useT("jobs")
  const location = useLocation()
  const prefix = location.pathname.startsWith("/app-shell") ? "/app-shell" : ""
  const queued = run.state === "queued" || !run.started_at
  const now = useNow(true)
  const sinceIso = queued ? (run.queued_at ?? run.created_at) : run.started_at
  const elapsed = sinceIso ? formatElapsed((now - new Date(sinceIso).getTime()) / 1000) : null
  const activeProcess = run.active_process
  const budgetParts: string[] = []
  if (activeProcess?.wall_timeout_s) {
    budgetParts.push(t("run_active_process_wall_budget", { duration: formatElapsed(activeProcess.wall_timeout_s) }))
  }
  if (activeProcess?.silent_timeout_s) {
    budgetParts.push(t("run_active_process_silent_budget", { duration: formatElapsed(activeProcess.silent_timeout_s) }))
  }

  if (queued) {
    const wait = run.queue_wait ?? { kind: "unknown" as const, details: {} }
    const presentation = queueWaitPresentation[wait.kind]
    const reason = wait.details.reason
    const grossMemoryBudget = wait.details.host_memory_budget_bytes ?? 0
    const memoryBudget = wait.details.host_memory_effective_budget_bytes ?? Math.max(grossMemoryBudget - (wait.details.grader_memory_reserve_bytes ?? 0), 0)
    const bindingTerms = wait.details.resource_guard_binding_terms ?? []
    const evidenceSource = wait.details.candidate_memory_evidence_source
      ? t(`run_queue_wait.memory_evidence.${wait.details.candidate_memory_evidence_source}`, {
          defaultValue: wait.details.candidate_memory_evidence_source
        })
      : t("run_queue_wait.memory_evidence.unknown")
    const bindingSummary = bindingTerms
      .map((term) => {
        if (term === "compute_units")
          return t("run_queue_wait.binding_compute", {
            active: wait.details.active_compute_units,
            candidate: wait.details.candidate_compute_units,
            capacity: wait.details.host_compute_capacity
          })
        if (term === "memory_reservation")
          return t("run_queue_wait.binding_reservation", {
            active: formatBytes(wait.details.active_reserved_memory_bytes ?? 0),
            candidate: formatBytes(wait.details.candidate_reserved_memory_bytes ?? 0),
            budget: formatBytes(memoryBudget),
            evidence: evidenceSource
          })
        if (term === "measured_memory")
          return t("run_queue_wait.binding_measured", {
            current: formatBytes(wait.details.current_memory_bytes ?? 0),
            candidate: formatBytes(wait.details.candidate_reserved_memory_bytes ?? 0),
            budget: formatBytes(memoryBudget),
            evidence: evidenceSource
          })
        return term
      })
      .join("; ")
    const memoryContext = bindingTerms.some((term) => term === "memory_reservation" || term === "measured_memory")
      ? t("run_queue_wait.memory_context", {
          measured: formatBytes(wait.details.current_memory_bytes ?? 0),
          active: formatBytes(wait.details.active_reserved_memory_bytes ?? 0),
          candidate: formatBytes(wait.details.candidate_reserved_memory_bytes ?? 0),
          budget: formatBytes(memoryBudget),
          evidence: evidenceSource
        })
      : ""
    const binding = [bindingSummary, memoryContext].filter(Boolean).join("; ")
    const message =
      wait.kind === "start_blocked" && reason
        ? t("run_queue_wait.start_blocked", { reason: t(`common:start_blocked_reasons.${reason}`, { defaultValue: reason }) })
        : t(`run_queue_wait.${wait.kind}`, {
            queue: wait.details.queue_name,
            count: wait.details.live_worker_count,
            queues: wait.details.live_worker_queues?.join(", "),
            time: wait.details.scheduled_at ? formatRelativeDate(new Date(wait.details.scheduled_at)) : "",
            reason,
            deferralCount: wait.details.deferral_count,
            deferred: wait.details.first_deferred_at ? formatRelativeDate(new Date(wait.details.first_deferred_at)) : "",
            binding
          })
    const linkPath = presentation.link === "workers" ? "/admin/queue/workers" : presentation.link === "repair" ? "/admin/stuck" : "/admin/queue/pending"
    return (
      <Notice className="mt-2 min-w-0 break-words px-3 py-2 text-xs" tone={presentation.tone}>
        <span className="font-semibold">
          {t("run_queued_waiting", { id: run.id })}
          {elapsed ? ` · ${t("run_queued_suffix", { elapsed })}` : ""}
        </span>
        <span className="mt-1 block">
          {message}
          {presentation.link ? (
            <>
              {" "}
              {t("run_queue_wait.check")}{" "}
              <Link className="underline" to={withRoutePrefix(linkPath, prefix)}>
                {t(`run_queue_wait.${presentation.link}_link`)}
              </Link>
              .
            </>
          ) : null}
        </span>
      </Notice>
    )
  }

  return (
    <Notice className="mt-2 px-3 py-2 text-xs" tone="info">
      <span className="font-semibold">
        {t("run_running", { id: run.id })}
        {elapsed ? ` · ${elapsed}` : ""}
      </span>
      <span> {t("run_running_suffix", { date: run.started_at ? formatRelativeDate(new Date(run.started_at)) : "-" })}</span>
      {activeProcess ? (
        <div className="mt-1 flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 text-info">
          <span>{t("run_active_process", { kind: humanize(activeProcess.kind) })}</span>
          <code className="max-w-full truncate rounded bg-white/75 px-1.5 py-0.5 font-mono text-2xs text-info">
            {activeProcess.command || t("run_active_process_unknown_command")}
          </code>
          {budgetParts.length > 0 ? <span>{t("run_active_process_budget", { budget: budgetParts.join(" · ") })}</span> : null}
        </div>
      ) : null}
    </Notice>
  )
}

function transcriptLogKindLabel(kind: string | null | undefined, t: ReturnType<typeof useT>["t"]) {
  const labels: Record<string, string> = {
    assistant_text: t("transcript_kind_agent"),
    tool_call: t("transcript_kind_tool"),
    tool_result: t("transcript_kind_tool"),
    system: t("transcript_kind_system")
  }

  return kind ? labels[kind] || kind : t("transcript_kind_system")
}

function transcriptToolGroupCopyText(item: ChatToolGroupItem): string {
  return item.calls
    .map((call) => {
      const label = call.display_label || item.tool
      const heading = `${label}${call.detail ? `(${call.detail})` : ""}`
      const nested = call.nested?.map(transcriptToolGroupCopyText).filter(Boolean).join("\n\n")
      return [heading, call.result_body, nested].filter(Boolean).join("\n")
    })
    .join("\n\n")
}

export function RunTranscriptLogs({
  logs,
  fillHeight = false,
  agentic
}: {
  logs: NonNullable<Awaited<ReturnType<typeof fetchJobRunArtifacts>>["logs"]>
  fillHeight?: boolean
  agentic: boolean
}) {
  const { t } = useT("jobs")
  const listRef = useRef<HTMLOListElement | null>(null)
  const atBottomRef = useRef(true)
  const logSignature = logs.map((log) => `${log.id}:${log.sequence}:${log.kind || ""}:${log.chunk.length}`).join("|")
  const renderItems = agentic ? transcriptRenderItems(logs) : []
  const displayLogs = agentic ? [] : coalesceTranscriptLogs(logs)
  const streamClassName = [
    fillHeight ? "min-h-0 flex-1 max-h-none" : "max-h-[32rem] max-md:min-h-0 max-md:flex-1 max-md:max-h-none",
    `min-w-0 overflow-y-auto overflow-x-hidden px-3 pb-3 ${agentic ? "space-y-4" : "space-y-1"}`
  ].join(" ")

  function handleScroll(event: UIEvent<HTMLOListElement>) {
    atBottomRef.current = isRunTranscriptAtBottom(event.currentTarget)
  }

  useLayoutEffect(() => {
    if (atBottomRef.current) scrollRunTranscriptToBottom(listRef.current)
  }, [logSignature])

  return (
    <ol className={streamClassName} data-testid="run-transcript-log-stream" onScroll={handleScroll} ref={listRef}>
      {agentic
        ? renderItems.map((item, index) => {
            if (item.type === "tool_group") {
              return (
                <SharedMessageRenderer
                  as="li"
                  compact
                  copyText={transcriptToolGroupCopyText(item)}
                  key={`tool-${item.calls[0]?.message_id ?? index}`}
                  readOnly
                  testId="run-transcript-tool-group"
                >
                  <ToolGroup item={item} />
                </SharedMessageRenderer>
              )
            }

            if (item.role === "assistant") {
              return (
                <SharedMessageRenderer as="li" copyText={item.text} key={item.id} readOnly testId="run-transcript-log-assistant">
                  <ChatAssistantMarkdownSurface text={item.text} />
                </SharedMessageRenderer>
              )
            }

            const sourceLog = logs.find((log) => log.id === item.id)
            return (
              <SharedMessageRenderer as="li" copyText={item.text} key={item.id} readOnly testId="run-transcript-log-system">
                <SystemMessage
                  item={{ tone: "neutral", label: transcriptLogKindLabel(sourceLog?.kind, t), body: item.text, prominent: true }}
                  prefix=""
                  renderAnsi
                />
              </SharedMessageRenderer>
            )
          })
        : displayLogs.map((log) => (
            <TranscriptMessageRow chunk={log.chunk} kind={log.kind} key={log.id} label={transcriptLogKindLabel(log.kind, t)} sequence={log.sequence} />
          ))}
    </ol>
  )
}

export function TranscriptPagination({
  hasOlder,
  onPageChange,
  page,
  totalPages
}: {
  hasOlder: boolean
  onPageChange: (page: number) => void
  page: number
  totalPages: number
}) {
  const { t } = useT("jobs")
  if (totalPages <= 1) return null

  return (
    <div className="flex flex-wrap items-center justify-between gap-2 border-t border-border px-3 py-2 text-xs">
      <span className="text-text-muted">{hasOlder ? t("transcript_older_rows_hidden") : t("transcript_page", { page, total: totalPages })}</span>
      <div className="flex gap-2">
        {page > 1 ? (
          <Button onClick={() => onPageChange(page - 1)} variant="secondary">
            {t("transcript_newer")}
          </Button>
        ) : null}
        {hasOlder ? (
          <Button onClick={() => onPageChange(page + 1)} variant="secondary">
            {t("transcript_older")}
          </Button>
        ) : null}
      </div>
    </div>
  )
}

export function TagsPanel({
  payload,
  command,
  embedded = false,
  canManageTags
}: {
  payload: JobDetailPayload
  command: ReturnType<typeof useJobCommand>
  embedded?: boolean
  canManageTags: boolean
}) {
  const { t } = useT("jobs")
  const [tagName, setTagName] = useState("")
  const [addingTag, setAddingTag] = useState(false)

  if (payload.tags.length === 0 && !canManageTags) return null

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    command.mutate(
      { method: "post", path: payload.paths.app_tags_path, body: { tag_name: tagName } },
      {
        onSuccess: () => {
          setTagName("")
          setAddingTag(false)
        }
      }
    )
  }

  const content = (
    <div className="space-y-2">
      <div className="flex min-w-0 flex-wrap items-center gap-2">
        <h2 className="text-sm font-semibold text-gray-900 dark:text-gray-100">{t("section_tags")}</h2>
        {payload.tags.map((tag) => (
          <Pill key={tag.id}>
            {tag.name}
            {canManageTags ? (
              <button
                aria-label={t("tags_remove_aria", { name: tag.name })}
                className="inline-flex h-4 w-4 items-center justify-center rounded text-gray-400 hover:bg-gray-200 hover:text-red-600 dark:text-gray-500 dark:hover:bg-gray-700 dark:hover:text-red-300"
                disabled={command.isPending}
                onClick={() => command.mutate({ method: "delete", path: `${payload.paths.app_tags_path}/${tag.id}` })}
                title={t("tags_remove_aria", { name: tag.name })}
                type="button"
              >
                <CloseIcon className="h-3 w-3" />
              </button>
            ) : null}
          </Pill>
        ))}
      </div>
      {canManageTags ? (
        addingTag ? (
          <form className="flex items-center gap-2" onSubmit={submit}>
            <Input
              className="w-40"
              fullWidth={false}
              list="job-tag-options"
              onChange={(event) => setTagName(event.target.value)}
              placeholder={t("tags_placeholder")}
              required
              value={tagName}
            />
            <datalist id="job-tag-options">
              {payload.tag_options.map((tag) => (
                <option key={tag.id} value={tag.name} />
              ))}
            </datalist>
            <Button disabled={command.isPending} type="submit" variant="secondary">
              {t("tags_add")}
            </Button>
            <button
              className="text-xs text-gray-500 hover:underline disabled:cursor-not-allowed disabled:opacity-50"
              disabled={command.isPending}
              onClick={() => setAddingTag(false)}
              type="button"
            >
              {t("tags_cancel")}
            </button>
          </form>
        ) : (
          <button className="text-xs font-medium text-brand hover:underline" onClick={() => setAddingTag(true)} type="button">
            {t("tags_add_tag")}
          </button>
        )
      ) : null}
    </div>
  )

  if (embedded) {
    return <div className="mt-3 border-t border-border pt-3">{content}</div>
  }

  return <Section.Root>{content}</Section.Root>
}

export function NeedsAttentionBanner({ job, command }: { job: JobDetailPayload["job"]; command?: ReturnType<typeof useJobCommand> }) {
  const { t } = useT("jobs")
  if (!job.needs_attention) return null

  const reasonKeys: Record<string, string> = {
    fork_pr_closed: "attention_fork_pr_closed",
    fork_pr_changes_requested: "attention_fork_pr_changes_requested",
    grader_loop_no_progress: "attention_grader_loop_no_progress",
    investigation_escalated: "attention_investigation_escalated",
    unapplied_chat_feedback: "attention_unapplied_chat_feedback",
    upstream_pr_closed: "attention_upstream_pr_closed",
    upstream_pr_changes_requested: "attention_upstream_pr_changes_requested"
  }

  const message = job.needs_attention_reason
    ? reasonKeys[job.needs_attention_reason]
      ? t(reasonKeys[job.needs_attention_reason])
      : t("attention_reason_fallback", { reason: job.needs_attention_reason })
    : t("attention_generic")

  const dismissal = job.blocked_workflow_dismissal
  const gracePeriodText = job.grace_period_expires_at
    ? (() => {
        const expires = new Date(job.grace_period_expires_at)
        const now = new Date()
        const ms = expires.getTime() - now.getTime()
        if (ms <= 0) return t("grace_expired")
        const totalSeconds = Math.floor(ms / 1000)
        const days = Math.floor(totalSeconds / 86400)
        const hours = Math.floor((totalSeconds % 86400) / 3600)
        const minutes = Math.floor((totalSeconds % 3600) / 60)
        if (days > 0) return t("grace_cleanup_days", { days, hours })
        if (hours > 0) return t("grace_cleanup_hours", { hours, minutes })
        return t("grace_cleanup_minutes", { minutes })
      })()
    : null

  return (
    <Notice title={t("action_needed")} tone="warning">
      <Text as="p" tone="warning">
        {message}
      </Text>
      {job.pending_chat_feedback?.map((feedback) => (
        <Text as="p" key={feedback.id} tone="warning">
          {feedback.feedback}
        </Text>
      ))}
      {gracePeriodText ? (
        <Text className="mt-1" tone="warning">
          {gracePeriodText}
        </Text>
      ) : null}
      {dismissal?.reason_text ? (
        <details className="mt-2 text-xs">
          <summary className="cursor-pointer font-medium">{t("workflow_block_evidence")}</summary>
          <p className="mt-1 whitespace-pre-wrap break-words">{dismissal.reason_text}</p>
        </details>
      ) : null}
      {dismissal && command ? (
        <div className="mt-3 grid gap-2 sm:grid-cols-3">
          <div>
            <Button
              disabled={command.isPending}
              onClick={() => command.mutate({ method: "post", path: `/api/v1/app/jobs/${job.id}/retry_implementation` })}
              variant="secondary"
            >
              {t("question_retry")}
            </Button>
            <p className="mt-1 text-xs">{t("question_retry_consequence")}</p>
          </div>
          <div>
            <Button
              disabled={command.isPending}
              onClick={() => command.mutate({ method: "post", path: `/api/v1/app/jobs/${job.id}/file_question_fix` })}
              variant="secondary"
            >
              {t("question_file_fix")}
            </Button>
            <p className="mt-1 text-xs">{t("question_file_fix_consequence")}</p>
          </div>
          <div>
            <Button
              disabled={command.isPending}
              onClick={() => command.mutate({ method: "post", path: `/api/v1/app/jobs/${job.id}/cancel`, confirm: t("question_give_up_confirm") })}
              variant="danger"
            >
              {t("question_give_up")}
            </Button>
            <p className="mt-1 text-xs">{t("question_give_up_consequence")}</p>
          </div>
        </div>
      ) : null}
    </Notice>
  )
}

// Some triage states are not broken and nothing is retrying them: they are
// waiting on a person. Saying so is what turns "stuck in triaging" into a
// decision someone can actually make.
export function TriageDecisionBanner({ job }: { job: JobDetailPayload["job"] }) {
  const { t } = useT("jobs")
  if (!["classifier_uncertain", "placement_confirmation", "proposed_job"].includes(job.triaging_reason || "")) return null
  const proposed = job.triaging_reason === "proposed_job"
  const placement = job.triaging_reason === "placement_confirmation"

  return (
    <Notice title={t(proposed ? "triage_proposed_title" : placement ? "placement_confirmation_title" : "triage_uncertain_title")} tone="warning">
      <Text as="p" tone="warning">
        {t(proposed ? "triage_proposed_body" : placement ? "placement_confirmation_body" : "triage_uncertain_body")}
      </Text>
      {!proposed && !placement && job.triaging_uncertainty_reason ? (
        <Text className="mt-2 text-xs" tone="warning" variant="mono">
          {job.triaging_uncertainty_reason}
        </Text>
      ) : null}
    </Notice>
  )
}

export function FeedbackSourceBadge({ source }: { source: unknown }) {
  if (!source || typeof source !== "object") return null

  const s = source as Record<string, unknown>
  const attributedTo = typeof s.attributed_to === "string" ? s.attributed_to : null
  const githubHandle = typeof s.github_handle === "string" ? s.github_handle : null
  const action = typeof s.action === "string" ? s.action : null
  const confirmedBy = typeof s.confirmed_by === "string" ? s.confirmed_by : null

  if (!attributedTo && !githubHandle) return null

  const label = [
    githubHandle ? `@${githubHandle}` : null,
    attributedTo,
    confirmedBy ? `confirmed by ${confirmedBy}` : null,
    action === "replace" ? "(replaced)" : null
  ]
    .filter(Boolean)
    .join(" · ")

  return <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{label}</p>
}

export function EpicSummaryLink({ epic, prefix }: { epic: NonNullable<JobDetailPayload["epic"]>; prefix: string }) {
  return (
    <span className="inline-flex flex-wrap items-center gap-1">
      <SlugHoverCard id={epic.id} kind="epic">
        <CopyableSlug slug={epic.display_number} />
      </SlugHoverCard>
      <Link className="text-brand hover:underline" to={withRoutePrefix(epic.epic_path, prefix)}>
        {epic.title}
      </Link>
    </span>
  )
}

export function TimelinePanel({ canView, jobId, prefix, runsCount }: { canView: boolean; jobId: number; prefix: string; runsCount: number }) {
  const { t } = useT("jobs")
  const [expanded, setExpanded] = useState(false)
  const [page, setPage] = useState(1)
  const timeline = useQuery({
    queryKey: ["jobs", String(jobId), "timeline", page],
    queryFn: () => fetchJobTimeline(String(jobId), page),
    enabled: canView && expanded
  })

  if (!canView) return null

  return (
    <Section.Root padding="none" data-tour="job-timeline">
      <button
        aria-expanded={expanded}
        className="flex w-full items-center gap-2 p-4 text-left text-sm font-semibold text-text-primary hover:bg-surface-raised"
        onClick={() => setExpanded((value) => !value)}
        type="button"
      >
        <svg aria-hidden="true" className={`h-3 w-3 shrink-0 transition-transform ${expanded ? "rotate-90" : ""}`} fill="currentColor" viewBox="0 0 20 20">
          <path
            clipRule="evenodd"
            d="M7.21 14.77a.75.75 0 0 1 .02-1.06L11.17 10 7.23 6.29a.75.75 0 0 1 1.04-1.08l4.5 4.25a.75.75 0 0 1 0 1.08l-4.5 4.25a.75.75 0 0 1-1.06-.02Z"
            fillRule="evenodd"
          />
        </svg>
        {t("section_timeline")}{" "}
        <Text as="span" className="font-normal" muted variant="caption">
          {t("timeline_runs", { count: runsCount })}
        </Text>
      </button>
      {expanded ? (
        <div className="border-t border-border px-4 pb-4">
          {timeline.isPending ? (
            <Text className="mt-3" muted>
              {t("timeline_loading")}
            </Text>
          ) : null}
          {timeline.isError ? (
            <Text className="mt-3" tone="danger">
              {errorMessage(timeline.error || new Error("Timeline failed."), t("timeline_error"))}
            </Text>
          ) : null}
          {timeline.data && timeline.data.events.length > 0 ? (
            <>
              <Timeline.Root className="mt-3">
                {timeline.data.events.map((event, index) => (
                  <Timeline.ActivityRow
                    key={`${event.at}-${event.title}-${index}`}
                    meta={
                      <>
                        {event.source}
                        {event.ref_label ? (
                          <>
                            {" · "}
                            {event.workflow_path ? (
                              <Link className="text-brand underline hover:no-underline" to={withRoutePrefix(event.workflow_path, prefix)}>
                                {event.ref_label}
                              </Link>
                            ) : (
                              event.ref_label
                            )}
                          </>
                        ) : null}
                      </>
                    }
                    timestamp={<RelativeTimestamp value={event.at} />}
                    title={
                      event.workflow_path ? (
                        <Link className="text-brand underline hover:no-underline" to={withRoutePrefix(event.workflow_path, prefix)}>
                          {event.title}
                        </Link>
                      ) : (
                        event.title
                      )
                    }
                    details={event.detail ? <Text muted>{event.detail}</Text> : null}
                  />
                ))}
              </Timeline.Root>
              {timeline.data.pagination.total_pages > 1 ? (
                <div className="mt-4 flex items-center justify-between text-sm text-text-secondary">
                  <span>
                    {t("pagination_showing", {
                      first: Math.max(timeline.data.pagination.total - timeline.data.pagination.page * timeline.data.pagination.per + 1, 1),
                      last: timeline.data.pagination.total - (timeline.data.pagination.page - 1) * timeline.data.pagination.per,
                      total: timeline.data.pagination.total
                    })}
                  </span>
                  <div className="flex gap-2">
                    {page > 1 ? (
                      <Button onClick={() => setPage((value) => value - 1)} size="sm" variant="secondary">
                        {t("pagination_previous")}
                      </Button>
                    ) : (
                      <span className={buttonClasses("secondary", "sm", "pointer-events-none text-text-muted opacity-60")}>{t("pagination_previous")}</span>
                    )}
                    {page < timeline.data.pagination.total_pages ? (
                      <Button onClick={() => setPage((value) => value + 1)} size="sm" variant="secondary">
                        {t("pagination_next")}
                      </Button>
                    ) : (
                      <span className={buttonClasses("secondary", "sm", "pointer-events-none text-text-muted opacity-60")}>{t("pagination_next")}</span>
                    )}
                  </div>
                </div>
              ) : null}
            </>
          ) : null}
        </div>
      ) : null}
    </Section.Root>
  )
}

export function AttachmentPreview({ attachments }: { attachments: JobAttachment[] }) {
  const { t } = useT("jobs")
  if (!attachments || attachments.length === 0) return null

  return (
    <Section.Root>
      <Section.Title>{t("section_attachments")}</Section.Title>
      <Section.Body className="grid gap-3 sm:grid-cols-2 lg:grid-cols-3" padding="md">
        {attachments.slice(0, 6).map((attachment) => (
          <AttachmentCard attachment={attachment} key={attachment.id} />
        ))}
      </Section.Body>
    </Section.Root>
  )
}

export function AttachmentCard({ attachment }: { attachment: JobAttachment }) {
  const { t } = useT("jobs")
  const title = attachment.title || attachment.filename || `Attachment #${attachment.id}`
  const [previewOpen, setPreviewOpen] = useState(false)
  const imagePreviewable = !!attachment.file_path && isImageContentType(attachment.content_type)
  const textPreviewable = !!attachment.content_path && isPreviewableTextContentType(attachment.content_type)
  const previewable = imagePreviewable || textPreviewable

  const fileContent = useQuery({
    queryKey: ["job_attachment_content", attachment.content_path],
    queryFn: () => fetchJobAttachmentContent(attachment.content_path!),
    enabled: previewOpen && textPreviewable
  })

  return (
    <article className={surfaceClasses("panel", "sm", "text-sm")}>
      <div className="font-medium text-text-primary">
        {previewable ? (
          <button className="text-left hover:underline" onClick={() => setPreviewOpen(true)} type="button">
            {title}
          </button>
        ) : attachment.file_path ? (
          <a className="hover:underline" href={attachment.file_path}>
            {title}
          </a>
        ) : (
          title
        )}
      </div>
      <Text as="div" className="mt-1" muted variant="caption">
        {attachment.content_type || attachment.attachment_type}
        {attachment.byte_size ? ` · ${formatBytes(attachment.byte_size)}` : ""}
      </Text>
      {previewOpen && imagePreviewable ? (
        <DocumentPreviewModal
          file={{
            title,
            rawUrl: attachment.file_path!,
            contentType: attachment.content_type
          }}
          onClose={() => setPreviewOpen(false)}
        />
      ) : null}
      {previewOpen && textPreviewable ? (
        <FilePreviewModal onClose={() => setPreviewOpen(false)} path={attachment.filename || title} query={fileContent} rawHref={attachment.file_path || "#"} />
      ) : null}
    </article>
  )
}

export function JobStateBadge({ state }: { state: string }) {
  const normalized = state.toLowerCase()
  const isFail = normalized.includes("fail") || normalized.includes("invalid") || normalized.includes("cancel")
  const isSuccess = normalized.includes("success") || normalized.includes("approved") || normalized.includes("merged") || normalized.includes("closed")
  const isActive = normalized.includes("running") || normalized.includes("queued")

  const colors = isFail
    ? "text-red-700 dark:text-red-300"
    : isSuccess
      ? "text-emerald-700 dark:text-emerald-300"
      : isActive
        ? "text-info"
        : "text-gray-600 dark:text-gray-300"

  const dotColors = isFail
    ? "bg-red-500 dark:bg-red-400"
    : isSuccess
      ? "bg-emerald-500 dark:bg-emerald-400"
      : isActive
        ? "bg-info"
        : "bg-gray-400 dark:bg-gray-500"

  return (
    <span className={`inline-flex items-center gap-1.5 text-sm font-semibold ${colors}`}>
      <span aria-hidden="true" className={`inline-block h-2.5 w-2.5 shrink-0 rounded-full ${dotColors} ${isActive ? "animate-pulse" : ""}`} />
      <span className="capitalize">{state.replaceAll("_", " ")}</span>
    </span>
  )
}

export function PendingJobTitle({ pending, title }: { pending: boolean; title: string }) {
  const { t } = useT("jobs")
  if (!pending) return <>{title}</>

  return (
    <span className="inline-flex min-w-0 items-center gap-2 italic text-text-secondary">
      <span aria-hidden="true" className="inline-block h-4 w-4 shrink-0 animate-spin rounded-full border-2 border-border border-t-text-secondary" />
      <span>{t("generating_title")}</span>
    </span>
  )
}

export function JobSourceLink({ payload, prefix }: { payload: JobDetailPayload; prefix: string }) {
  const { t } = useT("jobs")
  const label = jobSourceLabel(payload, t)
  // The origin's own plugin supplies the link; without one (plugin disabled or
  // uninstalled) the label still renders, just not as a link.
  if (payload.job.origin?.url) {
    return (
      <Link className="hover:underline" to={withRoutePrefix(payload.job.origin.url, prefix)}>
        {label}
      </Link>
    )
  }
  if (!payload.job.issue_url) return <span>{label}</span>

  return (
    <a className="hover:underline" href={payload.job.issue_url} rel="noopener" target="_blank">
      {label}
    </a>
  )
}

export function jobSourceLabel(payload: JobDetailPayload, t: ReturnType<typeof useT>["t"]) {
  if (payload.job.issue_number) return `#${payload.job.issue_number}`
  if (payload.job.kind === "direct") return t("source_label_direct")
  if (payload.job.kind === "cron") return t("source_label_scheduled")
  return jobSlug(payload.job.id)
}

export function DependencyLink({ dependency }: { dependency: JobDependency }) {
  const { t } = useT("jobs")
  const location = useLocation()
  const prefix = location.pathname.startsWith("/app-shell") ? "/app-shell" : ""
  const epicTarget = dependency.depends_on_epic
  const jobTarget = dependency.depends_on_job
  const label = dependencyLabel(dependency, t)

  if (epicTarget) {
    return (
      <Link className="text-brand underline hover:no-underline" to={withRoutePrefix(epicTarget.epic_path, prefix)}>
        {label}
      </Link>
    )
  }

  if (dependency.pending || !jobTarget) return <span>{label}</span>

  return <JobDependencyTargetReference target={jobTarget} />
}

export function JobDependencyTargetReference({ target }: { target: JobDependencyTarget }) {
  return (
    <span className="inline-flex items-center gap-2">
      <SlugHoverCard id={target.id} kind="job">
        <CopyableSlug className="text-xs" slug={jobSlug(target.id)} />
      </SlugHoverCard>
      <StatusPill state={target.summary_state} />
    </span>
  )
}

export function dependencyLabel(dependency: JobDependency, t: ReturnType<typeof useT>["t"]) {
  if (dependency.depends_on_epic) {
    const epic = dependency.depends_on_epic
    return `${epic.repository_slug} ${epic.display_number} — ${epic.title} (${epic.state.replace(/_/g, " ")})`
  }
  if (dependency.pending) {
    const slug = dependency.unresolved_slug || t("dependency_unresolved")
    return dependency.unresolved_ref_state === "orphaned" ? t("dependency_orphaned", { slug }) : slug
  }
  const target = dependency.depends_on_job
  if (!target) return dependency.unresolved_slug || t("dependency_missing")
  return jobSlug(target.id)
}
