import type { ChatQueryKey } from "./constants"
import { useMutation, useQuery, useQueryClient, type UseMutationResult } from "@tanstack/react-query"
import type { FormEvent, MouseEvent as ReactMouseEvent, ReactNode } from "react"
import { useCallback, useEffect, useState } from "react"
import { Link } from "react-router-dom"
import { createPortal } from "react-dom"
import {
  cancelPendingAction,
  confirmChatProposal,
  confirmPendingAction,
  decideAuthorizationItem,
  smartDecideAuthorizationItem,
  fetchChatMedia,
  fetchChatProposal,
  rejectChatProposal,
  rejectPendingAction,
  searchChatEpics,
  searchChatJobs,
  searchChatProposals,
  updateChatProposal,
  type ChatEpicDependencySearchResult,
  type ChatJobDependencySearchResult,
  type ChatMediaPayload,
  type ChatMessageItem,
  type ChatPendingAction,
  type ChatPendingActionGroup,
  type ChatPendingActionInline,
  type ChatPayload,
  type ChatPreviewPanel,
  type ChatProposal,
  type ChatProposalChild,
  type ChatProposalDependency,
  type ChatProposalDependencyRequirement,
  type ChatProposalMutationPayload,
  type ChatProposalSearchResult
} from "../../api/chats"
import { fetchBootstrap } from "../../api/bootstrap"
import { dispatchProposalUpdated, resolveChatJobStatusProposal } from "../../lib/appEvents"
import { mergeChatPayloadUpdate } from "../../lib/chatCache"
import { replaceProposalInMessages } from "./messageStreamItems"
import { CloseIcon } from "../../components/CloseIcon"
import { PermissionRulePreview } from "../../components/PermissionRulePreview"
import { PermissionDecisionSummary, permissionActionPhrase } from "../../components/PermissionDecisionSummary"
import { refreshApprovals } from "../../lib/refreshApprovals"
import { LinkedPermissionRule, SmartPermissionActions } from "../../components/SmartPermissionActions"
import type { SmartPermissionOption } from "../../api/permissionRequests"
import { Button } from "../../components/Button"
import { Select } from "../../components/Select"
import { Input } from "../../components/Input"
import { ConfirmDialog } from "../../components/ConfirmDialog"
import { ConfirmationCard } from "../../components/ConfirmationCard"
import { ToolApprovalDetails, type ToolApprovalActor } from "../../components/ToolApprovalDetails"
import { CopyableSlug } from "../../components/CopyableSlug"
import { DocumentPreviewModal } from "../../components/DocumentPreviewModal"
import { SlugHoverCard } from "../../components/SlugHoverCard"
import { ProposerAttribution } from "../../components/ProposerAttribution"
import { StartEpicButton } from "../../components/StartEpicButton"
import { Markdown } from "../../lib/Markdown"
import { linkifySlugs } from "../../lib/linkifySlugs"
import { useT } from "../../hooks/useT"
import { dependencyModeLabel, dependencyModes, initialJobDependencyPills, insertionText } from "./proposalDisplay"
import i18n from "../../i18n"
import { jobSlug } from "../jobDetail/formatting"
import { errorMessage } from "../../lib/errorMessage"
import { workerCapabilityEntries } from "../../lib/workerCapabilities"
import { appendSearch, primaryButton, secondaryButton, snapshotKindLabel, truncateSnapshotName, withRoutePrefix } from "./utils"
import {
  pendingActionBadgeLabel,
  pendingActionGroupTerminalLabel,
  pendingActionKey,
  pendingActionResourceTitle,
  pendingActionResourceUrl,
  pendingActionTerminalLabel
} from "./pendingActionDisplay"
import type { DependencyPill, EditableProposal } from "./proposalDisplay"
import { PencilIcon } from "./icons"
import { editableChildProposal, initialProposalDependencyPills, proposalConfirmAriaLabel, proposalConfirmLabel } from "./proposalDisplay"

// Proposal / pending-action cards extracted from Chat.tsx: the proposal card and
// its edit modal, dependency pickers/strips/links, materialized-result footer,
// child-proposal rows, and the pending-action card. ProposalCard and
// PendingActionCard are the entry points the message stream renders. Depends only
// on leaf modules and shared UI imports; unused header imports were pruned.

function PillList({ values }: { values: string[] }) {
  return (
    <div className="flex flex-wrap gap-1">
      {values.map((value) => (
        <span className="rounded bg-gray-100 px-2 py-0.5 font-mono dark:bg-gray-800" key={value}>
          {value}
        </span>
      ))}
    </div>
  )
}

function plannedExecutionCapabilitiesText(plannedExecution: ChatProposal["planned_execution"]) {
  const entries = workerCapabilityEntries(plannedExecution?.capabilities)
  if (entries.length === 0) return null

  const byDimension = new Map<string, string[]>()
  entries.forEach((entry) => {
    byDimension.set(entry.dimension, [...(byDimension.get(entry.dimension) || []), entry.value])
  })
  return Array.from(byDimension.entries())
    .map(([dimension, values]) => `${dimension}: ${values.join(", ")}`)
    .join(" · ")
}

