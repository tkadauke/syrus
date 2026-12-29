import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useEffect, useState, type KeyboardEvent } from "react"
import { useLocation, useNavigate } from "react-router-dom"
import type {
  ChatJobStatusAction,
  ChatJobStatusBlocker,
  ChatJobStatusEpicItem,
  ChatJobStatusItem,
  ChatJobStatusJobItem,
  ChatJobStatusRestrictedJobItem,
  ChatJobStatusPendingProposal
} from "../api/chats"
import { confirmChatProposal, fetchChatJobStatus, rejectChatProposal } from "../api/chats"
import { useT } from "../hooks/useT"
import { CopyableSlug } from "../components/CopyableSlug"
import { Button } from "../components/Button"
import { Checkbox } from "../components/Checkbox"
import { RelativeTimestamp } from "../components/RelativeTimestamp"
import { SlugHoverCard } from "../components/SlugHoverCard"
import { WorkStatusIcon, WorkStatusPill, WorkStatusStripe } from "../components/WorkStatus"
import { resolveEpicStatus, resolveJobStatus, type WorkStatus } from "../lib/workStatus"
import { TONE_CHIP_CLASSES } from "../components/ui/Pill"
import { routePrefix, withRoutePrefix } from "../lib/routing"
import { errorMessage } from "../lib/errorMessage"

function BlockerBanner({ blocker, status }: { blocker: ChatJobStatusBlocker; status: WorkStatus }) {
  const { t } = useT("chat")
  return (
    <div className={`mt-1.5 flex items-center gap-1.5 rounded px-2 py-1 text-xs ${TONE_CHIP_CLASSES[status.tone]}`}>
      <WorkStatusIcon status={status} striped />
      {t(`job_status_blocker_${blocker.reason}`)}
    </div>
  )
}

function activateOnEnterOrSpace(event: KeyboardEvent<HTMLDivElement>, callback: () => void) {
  if (event.target !== event.currentTarget) return

  if (event.key === "Enter" || event.key === " ") {
    event.preventDefault()
    callback()
  }
}

function JobStatusCard({ job, onClick }: { job: ChatJobStatusJobItem; onClick: () => void }) {
  const { t } = useT("chat")
  const status = resolveJobStatus({
    ...job,
    summary_state: job.blocker?.reason,
    workflow: job.work_status ? undefined : job.active_workflow
  })
  const workflowStep = job.state === "closed" ? null : job.active_workflow?.step || job.workflow_step

  return (
    <div
      className="relative w-full cursor-pointer bg-surface py-2.5 pe-3 ps-4 text-left transition hover:bg-surface-subtle"
      onClick={onClick}
      onKeyDown={(event) => activateOnEnterOrSpace(event, onClick)}
      role="button"
      tabIndex={0}
    >
      <WorkStatusStripe status={status} />
      <div className="flex flex-wrap items-center justify-between gap-2">
        <div className="min-w-0 flex-[1_1_7rem]">
          <p className="truncate text-sm font-medium text-text-primary">{job.title || job.slug}</p>
          <div className="mt-0.5 flex flex-wrap items-center gap-2">
            <span onClick={(e) => e.stopPropagation()}>
              <SlugHoverCard kind="job" id={job.job_id}>
                <CopyableSlug slug={job.slug} className="text-xs" />
              </SlugHoverCard>
            </span>
            {workflowStep ? (
              <span className="truncate text-xs text-text-secondary">{t("job_status_step", { step: workflowStep.replaceAll("_", " ") })}</span>
            ) : null}
            {job.pr_number && job.pr_url ? (
              <a
                className="text-xs text-brand hover:underline dark:text-brand-emphasis"
                href={job.pr_url}
                onClick={(e) => e.stopPropagation()}
                rel="noreferrer"
                target="_blank"
              >
                {t("job_status_pr", { number: job.pr_number })}
              </a>
            ) : null}
          </div>
          {job.blocker && job.state !== "closed" ? <BlockerBanner blocker={job.blocker} status={status} /> : null}
        </div>
        <WorkStatusPill status={status} striped />
      </div>
    </div>
  )
}