export function ProposalEditModal({
  chatId,
  proposal,
  search,
  queryKey,
  onClose,
  onNotice
}: {
  chatId: string | number
  proposal: EditableProposal
  search: string
  queryKey: ChatQueryKey
  onClose: () => void
  onNotice: (message: string | null) => void
}) {
  const { t } = useT("chat")
  const queryClient = useQueryClient()
  const [title, setTitle] = useState(proposal.title)
  const [body, setBody] = useState(proposal.body)
  const [activeTab, setActiveTab] = useState<"edit" | "preview">("edit")
  const [proposalDeps, setProposalDeps] = useState<DependencyPill[]>(initialProposalDependencyPills(proposal))
  const [jobDeps, setJobDeps] = useState<DependencyPill[]>(initialJobDependencyPills(proposal))
  const [epicDeps, setEpicDeps] = useState<DependencyPill[]>((proposal.depends_on_epic_ids || []).map((id) => ({ key: String(id), label: `EPIC-${id}` })))
  const [targetEpicId, setTargetEpicId] = useState<number | null>(proposal.target_epic_id ?? null)
  const [mediaIds, setMediaIds] = useState<string[]>(proposal.media_ids || [])
  const [routeToBacklog, setRouteToBacklog] = useState(Boolean(proposal.route_to_backlog))
  const [proposalQuery, setProposalQuery] = useState("")
  const [jobQuery, setJobQuery] = useState("")
  const [epicQuery, setEpicQuery] = useState("")
  const [proposalResults, setProposalResults] = useState<ChatProposalSearchResult[]>([])
  const [jobResults, setJobResults] = useState<ChatJobDependencySearchResult[]>([])
  const [epicResults, setEpicResults] = useState<ChatEpicDependencySearchResult[]>([])
  const [confirmDiscardOpen, setConfirmDiscardOpen] = useState(false)
  const payload = queryClient.getQueryData<ChatPayload>(queryKey)
  const media = useQuery({
    queryKey: ["chat_media", String(chatId)],
    queryFn: () => fetchChatMedia(chatId),
    enabled: String(chatId).length > 0
  })
  const availableMediaItems = proposalMediaItems(
    availableProposalMediaRefs(media.data, payload?.preview_panels || []),
    media.data,
    payload?.preview_panels || []
  )
  const searchProposals = useCallback(
    (query: string, signal: AbortSignal) => searchChatProposals(chatId, query, proposal.id, { signal }),
    [chatId, proposal.id]
  )
  const searchJobs = useCallback((query: string, signal: AbortSignal) => searchChatJobs(query, { signal }), [])
  const searchEpics = useCallback((query: string, signal: AbortSignal) => searchChatEpics(query, { signal }), [])
  const hasChanges =
    title !== proposal.title ||
    body !== proposal.body ||
    JSON.stringify(proposalDeps) !== JSON.stringify(initialProposalDependencyPills(proposal)) ||
    JSON.stringify(jobDeps) !== JSON.stringify(initialJobDependencyPills(proposal)) ||
    !sameValues(
      epicDeps.map((dep) => dep.key),
      (proposal.depends_on_epic_ids || []).map(String)
    ) ||
    !sameValues(mediaIds, proposal.media_ids || []) ||
    routeToBacklog !== Boolean(proposal.route_to_backlog) ||
    targetEpicId !== (proposal.target_epic_id ?? null)
  const canRouteToBacklog = proposalSupportsBacklogRoute(proposal)

  useEffect(() => {
    function onKeyDown(event: KeyboardEvent) {
      if (event.key !== "Escape" || confirmDiscardOpen) return
      event.preventDefault()
      if (hasChanges) {
        setConfirmDiscardOpen(true)
      } else {
        onClose()
      }
    }

    document.addEventListener("keydown", onKeyDown)
    return () => document.removeEventListener("keydown", onKeyDown)
  }, [confirmDiscardOpen, hasChanges, onClose])

  const save = useMutation({
    mutationFn: () =>
      updateChatProposal(appendSearch(proposal.app_update_path, search), {
        title: title.trim(),
        body,
        dependency_slugs: proposalDeps.map((dep) => dep.key),
        depends_on_job_ids: jobDeps.map((dep) => Number(dep.key)).filter((id) => Number.isFinite(id)),
        dependency_requirements: [...jobDeps, ...proposalDeps].flatMap((dep) => dep.requirement || []),
        depends_on_epic_ids: epicDeps.map((dep) => Number(dep.key)).filter((id) => Number.isFinite(id)),
        media_ids: mediaIds,
        target_epic_id: targetEpicId,
        ...(canRouteToBacklog ? { route_to_backlog: routeToBacklog } : {})
      }),
    onSuccess: (updated) => {
      mergeChatPayloadUpdate(queryClient, queryKey, updated)
      const card = updated.parent_proposal || updated.proposal
      if (card) {
        queryClient.setQueryData<ChatPayload>(queryKey, (current) => current && { ...current, messages: replaceProposalInMessages(current.messages, card) })
        dispatchProposalUpdated(queryKey[1], card)
      }
      onNotice(updated.message || t("proposal_updated"))
      onClose()
    }
  })

  useDebouncedDependencySearch(proposalQuery, searchProposals, setProposalResults)
  useDebouncedDependencySearch(jobQuery, searchJobs, setJobResults)
  useDebouncedDependencySearch(epicQuery, searchEpics, setEpicResults)

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (title.trim().length === 0) return
    save.mutate()
  }

  return createPortal(
    <div className="fixed inset-0 z-50 flex items-center justify-center bg-black/40 px-3 py-6">
      <div
        className="max-h-full w-full max-w-5xl overflow-y-auto rounded-lg bg-white shadow-xl dark:bg-gray-950"
        role="dialog"
        aria-modal="true"
        aria-labelledby="proposal-edit-title"
      >
        <form onSubmit={submit}>
          <div className="flex items-center justify-between border-b border-gray-200 px-5 py-4 dark:border-gray-800">
            <div>
              <h2 className="text-base font-semibold text-gray-900 dark:text-gray-100" id="proposal-edit-title">
                {t("edit_proposal")}
              </h2>
              <p className="mt-0.5 font-mono text-xs text-gray-500 dark:text-gray-400">{proposal.slug}</p>
            </div>
            <button
              className="rounded p-1 text-gray-500 hover:bg-gray-100 hover:text-gray-700 dark:text-gray-400 dark:hover:bg-gray-800 dark:hover:text-gray-200"
              onClick={onClose}
              type="button"
              aria-label={t("aria_close_proposal_editor")}
            >
              <CloseIcon className="h-4 w-4" />
            </button>
          </div>
          <div className="space-y-5 px-5 py-4">
            <label className="block text-sm font-medium text-gray-700 dark:text-gray-200">
              Title
              <Input className="mt-1" onChange={(event) => setTitle(event.target.value)} required type="text" value={title} />
            </label>
            <div>
              <div className="mb-2 flex gap-2 sm:hidden">
                {(["edit", "preview"] as const).map((tab) => (
                  <button
                    className={`rounded border px-3 py-1 text-sm ${activeTab === tab ? "border-brand/30 bg-brand/10 text-brand" : "border-gray-300 text-gray-600 dark:border-gray-700 dark:text-gray-300"}`}
                    key={tab}
                    onClick={() => setActiveTab(tab)}
                    type="button"
                  >
                    {tab === "edit" ? "Edit" : "Preview"}
                  </button>
                ))}
              </div>
              <div className="grid gap-3 sm:grid-cols-2">
                <label className={`${activeTab === "preview" ? "hidden sm:block" : "block"} text-sm font-medium text-gray-700 dark:text-gray-200`}>
                  Body
                  <textarea
                    className="mt-1 h-72 w-full resize-y rounded border border-gray-300 bg-white px-3 py-2 font-mono text-sm text-gray-900 focus:border-brand focus:outline-none focus:ring-1 focus:ring-brand dark:border-gray-700 dark:bg-gray-900 dark:text-gray-100"
                    onChange={(event) => setBody(event.target.value)}
                    value={body}
                  />
                </label>
                <div className={`${activeTab === "edit" ? "hidden sm:block" : "block"}`}>
                  <div className="text-sm font-medium text-gray-700 dark:text-gray-200">Preview</div>
                  <div className="mt-1 h-72 overflow-y-auto rounded border border-gray-200 bg-gray-50 px-3 py-2 dark:border-gray-800 dark:bg-gray-900">
                    <Markdown className="chat-prose text-sm text-gray-800 dark:text-gray-100" text={body} />
                  </div>
                </div>
              </div>
            </div>
            {proposal.target_epic_id != null ? (
              <div>
                <div className="text-sm font-medium text-gray-700 dark:text-gray-200">{t("target_epic")}</div>
                <div className="mt-1">
                  {targetEpicId != null ? (
                    <span className="inline-flex max-w-full items-center gap-1 rounded border border-gray-200 bg-gray-50 px-2 py-1 text-xs text-gray-700 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-200">
                      <span className="min-w-0 truncate font-medium">{proposal.target_epic_label}</span>
                      <button
                        className="ml-1 rounded text-gray-400 hover:text-red-600 dark:hover:text-red-300"
                        onClick={() => setTargetEpicId(null)}
                        type="button"
                        aria-label={t("aria_remove_target_epic")}
                      >
                        <CloseIcon className="h-3 w-3" />
                      </button>
                    </span>
                  ) : (
                    <span className="text-xs text-gray-500 dark:text-gray-400">{t("none")}</span>
                  )}
                </div>
              </div>
            ) : null}
            {canRouteToBacklog ? (
              <fieldset>
                <legend className="text-sm font-medium text-gray-700 dark:text-gray-200">Route</legend>
                <div className="mt-2 grid gap-2 sm:grid-cols-2">
                  <label
                    className={`flex cursor-pointer items-start gap-3 rounded border px-3 py-2 text-sm ${!routeToBacklog ? "border-brand/30 bg-brand/10 text-brand" : "border-gray-200 text-gray-700 dark:border-gray-700 dark:text-gray-200"}`}
                  >
                    <Input
                      checked={!routeToBacklog}
                      className="mt-1"
                      fullWidth={false}
                      name="proposal-route"
                      onChange={() => setRouteToBacklog(false)}
                      type="radio"
                    />
                    <span>
                      <span className="block font-medium">Start normally</span>
                      <span className="block text-xs text-gray-500 dark:text-gray-400">Confirming creates and admits the Job to the usual start path.</span>
                    </span>
                  </label>
                  <label
                    className={`flex cursor-pointer items-start gap-3 rounded border px-3 py-2 text-sm ${routeToBacklog ? "border-brand/30 bg-brand/10 text-brand" : "border-gray-200 text-gray-700 dark:border-gray-700 dark:text-gray-200"}`}
                  >
                    <Input
                      checked={routeToBacklog}
                      className="mt-1"
                      fullWidth={false}
                      name="proposal-route"
                      onChange={() => setRouteToBacklog(true)}
                      type="radio"
                    />
                    <span>
                      <span className="block font-medium">Backlog</span>
                      <span className="block text-xs text-gray-500 dark:text-gray-400">Confirming creates the Job without launching an initial workflow.</span>
                    </span>
                  </label>
                </div>
              </fieldset>
            ) : null}
            <div className="grid gap-4 lg:grid-cols-3">
              <DependencyPicker
                label={t("proposal_dependencies")}
                placeholder={t("ph_search_proposals")}
                query={proposalQuery}
                results={proposalResults.map((result) => ({
                  key: result.slug,
                  label: result.slug,
                  detail: result.title,
                  requirement: result.job_target ? { proposal_slug: result.slug, satisfaction_mode: "success" } : undefined
                }))}
                selected={proposalDeps}
                setQuery={setProposalQuery}
                setSelected={setProposalDeps}
              />
              <DependencyPicker
                label={t("job_dependencies")}
                placeholder={t("ph_search_jobs")}
                query={jobQuery}
                results={jobResults.map((result) => ({
                  key: String(result.id),
                  label: jobSlug(result.id),
                  detail: result.issue_title || result.title || "",
                  requirement: { job_id: result.id, satisfaction_mode: "success" }
                }))}
                selected={jobDeps}
                setQuery={setJobQuery}
                setSelected={setJobDeps}
              />
              <DependencyPicker
                label={t("epic_dependencies")}
                placeholder={t("ph_search_epics")}
                query={epicQuery}
                results={epicResults.map((result) => ({ key: String(result.id), label: result.display_number || `EPIC-${result.id}`, detail: result.title }))}
                selected={epicDeps}
                setQuery={setEpicQuery}
                setSelected={setEpicDeps}
              />
            </div>
            <ProposalMediaPicker availableItems={availableMediaItems} loading={media.isPending} selectedRefs={mediaIds} setSelectedRefs={setMediaIds} />
            {save.isError ? (
              <div
                role="alert"
                className="rounded border border-red-200 bg-red-50 px-3 py-2 text-sm text-red-800 dark:border-red-900 dark:bg-red-950 dark:text-red-200"
              >
                {errorMessage(save.error, t("proposal_update_failed"))}
              </div>
            ) : null}
          </div>
          <div className="flex justify-end gap-2 border-t border-gray-200 px-5 py-4 dark:border-gray-800">
            <button className={secondaryButton()} onClick={onClose} type="button">
              {t("cancel")}
            </button>
            <button className={primaryButton()} disabled={save.isPending || title.trim().length === 0} type="submit">
              {t("save")}
            </button>
          </div>
        </form>
      </div>
      <ConfirmDialog
        cancelLabel={t("keep_editing")}
        confirmLabel={t("discard_changes")}
        destructive
        message={t("discard_proposal_changes_prompt")}
        onCancel={() => setConfirmDiscardOpen(false)}
        onConfirm={onClose}
        open={confirmDiscardOpen}
      />
    </div>,
    document.body
  )
}

function sameValues(first: string[], second: string[]) {
  if (first.length !== second.length) return false
  return first.every((value, index) => value === second[index])
}

// "job" and "syrus_issue" proposals both materialize a direct Job on confirm
// (ChatJobStatusQuery::JOB_PROPOSAL_KINDS mirrors this on the backend); only
// "github_issue" files to GitHub instead of creating a Job immediately.
function proposalCreatesJob(proposal: Pick<ChatProposal, "kind"> & { materialized?: ChatProposal["materialized"] }) {
  return proposal.kind === "job" || proposal.kind === "syrus_issue" || proposal.materialized?.kind === "job"
}

function proposalBacksJobsTab(proposal: Pick<ChatProposal, "kind"> & { materialized?: ChatProposal["materialized"] }) {
  return proposalCreatesJob(proposal) || proposal.kind === "epic" || proposal.materialized?.kind === "epic"
}

function proposalSupportsBacklogRoute(proposal: Pick<ChatProposal, "kind" | "epic_bundle"> | EditableProposal) {
  return proposal.epic_bundle || proposalCreatesJob(proposal)
}

function DependencyPicker({
  label,
  placeholder,
  query,
  results,
  selected,
  setQuery,
  setSelected
}: {
  label: string
  placeholder: string
  query: string
  results: DependencyPill[]
  selected: DependencyPill[]
  setQuery: (query: string) => void
  setSelected: (selected: DependencyPill[]) => void
}) {
  const { t } = useT("chat")
  const selectedKeys = new Set(selected.map((item) => item.key))
  const availableResults = results.filter((item) => !selectedKeys.has(item.key))
  return (
    <div>
      <label className="block text-sm font-medium text-gray-700 dark:text-gray-200">
        {label}
        <Input className="mt-1" onChange={(event) => setQuery(event.target.value)} placeholder={placeholder} type="text" value={query} />
      </label>
      {availableResults.length > 0 ? (
        <div className="mt-1 max-h-36 overflow-y-auto rounded border border-gray-200 bg-white shadow-sm dark:border-gray-800 dark:bg-gray-900">
          {availableResults.map((result) => (
            <button
              className="block w-full px-3 py-2 text-left text-sm hover:bg-brand/10"
              key={result.key}
              onClick={() => {
                setSelected([...selected, result])
                setQuery("")
              }}
              type="button"
            >
              <span className="font-medium text-gray-900 dark:text-gray-100">{result.label}</span>
              {result.detail ? <span className="ml-2 text-gray-500 dark:text-gray-400">{result.detail}</span> : null}
            </button>
          ))}
        </div>
      ) : null}
      <div className="mt-2 flex flex-wrap gap-2">
        {selected.map((item) => (
          <div
            className="w-full min-w-0 space-y-2 rounded border border-border bg-surface-raised p-2 text-xs text-text-primary [overflow-wrap:anywhere]"
            key={item.key}
          >
            <div className="flex items-center gap-1">
              <span className="min-w-0 truncate font-medium">{item.label}</span>
              {item.detail ? <span className="min-w-0 truncate text-gray-500 dark:text-gray-400">{item.detail}</span> : null}
              <button
                className="ml-1 rounded text-gray-400 hover:text-red-600 dark:hover:text-red-300"
                onClick={() => setSelected(selected.filter((selectedItem) => selectedItem.key !== item.key))}
                type="button"
                aria-label={t("proposal_remove_dependency", { target: item.label })}
              >
                <CloseIcon className="h-3 w-3" />
              </button>
            </div>
            {item.requirement && (
              <RequirementFields
                label={item.label}
                requirement={item.requirement}
                onChange={(requirement) => setSelected(selected.map((dep) => (dep === item ? { ...dep, requirement } : dep)))}
              />
            )}
          </div>
        ))}
      </div>
    </div>
  )
}

function useDebouncedDependencySearch<T>(query: string, searcher: (query: string, signal: AbortSignal) => Promise<T[]>, setResults: (results: T[]) => void) {
  useEffect(() => {
    const trimmed = query.trim()
    if (trimmed.length === 0) {
      setResults([])
      return
    }

    const controller = new AbortController()
    const timer = window.setTimeout(() => {
      searcher(trimmed, controller.signal)
        .then(setResults)
        .catch((error) => {
          if (error.name !== "AbortError") setResults([])
        })
    }, 200)

    return () => {
      window.clearTimeout(timer)
      controller.abort()
    }
  }, [query, searcher, setResults])
}

type ProposalActionInput = { action: "confirm" | "reject"; path: string; start?: boolean; routeToBacklog?: boolean }

function proposalActionButton(tone: "primary" | "secondary") {
  const shared =
    "flex h-11 min-w-0 flex-1 items-center justify-center rounded px-2 text-xs font-medium whitespace-nowrap disabled:opacity-60 sm:flex-none sm:px-3 sm:text-sm"
  if (tone === "primary") {
    return `${shared} bg-brand text-on-brand hover:opacity-90`
  }

  return `${shared} border border-gray-300 bg-white text-gray-700 hover:bg-gray-50 disabled:text-gray-300 dark:border-gray-600 dark:bg-gray-900 dark:text-gray-200 dark:hover:bg-gray-800 dark:disabled:text-gray-600`
}

function confirmedJobCount(proposal: ChatProposal) {
  return proposal.epic_bundle ? Math.max(1, proposal.active_children_count ?? proposal.children?.length ?? 0) : 1
}

export function ProposalCard({
  review,
  proposal,
  prefix,
  queryKey,
  onNotice,
  onSelectWorkspaceTab
}: {
  review?: { token: string; reject: boolean }
  proposal: ChatProposal
  prefix: string
  queryKey: ChatQueryKey
  onNotice: (message: string | null) => void
  onSelectWorkspaceTab?: (confirmedJobCount: number) => void
}) {
  const { t } = useT("chat")
  const actionableProposal = proposalWithActionPaths(proposal, queryKey[1])
  const queryClient = useQueryClient()
  const search = review ? "?action_review=" + encodeURIComponent(review.token) : queryKey[2]
  const [editingProposal, setEditingProposal] = useState<EditableProposal | null>(null)
  const childJobCount = proposal.children?.length || 0
  const bootstrap = useQuery({ queryKey: ["bootstrap"], queryFn: fetchBootstrap })
  const media = useQuery({
    queryKey: ["chat_media", String(queryKey[1])],
    queryFn: () => fetchChatMedia(queryKey[1]),
    enabled: proposalHasMedia(proposal)
  })
  const payload = queryClient.getQueryData<ChatPayload>(queryKey)
  const currentUser = bootstrap.data?.current_user
  const showConfirmAndStart = proposal.epic_bundle && (currentUser?.role === "developer" || currentUser?.admin === true)
  const showDirectRouteActions = proposalSupportsBacklogRoute(proposal)
  const proposalAction = useMutation({
    mutationFn: (input: ProposalActionInput) => {
      const path = appendSearch(input.path, search)
      return input.action === "confirm" ? confirmChatProposal(path, { start: input.start, route_to_backlog: input.routeToBacklog }) : rejectChatProposal(path)
    },
    onSuccess: (updated, variables) => {
      const confirmedProposal = isChatPayload(updated) ? proposal : updated.proposal || proposal
      const shouldRevealJobsTab = variables.action === "confirm" && proposalBacksJobsTab(confirmedProposal)

      queryClient.setQueryData(queryKey, (current: ChatPayload | undefined) => {
        const next = applyProposalActionResult(current, updated, queryKey[1])
        // The confirm response doesn't carry updated chat.confirmed_proposal_count
        // (the real count only arrives via a later, separate refetch), so without
        // this the "jobs" tab may disappear once the pending-proposal count drops.
        if (!next || !shouldRevealJobsTab || (next.chat.confirmed_proposal_count ?? 0) > 0 || (next.chat.linked_direct_job_count ?? 0) > 0) return next
        return { ...next, chat: { ...next.chat, confirmed_proposal_count: (next.chat.confirmed_proposal_count ?? 0) + 1 } }
      })
      resolveChatJobStatusProposal(queryClient, queryKey[1], confirmedProposal.id)
      onNotice(updated.message || null)

      // Only badges the Jobs tab (the workspace owner never selects it for us).
      if (shouldRevealJobsTab) onSelectWorkspaceTab?.(confirmedJobCount(confirmedProposal))
    }
  })

  return (
    <>
      <ConfirmationCard
        muted={proposal.resolved}
        proposalCard
        header={
          <>
            <div className="flex items-start justify-between gap-3">
              <div className="flex flex-wrap items-center gap-2">
                <span className="rounded bg-indigo-50 px-2 py-0.5 text-xs font-medium text-indigo-700 dark:bg-indigo-950 dark:text-indigo-200">
                  {proposal.epic_bundle ? t("epic") : proposal.kind_label || humanizeProposalValue(proposal.kind)}
                </span>
                {proposal.proposed ? null : (
                  <span
                    className="rounded bg-gray-100 px-2 py-0.5 text-xs font-medium text-gray-600 dark:bg-gray-800 dark:text-gray-300"
                    data-testid="proposal-state-pill"
                  >
                    {proposal.state_label || humanizeProposalValue(proposal.state)}
                  </span>
                )}
                {proposal.epic_bundle ? (
                  <span className="rounded bg-gray-100 px-2 py-0.5 text-xs font-medium text-gray-600 dark:bg-gray-800 dark:text-gray-300">
                    {proposal.active_children_count || 0} child Jobs
                  </span>
                ) : null}
              </div>
              {proposal.proposed && !review ? (
                <ProposalEditButton label={`Edit ${proposal.slug}`} onClick={() => setEditingProposal(actionableProposal)} />
              ) : null}
            </div>
            <div className="mt-2 flex flex-wrap items-center gap-x-3 gap-y-1">
              <CopyableSlug className="text-xs text-gray-500 dark:text-gray-400" slug={proposal.slug} />
              <ProposerAttribution label={(values) => t("proposal_authored_by", values)} proposer={proposal.proposer} testId="proposal-proposer" />
              <ProposalDependencyStrip
                className="min-w-0 flex-auto"
                dependencies={proposal.dependencies}
                hasDependencies={proposal.has_dependencies}
                prefix={prefix}
                requirements={proposal.dependency_requirements || []}
              />
            </div>
            <h3 className="mt-2 min-w-0 break-words text-base font-semibold text-gray-900 dark:text-gray-100">{proposal.title}</h3>
          </>
        }
        body={
          <>
            <ProposalBody body={proposal.body} bodyPath={proposal.body_path} className="chat-prose text-sm text-gray-800 dark:text-gray-100" />
            {proposal.epic_bundle ? (
              <ProposalChildren
                children={proposal.children || []}
                chatId={queryKey[1]}
                media={media.data}
                parentProposed={proposal.proposed && !review}
                mutation={proposalAction}
                prefix={prefix}
                previewPanels={payload?.preview_panels || []}
                onEdit={(child) => setEditingProposal(editableChildProposal(proposalChildWithActionPaths(child, queryKey[1])))}
              />
            ) : (
              <ProposalMeta proposal={proposal} />
            )}
          </>
        }
        footer={
          <>
            <ProposalResultFooter proposal={proposal} prefix={prefix} onNotice={onNotice} />
            <ProposalMediaTiles media={media.data} mediaIds={proposal.media_ids || []} previewPanels={payload?.preview_panels || []} />
            {proposal.proposed ? (
              <div className="mt-4 flex flex-nowrap gap-2 overflow-hidden" data-testid="proposal-action-footer">
                {review?.reject ? null : showDirectRouteActions ? (
                  <>
                    <button
                      aria-label={t("aria_confirm_proposal_to_backlog")}
                      className={proposalActionButton("secondary")}
                      disabled={proposalAction.isPending}
                      onClick={() => proposalAction.mutate({ action: "confirm", path: actionableProposal.app_confirm_path, routeToBacklog: true })}
                      title={t("aria_confirm_proposal_to_backlog")}
                      type="button"
                    >
                      {t("proposal_route_backlog")}
                    </button>
                    <button
                      aria-label={proposal.investigation ? t("aria_confirm_proposal_and_investigate") : t("aria_confirm_proposal_and_implement")}
                      className={proposalActionButton("primary")}
                      disabled={proposalAction.isPending}
                      onClick={() =>
                        proposalAction.mutate({
                          action: "confirm",
                          path: actionableProposal.app_confirm_path,
                          routeToBacklog: false,
                          start: proposal.epic_bundle
                        })
                      }
                      title={proposal.investigation ? t("aria_confirm_proposal_and_investigate") : t("aria_confirm_proposal_and_implement")}
                      type="button"
                    >
                      {proposal.investigation ? t("proposal_route_investigate") : t("proposal_route_implement")}
                    </button>
                  </>
                ) : (
                  <button
                    aria-label={proposalConfirmAriaLabel(proposal, childJobCount)}
                    className={proposalActionButton(showConfirmAndStart ? "secondary" : "primary")}
                    disabled={proposalAction.isPending}
                    onClick={() => proposalAction.mutate({ action: "confirm", path: actionableProposal.app_confirm_path })}
                    title={proposalConfirmAriaLabel(proposal, childJobCount)}
                    type="button"
                  >
                    {proposalConfirmLabel(proposal, childJobCount)}
                  </button>
                )}
                {!review?.reject && showConfirmAndStart && !showDirectRouteActions ? (
                  <button
                    aria-label={t("create_epic_and_start")}
                    className={proposalActionButton("primary")}
                    disabled={proposalAction.isPending}
                    onClick={() => proposalAction.mutate({ action: "confirm", path: actionableProposal.app_confirm_path, start: true })}
                    title={t("create_epic_and_start")}
                    type="button"
                  >
                    {t("proposal_route_implement")}
                  </button>
                ) : null}
                {!review || review.reject ? (
                  <button
                    aria-label="Reject proposal"
                    className={proposalActionButton("secondary")}
                    disabled={proposalAction.isPending}
                    onClick={() => proposalAction.mutate({ action: "reject", path: actionableProposal.app_reject_path })}
                    title="Reject proposal"
                    type="button"
                  >
                    {t("reject")}
                  </button>
                ) : null}
                {proposalAction.isError ? (
                  <div className="basis-full text-xs text-red-700 dark:text-red-300">{errorMessage(proposalAction.error, t("proposal_command_failed"))}</div>
                ) : null}
              </div>
            ) : null}
          </>
        }
      />
      {editingProposal ? (
        <ProposalEditModal
          chatId={queryKey[1]}
          proposal={editingProposal}
          search={search}
          queryKey={queryKey}
          onClose={() => setEditingProposal(null)}
          onNotice={onNotice}
        />
      ) : null}
    </>
  )
}