function RestrictedJobStatusCard({ job: _job }: { job: ChatJobStatusRestrictedJobItem }) {
  const { t } = useT("chat")

  return (
    <div className="w-full border-l-4 border-l-neutral bg-surface px-3 py-2.5">
      <p className="text-sm font-medium text-text-secondary">{t("job_status_restricted_job")}</p>
    </div>
  )
}

function EpicSection({ epic, hideClosedJobs, onJobClick }: { epic: ChatJobStatusEpicItem; hideClosedJobs: boolean; onJobClick: (jobId: number) => void }) {
  const [expanded, setExpanded] = useState(true)
  const { t } = useT("chat")

  const status = resolveEpicStatus(epic)
  const { t: common } = useT("common")
  const visibleChildren = hideClosedJobs ? epic.children.filter((j) => j.kind === "restricted_job" || j.state !== "closed") : epic.children

  const ariaLabel = expanded
    ? t("job_status_collapse_epic", { title: epic.title || epic.slug })
    : t("job_status_expand_epic", { title: epic.title || epic.slug })

  return (
    <div className="rounded border border-border">
      <div
        aria-expanded={expanded}
        aria-label={ariaLabel}
        className="flex w-full items-center justify-between gap-2 px-3 py-2 text-left hover:bg-surface-subtle"
        onClick={() => setExpanded(!expanded)}
        onKeyDown={(event) => activateOnEnterOrSpace(event, () => setExpanded((value) => !value))}
        role="button"
        tabIndex={0}
      >
        <div className="flex min-w-0 items-center gap-2">
          <span className="shrink-0" onClick={(e) => e.stopPropagation()}>
            <SlugHoverCard kind="epic" id={epic.epic_id}>
              <CopyableSlug slug={epic.slug} className="text-xs font-medium" />
            </SlugHoverCard>
          </span>
          <span className="min-w-0 truncate text-sm font-medium text-text-primary">{epic.title}</span>
        </div>
        <div className="flex shrink-0 items-center gap-2">
          <span role="img" aria-label={common(status.labelKey)} title={common(status.labelKey)}>
            <WorkStatusIcon status={status} />
          </span>
          <span className="rounded-full bg-surface-subtle px-2 py-0.5 text-xs font-medium text-text-secondary">
            {t("job_status_epic_progress", { done: epic.progress.done, total: epic.progress.total })}
          </span>
          <svg
            aria-hidden="true"
            className={`h-4 w-4 shrink-0 text-text-secondary transition-transform ${expanded ? "rotate-180" : ""}`}
            fill="none"
            stroke="currentColor"
            strokeLinecap="round"
            strokeLinejoin="round"
            strokeWidth="2"
            viewBox="0 0 24 24"
          >
            <polyline points="6 9 12 15 18 9" />
          </svg>
        </div>
      </div>
      {expanded && visibleChildren.length > 0 ? (
        <div className="divide-y divide-border border-t border-border">
          {visibleChildren.map((job, index) =>
            job.kind === "restricted_job" ? (
              <RestrictedJobStatusCard job={job} key={`restricted-${job.updated_at}-${index}`} />
            ) : (
              <JobStatusCard key={job.job_id} job={job} onClick={() => onJobClick(job.job_id)} />
            )
          )}
        </div>
      ) : null}
    </div>
  )
}

function proposalKindLabel(proposal: ChatJobStatusPendingProposal, t: (key: string) => string): string {
  if (proposal.kind === "epic") return t("job_status_proposal_kind_epic")
  if (proposal.kind === "syrus_issue") return t("job_status_proposal_kind_syrus_issue")

  return t("job_status_proposal_kind_job")
}

type BulkProposalAction = "backlog" | "implement" | "reject"