function humanizeProposalValue(value: string) {
  return value.replaceAll("_", " ").replace(/^./, (character) => character.toUpperCase())
}

function proposalWithActionPaths(proposal: ChatProposal, chatId: string | number): ChatProposal {
  const base = `/api/v1/app/chats/${chatId}/proposals/${proposal.id}`
  return { ...proposal, app_update_path: base, app_confirm_path: `${base}/confirm`, app_reject_path: `${base}/reject` }
}

function proposalChildWithActionPaths(child: ChatProposalChild, chatId: string | number): ChatProposalChild {
  const base = `/api/v1/app/chats/${chatId}/proposals/${child.id}`
  return { ...child, app_update_path: base, app_reject_path: `${base}/reject` }
}

function ProposalBody({ body, bodyPath, className }: { body?: string; bodyPath?: string; className: string }) {
  const { t } = useT("chat")
  const [expanded, setExpanded] = useState(false)
  const proposal = useQuery({ queryKey: ["chat_proposal_body", bodyPath], queryFn: () => fetchChatProposal(bodyPath!), enabled: expanded && !!bodyPath })
  if (body != null) return <Markdown className={className} text={body} />
  if (!bodyPath) return null
  if (!expanded) {
    return (
      <button className="text-sm font-medium text-brand hover:underline" onClick={() => setExpanded(true)} type="button">
        {t("proposal_show_body")}
      </button>
    )
  }
  if (proposal.isPending) return <div className="text-sm text-text-muted">{t("loading")}</div>
  if (proposal.isError) return <div className="text-sm text-danger">{t("proposal_body_load_failed")}</div>
  return <Markdown className={className} text={proposal.data.proposal.body} />
}

function applyProposalActionResult(current: ChatPayload | undefined, updated: ChatPayload | ChatProposalMutationPayload, chatId: string | number) {
  if (isChatPayload(updated)) return updated
  if (!current) return current

  const proposal = updated.proposal || null
  if (proposal) dispatchProposalUpdated(chatId, proposal)
  const messages = proposal ? replaceProposalInMessages(current.messages, proposal) : current.messages
  return {
    ...current,
    messages: appendMissingMessages(messages, updated.messages || []),
    pending_proposal_count: updated.pending_proposal_count ?? current.pending_proposal_count
  }
}

function isChatPayload(payload: ChatPayload | ChatProposalMutationPayload): payload is ChatPayload {
  return "chat" in payload && Array.isArray(payload.messages)
}

function appendMissingMessages(messages: ChatMessageItem[], additions: ChatMessageItem[]) {
  if (additions.length === 0) return messages

  const seen = new Set(messages.map((message) => message.id))
  const missing = additions.filter((message) => !seen.has(message.id))
  return missing.length > 0 ? [...messages, ...missing] : messages
}

function ProposalEditButton({ label, onClick }: { label: string; onClick: (event: ReactMouseEvent<HTMLButtonElement>) => void }) {
  return (
    <button
      className="shrink-0 rounded border border-gray-200 p-1.5 text-gray-500 hover:border-brand/30 hover:bg-brand/10 hover:text-brand dark:border-gray-700 dark:text-gray-400"
      onClick={onClick}
      type="button"
      aria-label={label}
    >
      <PencilIcon className="h-4 w-4" />
    </button>
  )
}

function proposalHasMedia(proposal: ChatProposal) {
  return (proposal.media_ids || []).length > 0 || (proposal.children || []).some((child) => (child.media_ids || []).length > 0)
}

type ProposalMediaKind = "snapshot" | "chat_image" | "preview_panel_version"

type ProposalMediaItem = {
  ref: string
  kind: ProposalMediaKind
  label: string
  detail: string
  imageUrl?: string | null
  contentType?: string | null
}

function ProposalMediaTiles({ media, mediaIds, previewPanels }: { media?: ChatMediaPayload; mediaIds: string[]; previewPanels: ChatPreviewPanel[] }) {
  const items = proposalMediaItems(mediaIds, media, previewPanels)
  if (items.length === 0) return null

  return (
    <div className="mt-4 flex flex-wrap gap-2" data-testid="proposal-media-tiles">
      {items.map((item) => (
        <ProposalMediaTile item={item} key={item.ref} />
      ))}
    </div>
  )
}

function ProposalMediaPicker({
  availableItems,
  loading,
  selectedRefs,
  setSelectedRefs
}: {
  availableItems: ProposalMediaItem[]
  loading: boolean
  selectedRefs: string[]
  setSelectedRefs: (refs: string[]) => void
}) {
  const selectedItems = proposalMediaItems(
    selectedRefs,
    {
      snapshots: [],
      chat_images: [],
      typed_artifacts: [],
      pagination: {
        chat_images: { offset: 0, limit: 24, has_more: false, next_offset: null },
        typed_artifacts: { offset: 0, limit: 24, has_more: false, next_offset: null }
      },
      whiteboard_has_unsaved_content: false
    },
    []
  ).map((item) => availableItems.find((available) => available.ref === item.ref) || item)
  const selectedSet = new Set(selectedRefs)
  const selectableItems = availableItems.filter((item) => !selectedSet.has(item.ref))

  return (
    <div>
      <div className="text-sm font-medium text-gray-700 dark:text-gray-200">Attached media</div>
      {selectedItems.length > 0 ? (
        <div className="mt-2 flex flex-wrap gap-2">
          {selectedItems.map((item) => (
            <div className="relative" key={item.ref}>
              <ProposalMediaTile item={item} />
              <button
                aria-label={`Remove ${item.label}`}
                className="absolute -right-1.5 -top-1.5 rounded-full border border-gray-200 bg-white p-0.5 text-gray-500 shadow-sm hover:border-red-200 hover:text-red-600 dark:border-gray-700 dark:bg-gray-900 dark:text-gray-300 dark:hover:border-red-800 dark:hover:text-red-300"
                onClick={() => setSelectedRefs(selectedRefs.filter((ref) => ref !== item.ref))}
                type="button"
              >
                <CloseIcon className="h-3 w-3" />
              </button>
            </div>
          ))}
        </div>
      ) : (
        <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">No media attached.</p>
      )}
      {selectableItems.length > 0 ? (
        <div className="mt-3">
          <div className="mb-2 text-xs font-medium uppercase text-gray-500 dark:text-gray-400">Available</div>
          <div className="flex flex-wrap gap-2">
            {selectableItems.map((item) => (
              <button
                aria-label={`Attach ${item.label}`}
                className="text-left"
                key={item.ref}
                onClick={() => setSelectedRefs([...selectedRefs, item.ref])}
                type="button"
              >
                <ProposalMediaTile item={item} interactive />
              </button>
            ))}
          </div>
        </div>
      ) : loading ? (
        <p className="mt-2 text-xs text-gray-500 dark:text-gray-400">Loading media...</p>
      ) : null}
    </div>
  )
}

function ProposalMediaTile({ item, interactive = false }: { item: ProposalMediaItem; interactive?: boolean }) {
  const [previewOpen, setPreviewOpen] = useState(false)
  const border = interactive ? "hover:border-brand/40 hover:bg-brand/5" : ""
  const thumbnailUrl = item.kind === "chat_image" ? item.imageUrl || null : null
  const tile = thumbnailUrl ? (
    <div
      className={`flex h-16 w-32 min-w-0 items-center justify-center overflow-hidden rounded border border-gray-200 bg-gray-50 dark:border-gray-700 dark:bg-gray-900 ${border}`}
      title={item.label}
    >
      <img alt={item.label} className="h-full w-full object-cover" src={thumbnailUrl} />
    </div>
  ) : (
    <div
      className={`flex h-16 w-32 min-w-0 items-center gap-2 rounded border border-gray-200 bg-gray-50 px-2 py-1.5 dark:border-gray-700 dark:bg-gray-900 ${border}`}
      title={item.label}
    >
      <div
        className="flex h-9 w-9 shrink-0 items-center justify-center rounded bg-white text-xs font-semibold text-gray-500 dark:bg-gray-950 dark:text-gray-300"
        aria-hidden="true"
      >
        {mediaKindShortLabel(item.kind)}
      </div>
      <div className="min-w-0">
        <div className="truncate text-xs font-medium text-gray-800 dark:text-gray-100">{item.label}</div>
        <div className="mt-0.5 truncate text-[11px] text-gray-500 dark:text-gray-400">{item.detail}</div>
      </div>
    </div>
  )

  if (!thumbnailUrl || interactive) return tile

  return (
    <>
      <button aria-label={`Preview ${item.label}`} className="text-left" onClick={() => setPreviewOpen(true)} type="button">
        {tile}
      </button>
      {previewOpen ? (
        <DocumentPreviewModal file={{ title: item.label, rawUrl: thumbnailUrl, contentType: item.contentType || null }} onClose={() => setPreviewOpen(false)} />
      ) : null}
    </>
  )
}