function proposalActionPath(chatId: string | number, proposalId: number, action: "confirm" | "reject") {
  return `/api/v1/app/chats/${encodeURIComponent(String(chatId))}/proposals/${proposalId}/${action}`
}

function proposalsInConfirmationOrder(proposals: ChatJobStatusPendingProposal[]) {
  const selectedIds = new Set(proposals.map((proposal) => proposal.id))
  const remaining = new Map(proposals.map((proposal) => [proposal.id, proposal]))
  const ordered: ChatJobStatusPendingProposal[] = []

  while (remaining.size > 0) {
    const ready = proposals.filter((proposal) => {
      if (!remaining.has(proposal.id)) return false
      return (proposal.dependency_ids || []).every((dependencyId) => !selectedIds.has(dependencyId) || !remaining.has(dependencyId))
    })
    if (ready.length === 0) return proposals

    for (const proposal of ready) {
      ordered.push(proposal)
      remaining.delete(proposal.id)
    }
  }

  return ordered
}

function ExtensionAction({ action, chatId, includeRepository }: { action: ChatJobStatusAction; chatId: string | number; includeRepository: boolean }) {
  const namespace = action.label_i18n_key.includes(":") ? action.label_i18n_key.split(":", 1)[0] : "chat"
  const { i18n } = useT("chat")
  const [namespaceReady, setNamespaceReady] = useState(() => i18n.hasResourceBundle(i18n.language, namespace))

  useEffect(() => {
    let active = true
    setNamespaceReady(i18n.hasResourceBundle(i18n.language, namespace))
    void i18n.loadNamespaces(namespace).then(() => {
      if (active) setNamespaceReady(i18n.hasResourceBundle(i18n.language, namespace))
    })
    return () => {
      active = false
    }
  }, [i18n, i18n.language, namespace])

  if (!namespaceReady || !i18n.hasResourceBundle(i18n.language, namespace)) return null

  const label = i18n.t(action.label_i18n_key)

  return (
    <Button
      onClick={() =>
        window.dispatchEvent(
          new CustomEvent("syrus:tool-presentation", { detail: { chat_session_id: chatId, title: action.repository_label, path: action.path } })
        )
      }
      size="sm"
      variant="secondary"
    >
      {includeRepository ? `${label} · ${action.repository_label}` : label}
    </Button>
  )
}