function proposalMediaItems(mediaIds: string[], media: ChatMediaPayload | undefined, previewPanels: ChatPreviewPanel[]) {
  return mediaIds.map((ref) => proposalMediaItem(ref, media, previewPanels))
}

function availableProposalMediaRefs(media: ChatMediaPayload | undefined, previewPanels: ChatPreviewPanel[]) {
  return [
    ...(media?.snapshots || []).map((snapshot) => `snapshot:${snapshot.id}`),
    ...(media?.chat_images || []).map((image) => `chat_image:${image.id}`),
    ...previewPanels.flatMap((panel) => panel.versions.map((version) => `preview_panel_version:${version.id}`))
  ]
}

function proposalMediaItem(ref: string, media: ChatMediaPayload | undefined, previewPanels: ChatPreviewPanel[]): ProposalMediaItem {
  const [kind, rawId] = ref.split(":") as [ProposalMediaKind | undefined, string | undefined]
  const id = Number(rawId)
  if (kind === "snapshot") {
    const snapshot = media?.snapshots.find((candidate) => candidate.id === id)
    return {
      ref,
      kind,
      label: snapshot ? truncateSnapshotName(snapshot.name || i18n.t("chat:snapshot")) : ref,
      detail: snapshot ? snapshotKindLabel(snapshot.snapshot_kind) : i18n.t("chat:whiteboard_snapshot")
    }
  }

  if (kind === "chat_image") {
    const image = media?.chat_images.find((candidate) => candidate.id === id)
    return {
      ref,
      kind,
      label: image?.title || image?.filename || ref,
      detail: image?.content_type || i18n.t("chat:chat_image"),
      imageUrl: image?.image_url,
      contentType: image?.content_type
    }
  }

  if (kind === "preview_panel_version") {
    const match = previewPanels.flatMap((panel) => panel.versions.map((version) => ({ panel, version }))).find(({ version }) => version.id === id)
    return {
      ref,
      kind,
      label: match?.panel.title || ref,
      detail: i18n.t("chat:preview_mockup")
    }
  }

  return { ref, kind: "chat_image", label: ref, detail: i18n.t("chat:media") }
}

function mediaKindShortLabel(kind: ProposalMediaKind) {
  if (kind === "snapshot") return "WB"
  if (kind === "preview_panel_version") return "PV"
  return "IMG"
}

export function PendingActionCard({
  preview = false,
  pendingAction,
  queryKey,
  onNotice,
  onSelectMessage
}: {
  preview?: boolean
  pendingAction: ChatPendingActionInline | ChatPendingAction
  queryKey: ChatQueryKey
  onNotice: (message: string | null) => void
  onSelectMessage?: (messageId: number) => void
}) {
  const { t } = useT("chat")
  const queryClient = useQueryClient()
  const search = queryKey[2]
  const action = useMutation({
    mutationFn: (input: { action: "confirm" | "reject" | "dismiss"; path: string }) => {
      const path = appendSearch(input.path, search)
      if (input.action === "confirm") return confirmPendingAction(path)
      if (input.action === "reject") return rejectPendingAction(path)
      return cancelPendingAction(path)
    },
    onSuccess: (updated) => {
      mergeChatPayloadUpdate(queryClient, queryKey, updated)
      onNotice(updated.message || null)
    }
  })
  const authorizationDecision = useMutation({
    mutationFn: (input: { path: string; decision: "approved" | "denied" }) => decideAuthorizationItem(appendSearch(input.path, search), input.decision),
    onSettled: () => refreshApprovals(queryClient),
    onSuccess: (updated) => {
      mergeChatPayloadUpdate(queryClient, queryKey, updated)
      onNotice(updated.message || null)
    }
  })
  const smartAuthorizationDecision = useMutation({
    mutationFn: (input: { path: string; option: SmartPermissionOption }) => smartDecideAuthorizationItem(appendSearch(input.path, search), input.option),
    onSettled: () => refreshApprovals(queryClient),
    onSuccess: (updated) => {
      mergeChatPayloadUpdate(queryClient, queryKey, updated)
      onNotice(
        updated.additional_resolved == null ? updated.message || null : i18n.t("settings:approval_inbox.resolved", { count: updated.additional_resolved })
      )
    }
  })
  const terminalLabel = pendingActionTerminalLabel(pendingAction.state)
  const actionKey = pendingActionKey(pendingAction)
  const rejectLabel = actionKey === "schedule_recurring" ? "Cancel" : "Decline"
  const isQueued = pendingAction.state === "queued"
  const isPending = pendingAction.state === "pending"
  const isConfirming = pendingAction.state === "confirming"
  const isExecuting = isConfirming || pendingAction.execution_status === "queued" || pendingAction.execution_status === "running"
  const rejectPath = pendingAction.app_reject_path
  const chatMessageId = "chat_message_id" in pendingAction ? pendingAction.chat_message_id : null
  const resourceTitle = pendingActionResourceTitle(pendingAction)
  const resourceUrl = pendingActionResourceUrl(pendingAction)
  const dismissPath = "app_cancel_path" in pendingAction ? pendingAction.app_cancel_path : null
  const canDismiss = Boolean(terminalLabel && dismissPath)
  const isEmergencyLand = actionKey === "emergency_land"
  const toolReview = actionKey ? pendingAction.review : null
  const authorizationSummary = pendingAction.request_kind === "authorization_request" ? pendingAction.authorization_presentation : undefined
  const authorizationItems = pendingAction.request_kind === "authorization_request" ? pendingAction.authorization_items || [] : []
  const statusClass =
    isEmergencyLand && (isPending || isConfirming)
      ? "bg-warning text-surface"
      : isPending || isConfirming
        ? "bg-info-surface text-info-text"
        : pendingAction.state === "failed"
          ? "bg-danger-surface text-danger-text"
          : "bg-neutral-surface text-neutral-text"

  useEffect(() => {
    if (pendingAction.state !== "confirmed") return

    const timeout = window.setTimeout(() => {
      void queryClient.invalidateQueries({ queryKey })
    }, 1000)

    return () => window.clearTimeout(timeout)
  }, [pendingAction.state, queryClient, queryKey])

  return (
    <ConfirmationCard
      id={`pending-action-${pendingAction.id}`}
      compact={isConfirming}
      muted={Boolean(terminalLabel)}
      tone={isEmergencyLand ? "warning" : "default"}
      header={
        <>
          <div className="flex items-start justify-between gap-3">
            <div className="flex flex-wrap items-center gap-2">
              <span className={`rounded px-2 py-0.5 text-xs font-medium ${isEmergencyLand ? "bg-warning text-surface" : "bg-info-surface text-info-text"}`}>
                {pendingActionBadgeLabel(pendingAction)}
              </span>
              {!isConfirming ? (
                <span className={`inline-flex items-center gap-1 rounded px-2 py-0.5 text-xs font-medium ${statusClass}`}>
                  {isExecuting ? <span className="h-3 w-3 animate-spin rounded-full border-2 border-current border-t-transparent" aria-hidden="true" /> : null}
                  {isQueued ? t("waiting") : terminalLabel || t("needs_confirmation")}
                </span>
              ) : null}
            </div>
            {canDismiss ? (
              <button
                aria-label={t("pending_action_hide_terminal")}
                title={t("pending_action_hide_terminal")}
                className="shrink-0 rounded p-1 text-gray-400 hover:bg-gray-100 hover:text-gray-600 dark:hover:bg-gray-800 dark:hover:text-gray-300"
                disabled={action.isPending}
                onClick={() => dismissPath && action.mutate({ action: "dismiss", path: dismissPath })}
                type="button"
              >
                <CloseIcon className="h-4 w-4" />
              </button>
            ) : null}
          </div>
          {chatMessageId && onSelectMessage ? (
            <h3 className="mt-2 text-base font-semibold">
              <a
                className="break-words text-brand hover:underline"
                href={`#message-${chatMessageId}`}
                onClick={(event) => {
                  event.preventDefault()
                  onSelectMessage(chatMessageId)
                }}
              >
                {pendingAction.label}
              </a>
            </h3>
          ) : (
            <h3 className={`mt-2 text-base ${isConfirming ? "truncate !text-sm" : ""}  font-semibold text-gray-900 dark:text-gray-100`}>
              {terminalLabel ? pendingAction.label : linkifySlugs(pendingAction.label)}
            </h3>
          )}
        </>
      }
      body={
        resourceTitle ||
        isEmergencyLand ||
        actionKey === "schedule_recurring" ||
        pendingAction.detail ||
        pendingAction.permission_rule_preview ||
        pendingAction.reason ||
        (pendingAction.execution_step && !isConfirming) ||
        pendingAction.execution_error ? (
          <>
            {resourceTitle && resourceUrl ? (
              <a className="inline-block break-words text-sm font-medium text-brand hover:underline" href={resourceUrl}>
                {resourceTitle}
              </a>
            ) : resourceTitle ? (
              <p className="break-words text-sm font-medium text-gray-700 dark:text-gray-300">{resourceTitle}</p>
            ) : null}
            {isEmergencyLand && !terminalLabel ? (
              <p className="mt-2 break-words text-sm font-semibold text-warning-text">{t("pending_action_emergency_land_warning")}</p>
            ) : null}
            {actionKey === "schedule_recurring" && !terminalLabel ? (
              <p className="mt-2 break-words text-sm font-semibold text-warning-text">{t("pending_action_schedule_recurring_warning")}</p>
            ) : null}
            {pendingAction.request_kind === "authorization_request" && (toolReview || pendingAction.detail) ? (
              <details className="mt-2 text-xs" data-testid="authorization-technical-details">
                <summary className="cursor-pointer font-medium text-text-secondary">{i18n.t("settings:permission_decision.technical_details")}</summary>
                {toolReview ? (
                  <ToolApprovalDetails
                    actor={toolReview.actor as ToolApprovalActor | undefined}
                    args={toolReview.arguments}
                    toolName={typeof toolReview.tool_name === "string" ? toolReview.tool_name : pendingAction.detail}
                  />
                ) : (
                  <PendingActionDetail detail={pendingAction.detail as string} />
                )}
              </details>
            ) : toolReview ? (
              <ToolApprovalDetails
                actor={toolReview.actor as ToolApprovalActor | undefined}
                args={toolReview.arguments}
                toolName={typeof toolReview.tool_name === "string" ? toolReview.tool_name : pendingAction.detail}
              />
            ) : pendingAction.detail ? (
              <PendingActionDetail detail={pendingAction.detail} />
            ) : null}
            {pendingAction.permission_rule_preview ? (
              <div className="mt-2 rounded border border-gray-200 p-2 dark:border-gray-700">
                <PermissionRulePreview headingLevel={4} preview={pendingAction.permission_rule_preview} />
                <Link className="mt-2 inline-block text-xs font-medium text-brand hover:underline" to="/settings/permissions">
                  {i18n.t("settings:permission_editor.open_in_hub")}
                </Link>
              </div>
            ) : null}
            {pendingAction.reason ? (
              <p className="mt-2 break-words text-xs text-gray-600 dark:text-gray-300">
                <span className="font-medium text-gray-700 dark:text-gray-200">Reason: </span>
                {pendingAction.reason}
              </p>
            ) : null}
            {authorizationItems.length > 0 ? (
              <div className="mt-3 space-y-3">
                {authorizationItems.map((item, index) => (
                  <div className="space-y-2 border-t border-border pt-3 text-xs first:border-t-0 first:pt-0" key={item.id}>
                    <PermissionDecisionSummary
                      fallbackStatement={t("authorization_fallback")}
                      headingLevel={4}
                      presentation={index === 0 ? { ...authorizationSummary, ...item.presentation } : item.presentation}
                      technical={[
                        [i18n.t("settings:approval_inbox.capability"), [item.capability, item.operation].filter(Boolean).join(" · ")],
                        [i18n.t("settings:approval_inbox.effects"), item.effects]
                      ]}
                    />
                    {item.state !== "pending" ? <p className="text-text-muted">{t(`authorization_state_${item.state}`)}</p> : null}
                    {item.state === "pending" ? (
                      <SmartPermissionActions
                        grantOnly={actionKey === "coworker_permission_request"}
                        onResolved={(count) => onNotice(i18n.t("settings:approval_inbox.resolved", { count }))}
                        actionPhrase={permissionActionPhrase((index === 0 ? { ...authorizationSummary, ...item.presentation } : item.presentation)?.statement)}
                        busy={authorizationDecision.isPending || smartAuthorizationDecision.isPending}
                        error={smartAuthorizationDecision.error}
                        onAllowOnce={() => {
                          smartAuthorizationDecision.reset()
                          authorizationDecision.mutate({ path: item.app_decision_path, decision: "approved" })
                        }}
                        onConfirm={(option) =>
                          smartAuthorizationDecision.mutate({
                            path: item.app_smart_decision_path || `${item.app_decision_path.replace(/\/decision$/, "")}/smart_decision`,
                            option
                          })
                        }
                        onDeny={() => {
                          smartAuthorizationDecision.reset()
                          authorizationDecision.mutate({ path: item.app_decision_path, decision: "denied" })
                        }}
                        onCustomized={(decision) => {
                          smartAuthorizationDecision.reset()
                          authorizationDecision.mutate({ path: item.app_decision_path, decision })
                        }}
                        onStale={() => void queryClient.invalidateQueries({ queryKey })}
                        option={item.smart_option}
                        options={item.smart_options}
                        request={{ requestId: pendingAction.id, itemId: item.id }}
                      />
                    ) : null}
                    <LinkedPermissionRule authority={item.resulting_authority} />
                  </div>
                ))}
                {authorizationDecision.isError ? (
                  <p className="text-xs text-red-700 dark:text-red-300">{errorMessage(authorizationDecision.error, t("authorization_decision_failed"))}</p>
                ) : null}
              </div>
            ) : null}
            {pendingAction.execution_step && !isConfirming ? (
              <p className="mt-2 text-xs text-gray-600 dark:text-gray-300">{pendingAction.execution_step}</p>
            ) : null}
            {pendingAction.execution_error ? <p className="mt-2 break-words text-xs text-red-700 dark:text-red-300">{pendingAction.execution_error}</p> : null}
          </>
        ) : null
      }
      footer={
        preview ? null : terminalLabel ? (
          <div className="flex flex-wrap items-center gap-2 border-t border-gray-100 pt-3 text-xs text-gray-600 dark:border-gray-800 dark:text-gray-300">
            <span
              className={`rounded px-2 py-0.5 font-medium ${pendingAction.state === "confirmed" ? "bg-green-50 text-green-700 dark:bg-green-950 dark:text-green-200" : pendingAction.state === "failed" ? "bg-red-50 text-red-700 dark:bg-red-950 dark:text-red-200" : "bg-gray-100 text-gray-700 dark:bg-gray-800 dark:text-gray-200"}`}
            >
              {terminalLabel}
            </span>
          </div>
        ) : isConfirming ? (
          <div className="flex items-center gap-2 border-t border-gray-100 pt-3 text-xs text-gray-600 dark:border-gray-800 dark:text-gray-300">
            <span className="h-3 w-3 animate-spin rounded-full border-2 border-current border-t-transparent" aria-hidden="true" />
            <span>{pendingAction.execution_step || "Working..."}</span>
          </div>
        ) : isQueued ? (
          <div className="flex flex-wrap items-center gap-2 border-t border-border pt-3 text-xs text-text-secondary">
            <span className="basis-full sm:basis-auto sm:flex-1">{t("pending_action_queued_hint")}</span>
            {dismissPath ? (
              <button
                className={secondaryButton()}
                disabled={action.isPending}
                onClick={() => action.mutate({ action: "dismiss", path: dismissPath })}
                type="button"
              >
                {t("cancel")}
              </button>
            ) : null}
            {action.isError ? (
              <div className="basis-full text-xs text-red-700 dark:text-red-300">{errorMessage(action.error, t("pending_action_failed"))}</div>
            ) : null}
          </div>
        ) : isPending && pendingAction.request_kind !== "authorization_request" ? (
          <div className="flex flex-wrap gap-2">
            <button
              className={primaryButton()}
              disabled={action.isPending}
              onClick={() => action.mutate({ action: "confirm", path: pendingAction.app_confirm_path })}
              type="button"
            >
              Confirm
            </button>
            <button
              className={secondaryButton()}
              disabled={action.isPending}
              onClick={() => action.mutate({ action: "reject", path: rejectPath })}
              type="button"
            >
              {rejectLabel}
            </button>
            {action.isError ? (
              <div className="basis-full text-xs text-red-700 dark:text-red-300">{errorMessage(action.error, t("pending_action_failed"))}</div>
            ) : null}
          </div>
        ) : null
      }
    />
  )
}