function ProposedProposalsSection({
  chatId,
  proposals,
  onSelectMessage
}: {
  chatId: string | number
  proposals: ChatJobStatusPendingProposal[]
  onSelectMessage?: (messageId: number) => void
}) {
  const { t } = useT("chat")
  const queryClient = useQueryClient()
  const [selectedIds, setSelectedIds] = useState<Set<number>>(() => new Set())
  const selectedProposals = proposals.filter((proposal) => selectedIds.has(proposal.id))
  const allSelected = proposals.length > 0 && selectedProposals.length === proposals.length
  const bulkAction = useMutation({
    mutationFn: async (action: BulkProposalAction) => {
      let firstError: unknown = null
      const actionableProposals = action === "reject" ? selectedProposals : proposalsInConfirmationOrder(selectedProposals)
      for (const proposal of actionableProposals) {
        try {
          if (action === "reject") {
            await rejectChatProposal(proposalActionPath(chatId, proposal.id, "reject"))
          } else {
            await confirmChatProposal(proposalActionPath(chatId, proposal.id, "confirm"), {
              route_to_backlog: action === "backlog",
              start: proposal.kind === "epic" && action === "implement"
            })
          }
        } catch (error) {
          firstError ||= error
        }
      }
      if (firstError) throw firstError
    },
    onSettled: () => {
      void queryClient.invalidateQueries({ queryKey: ["chats", String(chatId)] })
    },
    onSuccess: () => setSelectedIds(new Set())
  })

  useEffect(() => {
    const availableIds = new Set(proposals.map((proposal) => proposal.id))
    setSelectedIds((current) => {
      const next = new Set([...current].filter((id) => availableIds.has(id)))
      return next.size === current.size ? current : next
    })
  }, [proposals])

  if (proposals.length === 0) return null

  function toggleProposal(id: number) {
    setSelectedIds((current) => {
      const next = new Set(current)
      if (next.has(id)) next.delete(id)
      else next.add(id)
      return next
    })
  }

  return (
    <div aria-label={t("job_status_proposed_title")} className="space-y-1.5">
      <div className="flex min-h-7 flex-wrap items-center justify-between gap-2">
        <div className="flex min-w-0 items-center gap-2 text-xs font-medium uppercase tracking-wide text-text-muted">
          <Checkbox
            aria-label={t("job_status_select_all_proposals")}
            checked={allSelected}
            disabled={bulkAction.isPending}
            onChange={() => setSelectedIds(allSelected ? new Set() : new Set(proposals.map((proposal) => proposal.id)))}
          />
          {t("job_status_proposed_title")}
        </div>
        {selectedProposals.length > 0 ? (
          <div className="ml-auto flex flex-wrap items-center justify-end gap-1" data-testid="proposal-bulk-actions">
            <Button disabled={bulkAction.isPending} onClick={() => bulkAction.mutate("backlog")} size="sm" variant="secondary">
              {t("proposal_route_backlog")}
            </Button>
            <Button disabled={bulkAction.isPending} onClick={() => bulkAction.mutate("implement")} size="sm">
              {t("proposal_route_implement")}
            </Button>
            <Button disabled={bulkAction.isPending} onClick={() => bulkAction.mutate("reject")} size="sm" variant="secondary">
              {t("job_status_reject_selected")}
            </Button>
          </div>
        ) : null}
      </div>
      {bulkAction.isError ? (
        <p className="text-xs text-danger-text" role="alert">
          {errorMessage(bulkAction.error, t("job_status_bulk_action_error"))}
        </p>
      ) : null}
      <div className="divide-y divide-border rounded border border-border">
        {proposals.map((proposal) => {
          const clickable = Boolean(onSelectMessage && proposal.anchor_message_id)
          const handleClick = clickable ? () => onSelectMessage?.(proposal.anchor_message_id as number) : undefined

          return (
            <div
              className={`flex w-full items-start gap-2 bg-surface px-3 py-2.5 text-left ${clickable ? "cursor-pointer transition hover:bg-surface-raised" : ""}`}
              key={`${proposal.kind}-${proposal.id}`}
              onClick={handleClick}
              onKeyDown={clickable ? (event) => activateOnEnterOrSpace(event, () => handleClick?.()) : undefined}
              role={clickable ? "button" : undefined}
              tabIndex={clickable ? 0 : undefined}
            >
              <Checkbox
                aria-label={t("job_status_select_proposal", { title: proposal.title })}
                checked={selectedIds.has(proposal.id)}
                className="mt-0.5"
                disabled={bulkAction.isPending}
                onChange={() => toggleProposal(proposal.id)}
                onClick={(event) => event.stopPropagation()}
              />
              <div className="min-w-0 flex-1">
                <div className="flex items-start justify-between gap-2">
                  <p className="min-w-0 flex-1 truncate text-sm font-medium text-text-primary">{proposal.title}</p>
                  <RelativeTimestamp className="shrink-0 text-xs text-text-muted" value={proposal.created_at} />
                </div>
                <div className="mt-0.5 flex items-center gap-2 text-xs text-text-muted">
                  <span className="rounded-full bg-surface-subtle px-2 py-0.5 font-medium text-text-secondary">{proposalKindLabel(proposal, t)}</span>
                  {proposal.kind === "epic" && proposal.active_children_count != null ? (
                    <span>{t("job_status_proposal_child_count", { count: proposal.active_children_count })}</span>
                  ) : null}
                </div>
              </div>
            </div>
          )
        })}
      </div>
    </div>
  )
}