export function PendingActionGroupCard({
  preview = false,
  pendingActionGroup,
  queryKey,
  onNotice
}: {
  preview?: boolean
  pendingActionGroup: ChatPendingActionGroup
  queryKey: ChatQueryKey
  onNotice: (message: string | null) => void
}) {
  const { t } = useT("chat")
  const queryClient = useQueryClient()
  const search = queryKey[2]
  const [expanded, setExpanded] = useState(preview)
  const action = useMutation({
    mutationFn: (input: { action: "confirm" | "reject" | "dismiss"; path: string }) => {
      const path = appendSearch(input.path, search)
      if (input.action === "confirm") return confirmPendingAction(path)
      if (input.action === "reject") return rejectPendingAction(path)
      return cancelPendingAction(path)
    },
    onSuccess: (updated) => {
      mergeChatPayloadUpdate(queryClient, queryKey, updated)
      onNotice(updated.message || null)
    }
  })

  const members = pendingActionGroup.members
  const isPending = pendingActionGroup.state === "pending"
  const isConfirming = pendingActionGroup.state === "confirming"
  const terminalLabel = pendingActionGroupTerminalLabel(pendingActionGroup.state)
  const appliedMembers = members.filter((member) => member.outcome === "applied" || (!member.outcome && member.state === "confirmed"))
  const skippedMembers = members.filter((member) => member.outcome === "skipped")
  const failedMembers = members.filter((member) => member.outcome === "failed" || (!member.outcome && member.state === "failed"))
  const canDismiss = (pendingActionGroup.state === "confirmed" || pendingActionGroup.state === "rejected") && Boolean(pendingActionGroup.app_dismiss_path)

  useEffect(() => {
    if (pendingActionGroup.state === "confirmed" && failedMembers.length > 0) setExpanded(true)
  }, [pendingActionGroup.state, failedMembers.length])

  return (
    <ConfirmationCard
      id={`pending-action-group-${pendingActionGroup.id}`}
      muted={Boolean(terminalLabel)}
      header={
        <>
          <span className="rounded bg-indigo-50 px-2 py-0.5 text-xs font-medium text-indigo-700 dark:bg-indigo-950 dark:text-indigo-200">Batch</span>
          <h3 className="mt-2 text-base font-semibold text-gray-900 dark:text-gray-100">
            {terminalLabel ? pendingActionGroup.label : linkifySlugs(pendingActionGroup.label)}
          </h3>
        </>
      }
      body={
        <>
          {pendingActionGroup.reason ? (
            <p className="mb-2 text-xs text-gray-600 dark:text-gray-300">
              <span className="font-medium text-gray-700 dark:text-gray-200">Reason:</span> <span>{pendingActionGroup.reason}</span>
            </p>
          ) : null}
          <button className="text-xs font-medium text-brand hover:underline" onClick={() => setExpanded((value) => !value)} type="button">
            {expanded ? "Hide targets" : `Show ${members.length} target${members.length === 1 ? "" : "s"}`}
          </button>
          {expanded ? (
            <ul className="mt-2 max-h-56 space-y-1 overflow-y-auto rounded border border-gray-200 bg-gray-50 px-3 py-2 text-xs dark:border-gray-800 dark:bg-gray-950">
              {members.map((member) => (
                <li className="flex flex-wrap items-start justify-between gap-2" key={member.id}>
                  <span className="min-w-0 text-gray-700 dark:text-gray-300">
                    <span>{linkifySlugs(member.label)}</span>
                    {member.detail ? (
                      <span className="mt-0.5 block break-words text-gray-500 [overflow-wrap:anywhere] dark:text-gray-400">{member.detail}</span>
                    ) : null}
                  </span>
                  {member.outcome === "skipped" ? (
                    <span className="text-amber-700 dark:text-amber-300">{t("batch_outcome_skipped")}</span>
                  ) : member.state === "confirmed" ? (
                    <span className="text-green-700 dark:text-green-300">{t("batch_outcome_applied")}</span>
                  ) : member.state === "failed" ? (
                    <span className="break-words text-red-700 dark:text-red-300">
                      {member.execution_error ? `Failed: ${member.execution_error}` : "Failed"}
                    </span>
                  ) : member.state === "cancelled" ? (
                    <span className="text-gray-500 dark:text-gray-400">Cancelled</span>
                  ) : null}
                </li>
              ))}
            </ul>
          ) : null}
          {pendingActionGroup.state === "confirmed" ? (
            <p className="mt-2 text-xs text-gray-600 dark:text-gray-300">
              {t("batch_outcome_summary", { applied: appliedMembers.length, skipped: skippedMembers.length, failed: failedMembers.length })}
            </p>
          ) : null}
        </>
      }
      footer={
        preview ? null : terminalLabel ? (
          <div className="flex flex-wrap items-center justify-between gap-2 border-t border-gray-100 pt-3 text-xs text-gray-600 dark:border-gray-800 dark:text-gray-300">
            <span
              className={`rounded px-2 py-0.5 font-medium ${pendingActionGroup.state === "confirmed" ? (failedMembers.length > 0 ? "bg-red-50 text-red-700 dark:bg-red-950 dark:text-red-200" : "bg-green-50 text-green-700 dark:bg-green-950 dark:text-green-200") : "bg-gray-100 text-gray-700 dark:bg-gray-800 dark:text-gray-200"}`}
            >
              {terminalLabel}
            </span>
            {canDismiss ? (
              <button
                aria-label="Dismiss batch pending action"
                className="inline-flex h-6 w-6 items-center justify-center rounded text-gray-400 hover:bg-gray-100 hover:text-gray-700 focus:outline-none focus:ring-2 focus:ring-brand dark:text-gray-500 dark:hover:bg-gray-800 dark:hover:text-gray-300"
                disabled={action.isPending}
                onClick={() => action.mutate({ action: "dismiss", path: pendingActionGroup.app_dismiss_path })}
                type="button"
              >
                <CloseIcon className="h-4 w-4" />
              </button>
            ) : null}
            {action.isError ? (
              <div className="basis-full text-xs text-red-700 dark:text-red-300">{errorMessage(action.error, t("batch_action_failed"))}</div>
            ) : null}
          </div>
        ) : isConfirming ? (
          <div className="flex items-center gap-2 border-t border-gray-100 pt-3 text-xs text-gray-600 dark:border-gray-800 dark:text-gray-300">
            <span className="h-3 w-3 animate-spin rounded-full border-2 border-current border-t-transparent" aria-hidden="true" />
            <span>Working...</span>
          </div>
        ) : isPending ? (
          <div className="flex flex-wrap gap-2">
            <button
              className={primaryButton()}
              disabled={action.isPending}
              onClick={() => action.mutate({ action: "confirm", path: pendingActionGroup.app_confirm_path })}
              type="button"
            >
              {t("confirm_all")}
            </button>
            <button
              className={secondaryButton()}
              disabled={action.isPending}
              onClick={() => action.mutate({ action: "reject", path: pendingActionGroup.app_reject_path })}
              type="button"
            >
              {t("reject_all")}
            </button>
            {action.isError ? (
              <div className="basis-full text-xs text-red-700 dark:text-red-300">{errorMessage(action.error, t("batch_action_failed"))}</div>
            ) : null}
          </div>
        ) : null
      }
    />
  )
}