export function ChatJobStatusPanel({ chatId, onSelectMessage }: { chatId: string | number; onSelectMessage?: (messageId: number) => void }) {
  const queryClient = useQueryClient()
  const { t } = useT("chat")
  const navigate = useNavigate()
  const location = useLocation()
  const prefix = routePrefix(location.pathname)
  const [hideClosedJobs, setHideClosedJobs] = useState(() => localStorage.getItem("chat_jobs_hide_closed") === "true")

  const { data, isLoading, isError } = useQuery({
    queryKey: ["chats", String(chatId), "job_status"],
    queryFn: () => fetchChatJobStatus(chatId),
    staleTime: 30_000
  })

  if (isLoading) {
    return <p className="text-sm text-text-secondary">{t("job_status_loading")}</p>
  }

  if (isError) {
    return <p className="text-sm text-danger-text">{t("job_status_error")}</p>
  }

  const pendingProposals = data?.pending_proposals ?? []
  const items: ChatJobStatusItem[] = data?.items ?? []
  const pipelineActions = data?.extensions?.actions ?? []

  if (items.length === 0 && pendingProposals.length === 0 && pipelineActions.length === 0) {
    return <p className="text-sm text-text-secondary">{t("job_status_empty")}</p>
  }

  const epics = items.filter((item): item is ChatJobStatusEpicItem => item.kind === "epic")
  const jobs = items.filter((item): item is ChatJobStatusJobItem | ChatJobStatusRestrictedJobItem => item.kind === "job" || item.kind === "restricted_job")

  const visibleEpics = hideClosedJobs ? epics.filter((epic) => epic.children.some((j) => j.kind === "restricted_job" || j.state !== "closed")) : epics

  const visibleJobs = hideClosedJobs ? jobs.filter((j) => j.kind === "restricted_job" || j.state !== "closed") : jobs

  const hasClosedItems =
    jobs.some((j) => j.kind === "job" && j.state === "closed") || epics.some((epic) => epic.children.some((j) => j.kind === "job" && j.state === "closed"))

  function navigateToJob(jobId: number) {
    navigate(withRoutePrefix(`/jobs/${jobId}`, prefix))
  }

  return (
    <div className="space-y-3">
      {pipelineActions.length ? (
        <div className="flex flex-wrap justify-end gap-2">
          {pipelineActions.map((action) => (
            <ExtensionAction action={action} chatId={chatId} includeRepository={pipelineActions.length > 1} key={action.id} />
          ))}
        </div>
      ) : null}
      <ProposedProposalsSection chatId={chatId} onSelectMessage={onSelectMessage} proposals={pendingProposals} />
      {hasClosedItems ? (
        <div className="flex justify-end">
          <button
            className="text-xs text-text-secondary hover:text-text-primary"
            onClick={() =>
              setHideClosedJobs((h) => {
                const next = !h
                localStorage.setItem("chat_jobs_hide_closed", String(next))
                return next
              })
            }
            type="button"
          >
            {hideClosedJobs ? t("job_status_show_closed") : t("job_status_hide_closed")}
          </button>
        </div>
      ) : null}
      {visibleEpics.map((epic) => (
        <EpicSection epic={epic} hideClosedJobs={hideClosedJobs} key={epic.epic_id} onJobClick={navigateToJob} />
      ))}
      {visibleJobs.length > 0 ? (
        <div className="divide-y divide-border rounded border border-border">
          {visibleJobs.map((job, index) =>
            job.kind === "restricted_job" ? (
              <RestrictedJobStatusCard job={job} key={`restricted-${job.updated_at}-${index}`} />
            ) : (
              <JobStatusCard job={job} key={job.job_id} onClick={() => navigateToJob(job.job_id)} />
            )
          )}
        </div>
      ) : null}
    </div>
  )
}