function PendingActionDetail({ detail }: { detail: string }) {
  return (
    <div className="mt-2 max-h-40 overflow-y-auto rounded border border-gray-200 bg-gray-50 px-3 py-2 dark:border-gray-800 dark:bg-gray-950">
      <Markdown className="chat-prose text-xs text-gray-700 dark:text-gray-300" text={detail} />
    </div>
  )
}

function ProposalDependencyStrip({
  className = "mt-2",
  dependencies,
  hasDependencies,
  prefix,
  requirements = []
}: {
  className?: string
  dependencies: ChatProposalDependency[]
  hasDependencies: boolean
  prefix: string
  requirements?: ChatProposalDependencyRequirement[]
}) {
  const { t } = useT("chat")
  if (!hasDependencies) {
    return <div className={`${className} text-xs font-medium text-gray-500 dark:text-gray-400`}>{t("no_dependencies")}</div>
  }

  return (
    <div className={`${className} flex flex-wrap items-center gap-2 text-xs text-gray-600 dark:text-gray-300`}>
      <span className="font-medium text-gray-700 dark:text-gray-200">Depends on:</span>
      {dependencies.map((dependency) => (
        <ProposalDependencyLink
          dependency={dependency}
          key={dependency.epic_id == null ? `proposal:${dependency.slug}` : `epic:${dependency.epic_id}`}
          prefix={prefix}
          requirement={requirementForDependency(dependency, requirements)}
        />
      ))}
    </div>
  )
}

function RequirementFields({
  label,
  requirement,
  onChange
}: {
  label: string
  requirement: ChatProposalDependencyRequirement
  onChange: (value: ChatProposalDependencyRequirement) => void
}) {
  const { t } = useT("chat")
  return (
    <>
      <label className="block">
        {t("proposal_mode", { target: label })}
        <Select
          value={requirement.satisfaction_mode}
          onChange={(event) =>
            onChange({
              ...requirement,
              satisfaction_mode: event.target.value as ChatProposalDependencyRequirement["satisfaction_mode"],
              required_deployment_stage_name: undefined
            })
          }
        >
          {dependencyModes.map((mode) => (
            <option key={mode} value={mode}>
              {dependencyModeLabel(mode)}
            </option>
          ))}
        </Select>
      </label>
      {requirement.satisfaction_mode === "deployment_stage" && (
        <label className="block">
          {t("proposal_upstream_stage", { target: label })}
          <Input
            required
            pattern=".*\S.*"
            value={requirement.required_deployment_stage_name || ""}
            onChange={(event) => onChange({ ...requirement, required_deployment_stage_name: event.target.value })}
          />
        </label>
      )}
    </>
  )
}

function ProposalDependencyLink({
  dependency,
  prefix,
  requirement
}: {
  dependency: ChatProposalDependency
  prefix: string
  requirement?: ChatProposalDependencyRequirement
}) {
  const title = dependency.display_label || dependency.materialized_label || dependency.title
  const label = dependency.display_label ? title : `${title} ${dependency.confirmed ? "✓" : "⏳"}`
  const requirementLabel = requirement ? dependencyRequirementLabel(requirement) : null
  const className =
    "inline-flex max-w-full flex-wrap items-center gap-x-1 rounded border border-gray-200 bg-gray-50 px-2 py-0.5 font-medium text-gray-700 hover:border-brand/30 hover:bg-brand/10 hover:text-brand dark:border-gray-700 dark:bg-gray-800 dark:text-gray-200"
  const content = (
    <>
      <span>{label}</span>
      {requirementLabel ? <span className="min-w-0 font-normal text-text-secondary [overflow-wrap:anywhere]">{requirementLabel}</span> : null}
    </>
  )

  if (dependency.anchor_message_id) {
    return (
      <a className={className} href={`#message-${dependency.anchor_message_id}`}>
        {content}
      </a>
    )
  }

  if (dependency.materialized_path) {
    return (
      <Link className={className} to={withRoutePrefix(dependency.materialized_path, prefix)}>
        {content}
      </Link>
    )
  }

  return <span className={className}>{content}</span>
}

function requirementForDependency(dependency: ChatProposalDependency, requirements: ChatProposalDependencyRequirement[]) {
  if (dependency.epic_id != null) return undefined
  return requirements.find((requirement) => dependencyMatchesRequirement(dependency, requirement))
}

function dependencyMatchesRequirement(dependency: ChatProposalDependency, requirement: ChatProposalDependencyRequirement) {
  if (requirement.proposal_slug) return dependency.slug === requirement.proposal_slug
  if (requirement.job_id == null) return false

  const jobLabel = `JOB-${requirement.job_id}`
  return (
    dependency.slug === jobLabel ||
    dependency.materialized_label === jobLabel ||
    dependency.display_label === jobLabel ||
    dependency.materialized_path === `/jobs/${requirement.job_id}`
  )
}

function dependencyRequirementLabel(requirement: ChatProposalDependencyRequirement) {
  const mode = i18n.t("chat:proposal_mode_summary", { mode: dependencyModeLabel(requirement.satisfaction_mode) })
  return requirement.required_deployment_stage_name
    ? `${mode} · ${i18n.t("chat:tool_card_stage", { stage: requirement.required_deployment_stage_name })}`
    : mode
}

const proposalResultFooterClass = "mt-4 flex flex-wrap items-center gap-2 border-t border-border pt-3 text-xs text-text-secondary"

function ProposalResultFooter({ proposal, prefix, onNotice }: { proposal: ChatProposal; prefix: string; onNotice: (message: string | null) => void }) {
  const { t } = useT("chat")
  if (proposal.state === "confirmed") {
    return (
      <div className={proposalResultFooterClass}>
        <span className="rounded bg-green-50 px-2 py-0.5 font-medium text-green-700 dark:bg-green-950 dark:text-green-200">{t("confirmed")}</span>
        <ProposalMaterializedResult proposal={proposal} prefix={prefix} />
        <StartEpicButton proposal={proposal} onNotice={onNotice} />
      </div>
    )
  }

  if (proposal.state === "rejected" || proposal.state === "withdrawn") {
    const label = proposal.state === "withdrawn" ? "Withdrawn" : "Rejected"
    return (
      <div className={proposalResultFooterClass}>
        <span className="rounded bg-gray-100 px-2 py-0.5 font-medium text-gray-700 dark:bg-gray-800 dark:text-gray-200">{label}</span>
      </div>
    )
  }

  return null
}

function ProposalMaterializedResult({ proposal, prefix }: { proposal: ChatProposal; prefix: string }) {
  const materialized = proposal.materialized
  if (materialized?.kind === "job") {
    const label = proposal.materialized_label || `JOB-${materialized.job_id}`
    const path = proposal.materialized_path || `/jobs/${materialized.job_id}`
    return (
      <span>
        →{" "}
        <ProposalResultLink path={path} prefix={prefix}>
          {label}
        </ProposalResultLink>
        {materialized.job_title ? ` "${materialized.job_title}"` : ""}
      </span>
    )
  }

  if (materialized?.kind === "epic") {
    const path = proposal.materialized_path || `/epics/${materialized.epic_id}`
    const children = materialized.child_jobs.filter((job): job is { job_id: number; title: string | null } => job.job_id != null)
    return (
      <>
        <span>
          →{" "}
          <SlugHoverCard kind="epic" id={materialized.epic_id}>
            <CopyableSlug className="text-xs" slug={`EPIC-${materialized.epic_id}`} />
          </SlugHoverCard>
          {materialized.epic_title ? (
            <>
              {' "'}
              <ProposalResultLink path={path} prefix={prefix}>
                {materialized.epic_title}
              </ProposalResultLink>
              {'"'}
            </>
          ) : null}
        </span>
        {children.length > 0 ? (
          <span className="basis-full sm:basis-auto">
            Jobs:{" "}
            {children.map((job, index) => (
              <span key={`${job.job_id}-${index}`}>
                {index > 0 ? ", " : ""}
                <SlugHoverCard kind="job" id={job.job_id}>
                  <CopyableSlug className="text-xs" slug={`JOB-${job.job_id}`} />
                </SlugHoverCard>
                {job.title ? ` "${job.title}"` : ""}
              </span>
            ))}
          </span>
        ) : null}
      </>
    )
  }

  if (proposal.materialized_label && proposal.materialized_path) {
    return (
      <span>
        →{" "}
        <ProposalResultLink path={proposal.materialized_path} prefix={prefix}>
          {proposal.materialized_label}
        </ProposalResultLink>
      </span>
    )
  }

  return null
}

function ProposalResultLink({ path, prefix, children }: { path: string | null; prefix: string; children: ReactNode }) {
  if (!path) return <>{children}</>

  return (
    <Link className="font-medium text-brand hover:underline" to={withRoutePrefix(path, prefix)}>
      {children}
    </Link>
  )
}

function ProposalMeta({ proposal }: { proposal: ChatProposal }) {
  const { t } = useT("chat")
  const routeLabel = proposal.route_to_backlog ? t("proposal_route_backlog") : t("proposal_route_start_normally")
  const dependencyLabels = proposalDependencyLabels(proposal)
  const capabilitiesText = plannedExecutionCapabilitiesText(proposal.planned_execution)
  return (
    <dl className="mt-3 grid gap-2 text-xs text-gray-600 sm:grid-cols-2 dark:text-gray-300">
      <div>
        <dt className="font-medium text-gray-500 dark:text-gray-400">{t("attached_scope")}</dt>
        <dd>{proposal.scoped_repository_slug || t("no_repository_attached")}</dd>
      </div>
      {proposalSupportsBacklogRoute(proposal) ? (
        <div>
          <dt className="font-medium text-gray-500 dark:text-gray-400">{t("proposal_route")}</dt>
          <dd>{routeLabel}</dd>
        </div>
      ) : null}
      {proposal.investigation ? (
        <div>
          <dt className="font-medium text-gray-500 dark:text-gray-400">{t("proposal_investigation_label")}</dt>
          <dd>{t("proposal_investigation_value")}</dd>
        </div>
      ) : null}
      {proposal.provider_setting && proposal.provider_setting !== "default" ? (
        <div>
          <dt className="font-medium text-gray-500 dark:text-gray-400">{t("proposal_provider")}</dt>
          <dd>{proposal.provider_setting}</dd>
        </div>
      ) : null}
      {proposalCreatesJob(proposal) ? (
        <div>
          <dt className="font-medium text-gray-500 dark:text-gray-400">{t("proposal_priority")}</dt>
          <dd className="capitalize">{proposal.priority || "medium"}</dd>
        </div>
      ) : null}
      {capabilitiesText ? (
        <div>
          <dt className="font-medium text-gray-500 dark:text-gray-400">{t("proposal_capabilities")}</dt>
          <dd>{capabilitiesText}</dd>
        </div>
      ) : null}
      <div>
        <dt className="font-medium text-gray-500 dark:text-gray-400">{t("dependencies")}</dt>
        <dd>{dependencyLabels.length > 0 ? <PillList values={dependencyLabels} /> : t("none")}</dd>
      </div>
      {proposal.target_epic_label ? (
        <div>
          <dt className="font-medium text-gray-500 dark:text-gray-400">{t("target_epic")}</dt>
          <dd>{proposal.target_epic_label}</dd>
        </div>
      ) : null}
      {proposal.insertion ? (
        <div>
          <dt className="font-medium text-gray-500 dark:text-gray-400">{t("insertion_label")}</dt>
          <dd>{insertionText(proposal.insertion)}</dd>
        </div>
      ) : null}
      {proposal.goal_provenance ? (
        <div>
          <dt className="font-medium text-gray-500 dark:text-gray-400">{t("goal_provenance_label")}</dt>
          <dd title={proposal.goal_provenance.prompt_snapshot.prompt || undefined}>
            {t("goal_provenance_value", { id: proposal.goal_provenance.chat_goal_id })}
          </dd>
        </div>
      ) : null}
    </dl>
  )
}

function proposalDependencyLabels(proposal: ChatProposal) {
  const requirementDetails = proposalDependencyRequirementLabels(proposal.dependency_requirements || [])
  const labels = [...(proposal.dependency_slugs || []), ...(proposal.depends_on_job_ids || []).map((id) => `JOB-${id}`)].map(
    (target) => requirementDetails.get(target) || target
  )
  return [...labels, ...(proposal.depends_on_epic_ids || []).map((id) => `EPIC-${id}`)]
}

function proposalDependencyRequirementLabels(requirements: ChatProposalDependencyRequirement[]) {
  return new Map(
    requirements.map((requirement) => {
      const target = requirement.job_id != null ? `JOB-${requirement.job_id}` : requirement.proposal_slug || i18n.t("chat:dependency")
      return [target, `${target} (${dependencyRequirementLabel(requirement)})`]
    })
  )
}

function childDependencyToProposalDependency(dependency: NonNullable<ChatProposalChild["dependency_details"]>[number]): ChatProposalDependency {
  return {
    slug: dependency.slug,
    title: dependency.materialized_label || dependency.title,
    state: dependency.confirmed ? "confirmed" : "proposed",
    confirmed: dependency.confirmed,
    materialized_label: dependency.materialized_label,
    materialized_path: dependency.materialized_path
  }
}

function childProposalDependencies(child: ChatProposalChild) {
  const dependencies = new Map<string, ChatProposalDependency>()
  const detailDependencies = child.dependency_details || []
  const jobIds = child.depends_on_job_ids || []
  const proposalSlugs = child.dependencies || []

  detailDependencies.forEach((dependency) => {
    dependencies.set(dependency.slug, childDependencyToProposalDependency(dependency))
  })
  jobIds.forEach((id) => {
    const slug = `JOB-${id}`
    if (dependencies.has(slug)) return
    dependencies.set(slug, {
      slug,
      title: slug,
      state: "confirmed",
      confirmed: true,
      materialized_label: slug,
      materialized_path: `/jobs/${id}`
    })
  })
  proposalSlugs.forEach((slug) => {
    if (dependencies.has(slug)) return
    dependencies.set(slug, {
      slug,
      title: slug,
      state: "proposed",
      confirmed: false,
      materialized_path: null
    })
  })
  return Array.from(dependencies.values())
}

function ProposalChildDependencyStrip({ child, prefix }: { child: ChatProposalChild; prefix: string }) {
  const dependencies = childProposalDependencies(child)
  if (dependencies.length === 0) return null

  return <ProposalDependencyStrip dependencies={dependencies} hasDependencies prefix={prefix} requirements={child.dependency_requirements || []} />
}

function ProposalChildren({
  children,
  chatId,
  media,
  parentProposed,
  mutation,
  prefix,
  previewPanels,
  onEdit
}: {
  children: ChatProposalChild[]
  chatId: string | number
  media?: ChatMediaPayload
  parentProposed: boolean
  mutation: UseMutationResult<ChatPayload | ChatProposalMutationPayload, Error, ProposalActionInput>
  prefix: string
  previewPanels: ChatPreviewPanel[]
  onEdit: (child: ChatProposalChild) => void
}) {
  const { t } = useT("chat")

  if (children.length === 0) return null
  return (
    <div className="mt-4 divide-y divide-gray-100 rounded border border-gray-200 dark:divide-gray-800 dark:border-gray-700">
      {children.map((child) => (
        <details className="group" key={child.id}>
          <summary className="flex cursor-pointer items-center gap-3 px-3 py-2 text-sm hover:bg-gray-50 dark:hover:bg-gray-800">
            <span className="text-gray-400 group-open:rotate-90 dark:text-gray-500">▸</span>
            <span className="min-w-0 flex-1 truncate font-medium text-gray-900 dark:text-gray-100">{child.title}</span>
            {child.proposed ? null : (
              <span className="shrink-0 rounded bg-surface-raised px-2 py-0.5 text-xs font-medium text-text-secondary">
                {child.state_label || humanizeProposalValue(child.state)}
              </span>
            )}
            {child.proposed && parentProposed ? (
              <ProposalEditButton
                label={`Edit ${child.slug}`}
                onClick={(event) => {
                  event.stopPropagation()
                  onEdit(child)
                }}
              />
            ) : null}
          </summary>
          <div className="border-t border-border px-8 py-3 text-sm text-text-primary">
            <div className="flex flex-wrap items-center gap-2 text-xs text-text-secondary">
              <span className="font-mono">{child.slug}</span>
              <span>{child.repository_slug || t("no_repository_attached")}</span>
              {child.provider_setting && child.provider_setting !== "default" ? (
                <span className="shrink-0 rounded bg-surface-raised px-2 py-0.5 text-xs font-medium text-text-secondary">
                  {t("proposal_provider")}: {child.provider_setting}
                </span>
              ) : null}
              <span className="shrink-0 rounded bg-surface-raised px-2 py-0.5 text-xs font-medium capitalize text-text-secondary">
                {t("proposal_priority")}: {child.priority || "medium"}
              </span>
              {plannedExecutionCapabilitiesText(child.planned_execution) ? (
                <span className="shrink-0 rounded bg-surface-raised px-2 py-0.5 text-xs font-medium text-text-secondary">
                  {t("proposal_capabilities")}: {plannedExecutionCapabilitiesText(child.planned_execution)}
                </span>
              ) : null}
            </div>
            <ProposalBody body={child.body} bodyPath={child.body_path} className="chat-prose mt-2 text-sm text-text-primary" />
            {child.goal_provenance ? (
              <div className="mt-2 text-xs text-text-secondary" title={child.goal_provenance.prompt_snapshot.prompt || undefined}>
                {t("goal_provenance_value", { id: child.goal_provenance.chat_goal_id })}
              </div>
            ) : null}
            <ProposalMediaTiles media={media} mediaIds={child.media_ids || []} previewPanels={previewPanels} />
            <ProposalChildDependencyStrip child={child} prefix={prefix} />
            {child.proposed && parentProposed ? (
              <div className="mt-3">
                <Button
                  disabled={mutation.isPending}
                  onClick={() => mutation.mutate({ action: "reject", path: proposalChildWithActionPaths(child, chatId).app_reject_path })}
                  size="sm"
                  type="button"
                  variant="danger"
                >
                  Reject child Job
                </Button>
              </div>
            ) : null}
          </div>
        </details>
      ))}
    </div>
  )
}
