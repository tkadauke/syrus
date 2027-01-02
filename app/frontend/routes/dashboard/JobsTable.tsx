import { useTableSelection } from "./actionBindings"
import {
  SortableColumnHeader,
  TimestampCell,
  useMediaQuery,
  ExternalMetadataLink,
  ExternalPrBadge,
  MetadataLine,
  DashboardJobStatus,
  OwnerBadge,
  PendingJobTitle,
  RepositorySlugLink,
  WorkflowBadges,
  WorkflowTriggerPill
} from "./components"
import { RelativeTimestamp } from "../../components/RelativeTimestamp"
import { resolveJobStatus } from "../../lib/workStatus"
import { formatRelativeDate } from "../../lib/relativeTime"
import { translateBlockedReason } from "../../lib/translateBlockedReason"
import { linkifySlugs } from "../../lib/linkifySlugs"
import { bulkButtonClass, columnAriaSort, formatCurrency, humanizeOption, jobDateValue, withRoutePrefix } from "./helpers"
import type { DashboardSortState } from "./helpers"
import { useMutation, useQueryClient } from "@tanstack/react-query"
import { Fragment, useEffect, useMemo, useRef, useState, type MouseEvent, type ReactNode } from "react"
import { Link, useNavigate } from "react-router-dom"
import { useT } from "../../hooks/useT"
import { Button, buttonClasses } from "../../components/Button"
import { CopyableSlug } from "../../components/CopyableSlug"
import { SlugHoverCard } from "../../components/SlugHoverCard"
import { ChevronIcon } from "../../components/ChevronIcon"
import { Checkbox } from "../../components/Checkbox"
import { DataTable, Select } from "../../components/ui"
import { useOrderedColumns } from "./useOrderedColumns"
import { PrHoverCard } from "../../components/PrHoverCard"
import { NoticeToast } from "../../components/NoticeToast"
import { StartBlockedReasonPill } from "../../components/StartBlockedReasonPill"
import { ProviderAvailabilityWarning, ProviderMismatchPill } from "../../components/ProviderAvailabilityWarning"
import { ProposerAttribution } from "../../components/ProposerAttribution"
import { PILL_TONE_CLASSES, StatusPill, TonePill, type PillTone } from "../../components/StatusPill"
import {
  bulkDashboardJobs,
  unpauseDashboardJob,
  type DashboardBulkJobAction,
  type DashboardJobItem,
  type DashboardLandingQueueEntry,
  type DashboardLandingQueueStatus,
  type DashboardPayload
} from "../../api/dashboard"
import { type LandingQueueBlockerJob } from "../../api/jobs"
import { LandingLanesStrip } from "../LandingLanes"
import { errorMessage } from "../../lib/errorMessage"
import { useConfirm } from "../../hooks/useConfirm"
import { createDashboardJobNavigationContext, jobNavigationHref, storeJobNavigationContext } from "../../lib/jobNavigationContext"
import { PluginUiSlotCarousel, type UiSlotPanel } from "../../pluginUiSlots"

// Dashboard jobs table extracted from Dashboard.tsx: JobsDashboardTable and its
// subtree — the desktop jobs table, the landing-queue grouping/topology, the
// per-job cells, and the mobile jobs list. Entry point rendered by the table
// view. Depends only on leaf modules and shared UI imports.

export function JobsDashboardTable({
  items,
  groupBy,
  columns,
  controls,
  landingQueueEntries,
  landingQueueVisible = false,
  landingQueueStatus,
  onReorderColumns,
  prefix,
  reorderPending,
  sortState,
  t,
  uiPanels
}: {
  groupBy?: string | null
  items: DashboardJobItem[]
  columns: string[]
  controls: DashboardPayload["controls"]
  landingQueueEntries: DashboardLandingQueueEntry[]
  landingQueueVisible?: boolean
  landingQueueStatus?: DashboardLandingQueueStatus | null
  onReorderColumns?: (nextOrder: string[]) => void
  prefix: string
  reorderPending?: boolean
  sortState: DashboardSortState
  t: (key: string, opts?: Record<string, unknown>) => string
  uiPanels?: UiSlotPanel[]
}) {
  const groups = useMemo(() => {
    const labels = new Map<number, string>()
    for (const job of items) {
      if (groupBy === "repository") labels.set(job.id, job.repository.slug)
      if (groupBy === "priority") labels.set(job.id, t("priority_values." + job.priority))
      if (groupBy === "state") labels.set(job.id, t("status." + job.state, { ns: "common", defaultValue: humanizeOption(job.state) }))
    }
    return labels
  }, [items, groupBy, t])
  const [selectedIds, setSelectedIds] = useState<Set<number>>(() => new Set())
  const visibleIds = useMemo(() => items.map((item) => item.id), [items])
  const landingQueueGroups = useMemo(() => groupByLandingQueueEntry(items, landingQueueEntries, t), [items, landingQueueEntries, t])
  const selectable =
    sortState.column === "landing_queue_position"
      ? landingQueueGroups.flatMap((group) => group.rows.flatMap((row) => (row.kind === "approved" ? [row.job] : [])))
      : items
  const selectedArray = useTableSelection(selectable, selectedIds, setSelectedIds)
  const allSelected = visibleIds.length > 0 && visibleIds.every((id) => selectedIds.has(id))

  useEffect(() => {
    setSelectedIds((current) => {
      const visible = new Set(visibleIds)
      const next = new Set(Array.from(current).filter((id) => visible.has(id)))
      return next.size === current.size ? current : next
    })
  }, [visibleIds])

  function toggleAll() {
    setSelectedIds((current) => {
      if (allSelected) return new Set()
      return new Set([...Array.from(current), ...visibleIds])
    })
  }

  function toggleOne(id: number) {
    setSelectedIds((current) => {
      const next = new Set(current)
      if (next.has(id)) next.delete(id)
      else next.add(id)
      return next
    })
  }

  return (
    <div className="space-y-3">
      <BulkJobActions onClear={() => setSelectedIds(new Set())} controls={controls} items={items} selectedIds={selectedArray} />
      {landingQueueVisible ? (
        <LandingLanesStrip
          fallback={landingQueueStatus ? <LandingQueueSummary status={landingQueueStatus} prefix={prefix} /> : null}
          prefix={prefix}
          status={landingQueueStatus}
        />
      ) : landingQueueStatus ? (
        <LandingQueueSummary status={landingQueueStatus} prefix={prefix} />
      ) : null}
      <JobDashboardNoticePanels panels={uiPanels} prefix={prefix} t={t} />
      <JobsTable
        groups={groups}
        allSelected={allSelected}
        columns={columns}
        items={items}
        landingQueueGroups={landingQueueGroups}
        onReorderColumns={onReorderColumns}
        onToggleAll={toggleAll}
        onToggleOne={toggleOne}
        prefix={prefix}
        reorderPending={reorderPending}
        requiredColumns={controls.columns.required.map((column) => column.key)}
        selectedIds={selectedIds}
        sortState={sortState}
        t={t}
      />
    </div>
  )
}

export function JobDashboardNoticePanels({
  compact = false,
  panels,
  prefix,
  t
}: {
  compact?: boolean
  panels?: UiSlotPanel[]
  prefix: string
  t: (key: string, opts?: Record<string, unknown>) => string
}) {
  return (
    <PluginUiSlotCarousel
      labels={{
        region: t("notice_panels"),
        position: (index, count) => t("notice_position", { index, count }),
        previous: t("previous_notice"),
        next: t("next_notice")
      }}
      panels={panels}
      props={{ prefix, compact }}
    />
  )
}

function LandingQueueSummary({ status, prefix }: { status: DashboardLandingQueueStatus; prefix: string }) {
  const toneClasses =
    status.tone === "danger"
      ? "border-red-200 bg-red-50 text-red-900 dark:border-red-900/60 dark:bg-red-950/40 dark:text-red-100"
      : status.tone === "warning"
        ? "border-amber-200 bg-amber-50 text-amber-900 dark:border-amber-900/60 dark:bg-amber-950/40 dark:text-amber-100"
        : "border-info/30 bg-info/10 text-info"

  return (
    <section className={`rounded border px-4 py-3 text-sm ${toneClasses}`} role="status">
      <div className="font-semibold">{status.title}</div>
      <p className="mt-1">{status.summary}</p>
      {status.links && status.links.length > 0 ? (
        <div className="mt-2 flex flex-wrap gap-2">
          {status.links.map((link) => (
            <Link
              className="font-semibold underline decoration-current/40 underline-offset-2 hover:decoration-current"
              key={`${link.label}-${link.path}`}
              to={withRoutePrefix(link.path, prefix)}
            >
              {link.label}
            </Link>
          ))}
        </div>
      ) : null}
    </section>
  )
}

const BULK_TOOLBAR_CLASS =
  "flex flex-wrap items-center justify-between gap-3 rounded border border-gray-200 bg-gray-50 px-3 py-2 text-sm dark:border-gray-700 dark:bg-gray-900"

function BulkJobActions({
  controls,
  items,
  selectedIds,
  onClear
}: {
  onClear: () => void
  controls: DashboardPayload["controls"]
  items: DashboardJobItem[]
  selectedIds: number[]
}) {
  const { t } = useT("dashboard")
  const { confirm, dialog } = useConfirm()
  const queryClient = useQueryClient()
  const [notice, setNotice] = useState<string | null>(null)
  const [ownerUserId, setOwnerUserId] = useState("")
  const [priority, setPriority] = useState("medium")
  const [progress, setProgress] = useState<{ action: DashboardBulkJobAction; completed: number; total: number } | null>(null)
  const [cancellationRequested, setCancellationRequested] = useState(false)
  const cancelRequestedRef = useRef(false)
  const action = useMutation({
    mutationFn: async ({ bulkAction, jobIds }: { bulkAction: DashboardBulkJobAction; jobIds: number[] }) => {
      let lastMessage = ""
      let processed = 0
      let succeeded = 0
      let failed = 0

      for (const jobId of jobIds) {
        if (cancelRequestedRef.current) break

        try {
          const payload = await bulkDashboardJobs({
            job_ids: [jobId],
            bulk_action: bulkAction,
            owner_user_id: bulkAction === "assign_owner" && ownerUserId ? Number(ownerUserId) : undefined,
            priority: bulkAction === "set_priority" ? priority : undefined
          })
          lastMessage = payload.message
          void queryClient.invalidateQueries({ queryKey: ["dashboard", "chrome"] })
          succeeded += payload.affected_job_ids?.length ?? 1
          failed += payload.skipped_job_ids?.length ?? 0
        } catch (_error) {
          failed += 1
        }

        processed += 1
        setProgress({ action: bulkAction, completed: succeeded, total: jobIds.length })
      }

      return { bulkAction, canceled: cancelRequestedRef.current, failed, lastMessage, processed, succeeded, total: jobIds.length }
    },
    onSuccess: (result) => {
      if (result.canceled) setNotice(t("bulk_action_canceled", { completed: result.processed, total: result.total }))
      else if (result.failed > 0) setNotice(t("bulk_action_partial", { failed: result.failed, succeeded: result.succeeded, total: result.total }))
      else if (result.bulkAction === "close" && result.succeeded > 1) setNotice(t("bulk_close_success_other", { count: result.succeeded }))
      else setNotice(result.lastMessage)
    },
    onSettled: () => {
      setProgress(null)
      setCancellationRequested(false)
      cancelRequestedRef.current = false
    }
  })
  const disabled = selectedIds.length === 0 || action.isPending
  const selectedJobs = useMemo(() => {
    const ids = new Set(selectedIds)
    return items.filter((item) => ids.has(item.id))
  }, [items, selectedIds])
  const canRun = useMemo(() => {
    const selected = selectedJobs.length > 0 ? selectedJobs : []
    const allSelectedCan = (bulkAction: DashboardBulkJobAction) =>
      selected.length > 0 && selected.every((job) => dashboardJobBulkActionApplies(job, bulkAction))

    return {
      retry: allSelectedCan("retry"),
      release_from_backlog: allSelectedCan("release_from_backlog"),
      move_to_backlog: allSelectedCan("move_to_backlog"),
      pause: allSelectedCan("pause"),
      unpause: allSelectedCan("unpause"),
      claim: allSelectedCan("claim"),
      release_claim: allSelectedCan("release_claim"),
      assign_owner: allSelectedCan("assign_owner"),
      set_priority: allSelectedCan("set_priority"),
      approve: allSelectedCan("approve"),
      accept_triage: allSelectedCan("accept_triage"),
      close: allSelectedCan("close")
    }
  }, [selectedJobs])

  async function run(bulkAction: DashboardBulkJobAction) {
    setNotice(null)
    if (
      bulkAction === "close" &&
      !(await confirm({ message: t(selectedIds.length === 1 ? "close_confirm_one" : "close_confirm_other", { count: selectedIds.length }), destructive: true }))
    )
      return
    if (bulkAction === "move_to_backlog" && !(await confirm({ message: t("move_to_backlog_confirm", { count: selectedIds.length }), destructive: false })))
      return
    const jobIds = [...selectedIds]
    cancelRequestedRef.current = false
    setCancellationRequested(false)
    setProgress({ action: bulkAction, completed: 0, total: jobIds.length })
    action.mutate({ bulkAction, jobIds })
  }

  if (progress) {
    return (
      <div className={BULK_TOOLBAR_CLASS} role="status">
        <div className="inline-flex items-center gap-2 font-medium text-gray-900 dark:text-gray-100">
          <span
            aria-hidden="true"
            className="inline-block h-4 w-4 shrink-0 animate-spin rounded-full border-2 border-gray-300 border-t-gray-600 dark:border-gray-700 dark:border-t-gray-200"
          />
          <span>{t(`bulk_progress.${progress.action}`, { completed: progress.completed, total: progress.total })}</span>
        </div>
        <button
          className={bulkButtonClass(cancellationRequested)}
          disabled={cancellationRequested}
          onClick={() => {
            cancelRequestedRef.current = true
            setCancellationRequested(true)
          }}
          type="button"
        >
          {t(cancellationRequested ? "canceling" : "cancel")}
        </button>
      </div>
    )
  }

  if (selectedIds.length === 0) {
    return (
      <>
        {dialog}
        <NoticeToast message={notice} onDismiss={() => setNotice(null)} />
      </>
    )
  }

  return (
    <div className={BULK_TOOLBAR_CLASS}>
      <div>
        <span className="font-medium text-gray-900 dark:text-gray-100">{t("selected_count", { count: selectedIds.length })}</span>
        <Button className="ml-2 lg:hidden" onClick={onClear} size="sm" variant="secondary">
          {t("clear_selection")}
        </Button>
        <NoticeToast message={notice} onDismiss={() => setNotice(null)} />
        {action.isError ? (
          <span className="ml-3 text-red-700 dark:text-red-300" role="alert">
            {errorMessage(action.error, t("bulk_action_error"))}
          </span>
        ) : null}
      </div>
      <div className="flex flex-wrap gap-2">
        {canRun.retry ? (
          <button className={bulkButtonClass(disabled)} disabled={disabled} onClick={() => run("retry")} type="button">
            {t("retry")}
          </button>
        ) : null}
        {canRun.release_from_backlog ? (
          <button className={bulkButtonClass(disabled)} disabled={disabled} onClick={() => run("release_from_backlog")} type="button">
            {t("release_from_backlog")}
          </button>
        ) : null}
        {canRun.move_to_backlog ? (
          <button className={bulkButtonClass(disabled)} disabled={disabled} onClick={() => run("move_to_backlog")} type="button">
            {t("move_to_backlog")}
          </button>
        ) : null}
        {canRun.pause ? (
          <button className={bulkButtonClass(disabled)} disabled={disabled} onClick={() => run("pause")} type="button">
            {t("pause")}
          </button>
        ) : null}
        {canRun.unpause ? (
          <button className={bulkButtonClass(disabled)} disabled={disabled} onClick={() => run("unpause")} type="button">
            {t("unpause")}
          </button>
        ) : null}
        {canRun.claim ? (
          <button className={bulkButtonClass(disabled)} disabled={disabled} onClick={() => run("claim")} type="button">
            {t("claim")}
          </button>
        ) : null}
        {canRun.release_claim ? (
          <button className={bulkButtonClass(disabled)} disabled={disabled} onClick={() => run("release_claim")} type="button">
            {t("release")}
          </button>
        ) : null}
        {canRun.assign_owner ? (
          <>
            <Select
              aria-label={t("assign_owner")}
              className="px-2 py-1 text-xs"
              disabled={disabled}
              fullWidth={false}
              onChange={(event) => setOwnerUserId(event.target.value)}
              value={ownerUserId}
            >
              <option value="">{t("assign_owner")}</option>
              {controls.owners.map((owner) => (
                <option key={owner.id} value={owner.id}>
                  {owner.label}
                </option>
              ))}
            </Select>
            <button className={bulkButtonClass(disabled || !ownerUserId)} disabled={disabled || !ownerUserId} onClick={() => run("assign_owner")} type="button">
              {t("assign")}
            </button>
          </>
        ) : null}
        {canRun.set_priority ? (
          <>
            <Select
              aria-label={t("priority")}
              className="px-2 py-1 text-xs"
              disabled={disabled}
              fullWidth={false}
              onChange={(event) => setPriority(event.target.value)}
              value={priority}
            >
              {(
                controls.priorities ?? [
                  { value: "urgent", label: t("priority_values.urgent") },
                  { value: "high", label: t("priority_values.high") },
                  { value: "medium", label: t("priority_values.medium") },
                  { value: "low", label: t("priority_values.low") }
                ]
              ).map((option) => (
                <option key={option.value} value={option.value}>
                  {t(`priority_values.${option.value}`, { defaultValue: option.label })}
                </option>
              ))}
            </Select>
            <button className={bulkButtonClass(disabled)} disabled={disabled} onClick={() => run("set_priority")} type="button">
              {t("set_priority")}
            </button>
          </>
        ) : null}
        {canRun.approve ? (
          <button className={bulkButtonClass(disabled)} disabled={disabled} onClick={() => run("approve")} type="button">
            {t("approve")}
          </button>
        ) : null}
        {canRun.accept_triage ? (
          <button className={bulkButtonClass(disabled)} disabled={disabled} onClick={() => run("accept_triage")} type="button">
            {t("accept_triage")}
          </button>
        ) : null}
        {canRun.close ? (
          <button className={bulkButtonClass(disabled, "danger")} disabled={disabled} onClick={() => run("close")} type="button">
            {t("close_action")}
          </button>
        ) : null}
      </div>
      {dialog}
    </div>
  )
}

function dashboardJobBulkActionApplies(job: DashboardJobItem, bulkAction: DashboardBulkJobAction) {
  return Boolean(job.bulk_actions?.[bulkAction])
}

// Group key for the landing-queue delineation: one key per *landing unit*.
// An Epic lands atomically (a merge-train), so all its jobs share a key; a
// bundled epicless job lands atomically too (a job-bundle merge-train), so
// its members share a key; an unbundled epicless job lands on its own, so it
// gets its own key (a "single-job epic"). Sorted by queue position, the
// separators then trace the relative order of lands within a repository.
export function epicGroupKey(job: DashboardJobItem) {
  if (job.epic) return `epic-${job.epic.id}`
  const bundleId = job.landing_queue_entry_key?.match(/^job_bundle:(.+)$/)?.[1]
  if (bundleId) return `bundle-${bundleId}`
  return `job-${job.id}`
}

function isMultiJobGroupKey(key: string) {
  return key.startsWith("epic-") || key.startsWith("bundle-")
}

// Same idea as isMultiJobGroupKey, but for `landing_queue_entry_key`-shaped
// keys (colon-separated, e.g. "epic:5" / "job_bundle:5") as used by
// DashboardLandingQueueEntry.key rather than the dash-separated keys above.
function isMultiJobLandingUnitKey(key: string) {
  return key.startsWith("epic:") || key.startsWith("job_bundle:")
}

// True when this row begins a new landing unit relative to the previous row,
// but only at multi-job group boundaries (Epics and job bundles) —
// consecutive standalone (epicless, unbundled) jobs are the same kind of
// landing unit and do not get a separator between them. Only meaningful when
// the list is ordered by queue position.
export function startsNewEpicGroup(items: DashboardJobItem[], index: number, enabled: boolean) {
  if (!enabled || index === 0) return false
  const currentKey = epicGroupKey(items[index])
  const prevKey = epicGroupKey(items[index - 1])
  if (currentKey === prevKey) return false
  return isMultiJobGroupKey(currentKey) || isMultiJobGroupKey(prevKey)
}

function JobsTable({
  groups,
  items,
  columns,
  landingQueueGroups,
  onReorderColumns,
  reorderPending,
  requiredColumns,
  selectedIds,
  allSelected,
  onToggleAll,
  onToggleOne,
  prefix,
  sortState,
  t
}: {
  groups: Map<number, string>
  items: DashboardJobItem[]
  columns: string[]
  landingQueueGroups: LandingQueueDisplayGroup[]
  onReorderColumns?: (nextOrder: string[]) => void
  reorderPending?: boolean
  requiredColumns: string[]
  selectedIds: Set<number>
  allSelected: boolean
  onToggleAll: () => void
  onToggleOne: (id: number) => void
  prefix: string
  sortState: DashboardSortState
  t: (key: string, opts?: Record<string, unknown>) => string
}) {
  const isDesktop = useMediaQuery("(min-width: 1024px)", true)
  const tableColumns = useMemo(() => columns.filter((column) => column !== "landing_queue_wait_reason"), [columns])
  const { dragOverKey, dragProps, draggable, orderedColumns } = useOrderedColumns({
    columns: tableColumns,
    onReorderColumns,
    reorderPending,
    requiredColumns
  })
  // Only group by Epic when the rows are actually in queue order — in any
  // other sort the Epics aren't contiguous, so a separator would mislead.
  const groupByEpic = sortState.column === "landing_queue_position"
  const [expandedBlockerGroups, setExpandedBlockerGroups] = useState<Set<string>>(() => new Set())

  useEffect(() => {
    setExpandedBlockerGroups((current) => {
      const visibleKeys = new Set(landingQueueGroups.map((group) => group.key))
      const next = new Set(Array.from(current).filter((key) => visibleKeys.has(key)))
      return next.size === current.size ? current : next
    })
  }, [landingQueueGroups])

  function toggleBlockerGroup(key: string) {
    setExpandedBlockerGroups((current) => {
      const next = new Set(current)
      if (next.has(key)) next.delete(key)
      else next.add(key)
      return next
    })
  }

  if (!isDesktop) {
    return (
      <MobileJobsList
        groups={groups}
        expandedBlockerGroups={expandedBlockerGroups}
        groupByEpic={groupByEpic}
        items={items}
        landingQueueGroups={landingQueueGroups}
        onToggleBlockers={toggleBlockerGroup}
        onToggleOne={onToggleOne}
        prefix={prefix}
        selectedIds={selectedIds}
      />
    )
  }

  return (
    <DataTable.Root>
      <DataTable.Header>
        <DataTable.Row>
          {orderedColumns.map((column) => (
            <DataTable.HeadCell
              aria-sort={columnAriaSort("job", column, sortState)}
              checkbox={column === "checkbox"}
              className={dragOverKey === column ? "outline outline-2 -outline-offset-2 outline-brand" : undefined}
              key={column}
              title={column === "commits_behind_base" ? t("column_label.commits_behind_base_tooltip") : undefined}
              {...(draggable(column) ? dragProps(column) : {})}
            >
              {column === "checkbox" ? (
                <Checkbox aria-label={t("select_all_jobs")} checked={allSelected} onChange={onToggleAll} />
              ) : (
                <SortableColumnHeader column={column} sortState={sortState} subject="job" />
              )}
            </DataTable.HeadCell>
          ))}
        </DataTable.Row>
      </DataTable.Header>
      <DataTable.Body>
        {groupByEpic
          ? landingQueueGroups.map((group, index) => (
              <LandingQueueJobGroup
                columns={orderedColumns}
                expanded={expandedBlockerGroups.has(group.key)}
                group={group}
                key={group.key}
                onToggleBlockers={toggleBlockerGroup}
                onToggleOne={onToggleOne}
                prefix={prefix}
                selectedIds={selectedIds}
                topSeparator={index > 0 && (isMultiJobLandingUnitKey(group.key) || isMultiJobLandingUnitKey(landingQueueGroups[index - 1].key))}
              />
            ))
          : items.map((job, index) => {
              const separatorClass = startsNewEpicGroup(items, index, groupByEpic) ? "border-t-4 border-gray-300 dark:border-gray-600" : ""
              const urgentClass = job.priority === "urgent" ? "bg-danger-surface" : ""
              return (
                <Fragment key={job.id}>
                  {groups.has(job.id) && (!index || groups.get(job.id) !== groups.get(items[index - 1].id)) && (
                    <DataTable.Row groupHeader>
                      <DataTable.Cell colSpan={orderedColumns.length} className="bg-surface-raised px-4 py-2 text-sm font-semibold">
                        {groups.get(job.id)}
                      </DataTable.Cell>
                    </DataTable.Row>
                  )}
                  <DataTable.Row className={[separatorClass, urgentClass].filter(Boolean).join(" ") || undefined} key={job.id}>
                    {orderedColumns.map((column) => (
                      <JobCell
                        column={column}
                        job={job}
                        key={column}
                        navigationItems={items}
                        onToggleOne={onToggleOne}
                        prefix={prefix}
                        selected={selectedIds.has(job.id)}
                      />
                    ))}
                  </DataTable.Row>
                </Fragment>
              )
            })}
      </DataTable.Body>
    </DataTable.Root>
  )
}

type LandingQueueApprovedRow = {
  kind: "approved"
  id: number
  job: DashboardJobItem
}

type LandingQueueBlockerRow = {
  kind: "blocker"
  id: number
  job: LandingQueueBlockerJob
  attribution: string | null
}

type LandingQueueDisplayRow = LandingQueueApprovedRow | LandingQueueBlockerRow

type LandingQueueDisplayGroup = {
  key: string
  jobs: DashboardJobItem[]
  blockerJobs: LandingQueueBlockerRow[]
  rows: LandingQueueDisplayRow[]
}

function LandingQueueJobGroup({
  columns,
  expanded,
  group,
  onToggleBlockers,
  onToggleOne,
  prefix,
  selectedIds,
  topSeparator
}: {
  columns: string[]
  expanded: boolean
  group: LandingQueueDisplayGroup
  onToggleBlockers: (key: string) => void
  onToggleOne: (id: number) => void
  prefix: string
  selectedIds: Set<number>
  topSeparator: boolean
}) {
  const { t } = useT("dashboard")
  const blockerCount = group.blockerJobs.length
  const rows = expanded ? group.rows : group.rows.filter((row) => row.kind === "approved")

  return (
    <>
      {blockerCount > 0 ? (
        <DataTable.Row className={topSeparator ? "border-t-4 border-gray-300 dark:border-gray-600" : undefined} groupHeader>
          <DataTable.Cell className="bg-gray-50 px-4 py-2 dark:bg-gray-950/40" colSpan={columns.length}>
            <button
              aria-expanded={expanded}
              className="inline-flex items-center gap-2 rounded px-1 py-0.5 text-xs font-semibold text-gray-600 hover:text-gray-900 focus:outline-none focus-visible:ring-2 focus-visible:ring-brand dark:text-gray-300 dark:hover:text-gray-100"
              onClick={() => onToggleBlockers(group.key)}
              type="button"
            >
              <span aria-hidden="true">{expanded ? "▼" : "▶"}</span>
              <span>{t(blockerCount === 1 ? "blocker_one" : "blocker_other", { count: blockerCount })}</span>
            </button>
          </DataTable.Cell>
        </DataTable.Row>
      ) : null}
      {rows.map((row, index) => {
        const separatorClass = blockerCount === 0 && topSeparator && index === 0 ? "border-t-4 border-gray-300 dark:border-gray-600" : undefined
        if (row.kind === "blocker") {
          return (
            <DataTable.Row
              className={`bg-gray-50/70 text-gray-500 dark:bg-gray-950/30 dark:text-gray-400${separatorClass ? ` ${separatorClass}` : ""}`}
              key={`blocker-${group.key}-${row.id}`}
            >
              {columns.map((column) => (
                <LandingQueueBlockerCell column={column} job={row.job} attribution={row.attribution} key={column} prefix={prefix} />
              ))}
            </DataTable.Row>
          )
        }

        const urgentClass = row.job.priority === "urgent" ? "bg-danger-surface" : ""
        return (
          <DataTable.Row className={[separatorClass, urgentClass].filter(Boolean).join(" ") || undefined} key={row.job.id}>
            {columns.map((column) => (
              <JobCell
                column={column}
                job={row.job}
                key={column}
                navigationItems={group.jobs}
                onToggleOne={onToggleOne}
                prefix={prefix}
                selected={selectedIds.has(row.job.id)}
              />
            ))}
          </DataTable.Row>
        )
      })}
    </>
  )
}

function LandingQueueBlockerCell({
  job,
  column,
  attribution,
  prefix
}: {
  job: LandingQueueBlockerJob
  column: string
  attribution: string | null
  prefix: string
}) {
  const { t } = useT("dashboard")
  if (column === "checkbox") return <DataTable.Cell className="align-top" />
  if (column === "landing_queue_position") return <DataTable.Cell />
  if (column === "landing_queue_blocked_reason") return <DataTable.Cell />
  if (column === "landing_queue_wait_reason") return <DataTable.Cell />
  if (column === "issue" || column === "title") {
    return (
      <DataTable.Cell className="max-w-md">
        <Link className="font-medium text-brand hover:underline" to={withRoutePrefix(job.job_path, prefix)}>
          {job.title}
        </Link>
        <div className="mt-1 flex flex-wrap items-center gap-1 text-xs text-gray-500 dark:text-gray-400">
          <SlugHoverCard id={job.id} kind="job">
            <CopyableSlug slug={`JOB-${job.id}`} />
          </SlugHoverCard>
          {job.pr_number && job.pr_path ? (
            <PrHoverCard jobId={job.id} prNumber={job.pr_number} prUrl={job.pr_path}>
              <ExternalMetadataLink href={job.pr_path}>PR #{job.pr_number}</ExternalMetadataLink>
            </PrHoverCard>
          ) : null}
          {job.pr_is_external ? <ExternalPrBadge external={job.pr_is_external} /> : null}
          {attribution ? (
            <span className="rounded border border-gray-200 px-1.5 py-0.5 text-2xs text-gray-500 dark:border-gray-700 dark:text-gray-400">{attribution}</span>
          ) : null}
        </div>
      </DataTable.Cell>
    )
  }
  if (column === "state") {
    return (
      <DataTable.Cell>
        <DashboardJobStatus job={job} />
      </DataTable.Cell>
    )
  }
  if (column === "repository") {
    return (
      <DataTable.Cell>
        <RepositorySlugLink
          className="font-mono text-xs text-gray-600 hover:text-brand hover:underline dark:text-gray-300"
          prefix={prefix}
          repository={job.repository}
        />
      </DataTable.Cell>
    )
  }
  if (column === "latest") {
    if (job.latest_workflow_id == null) return <DataTable.Cell />
    return (
      <DataTable.Cell aria-label={t("latest_workflow_aria", { trigger: job.latest_workflow_trigger_kind ?? "", state: job.latest_workflow_state ?? "" })}>
        <WorkflowBadges
          state={job.latest_workflow_state ?? ""}
          triggerAriaPrefix={t("latest_workflow_trigger_aria")}
          triggerKind={job.latest_workflow_trigger_kind}
        />
      </DataTable.Cell>
    )
  }
  if (column === "started" || column === "started_at") return <TimestampCell value={job.started_at} />
  if (column === "created_at") return <TimestampCell value={job.created_at} />
  if (column === "commits_behind_base") return <DataTable.Cell />

  return <DataTable.Cell className="text-gray-400 dark:text-gray-500">-</DataTable.Cell>
}

function groupByLandingQueueEntry(
  items: DashboardJobItem[],
  entries: DashboardLandingQueueEntry[],
  t: (key: string, opts?: Record<string, unknown>) => string
) {
  const entriesByKey = new Map(entries.map((entry) => [entry.key, entry]))
  const groups: LandingQueueDisplayGroup[] = []
  const groupsByKey = new Map<string, LandingQueueDisplayGroup>()

  items.forEach((job) => {
    const key = job.landing_queue_entry_key || epicGroupKey(job)
    let group = groupsByKey.get(key)
    if (!group) {
      group = { key, jobs: [], blockerJobs: [], rows: [] }
      groupsByKey.set(key, group)
      groups.push(group)
    }
    group.jobs.push(job)
  })

  groups.forEach((group) => {
    const entry = entriesByKey.get(group.key)
    group.blockerJobs = (entry?.blocker_jobs ?? []).map((job) => ({
      kind: "blocker",
      id: job.id,
      job,
      attribution: blockerAttribution(job, group.key, t)
    }))
    const approvedRows: LandingQueueApprovedRow[] = group.jobs.map((job) => ({ kind: "approved", id: job.id, job }))
    group.rows = topologicalLandingQueueRows([...approvedRows, ...group.blockerJobs], entry)
  })

  return groups
}

function topologicalLandingQueueRows(rows: LandingQueueDisplayRow[], entry?: DashboardLandingQueueEntry) {
  if (!entry) return rows

  const byId = new Map(rows.map((row) => [row.id, row]))
  const originalIndex = new Map(rows.map((row, index) => [row.id, index]))
  const incoming = new Map<number, Set<number>>()
  const outgoing = new Map<number, Set<number>>()

  rows.forEach((row) => {
    incoming.set(row.id, new Set())
    outgoing.set(row.id, new Set())
  })
  entry.dependency_edges.forEach((edge) => {
    if (!byId.has(edge.from_job_id) || !byId.has(edge.to_job_id)) return
    outgoing.get(edge.from_job_id)?.add(edge.to_job_id)
    incoming.get(edge.to_job_id)?.add(edge.from_job_id)
  })

  const ready = rows.filter((row) => incoming.get(row.id)?.size === 0)
  sortLandingQueueRows(ready, originalIndex)
  const ordered: LandingQueueDisplayRow[] = []

  while (ready.length > 0) {
    const row = ready.shift()
    if (!row) break
    ordered.push(row)

    const dependents = Array.from(outgoing.get(row.id) ?? [])
      .map((id) => byId.get(id))
      .filter((dependent): dependent is LandingQueueDisplayRow => dependent != null)
    sortLandingQueueRows(dependents, originalIndex)
    dependents.forEach((dependent) => {
      incoming.get(dependent.id)?.delete(row.id)
      if (incoming.get(dependent.id)?.size === 0) {
        ready.push(dependent)
        sortLandingQueueRows(ready, originalIndex)
      }
    })
  }

  const orderedIds = new Set(ordered.map((row) => row.id))
  return [...ordered, ...rows.filter((row) => !orderedIds.has(row.id))]
}

function sortLandingQueueRows(rows: LandingQueueDisplayRow[], originalIndex: Map<number, number>) {
  rows.sort((left, right) => (originalIndex.get(left.id) ?? 0) - (originalIndex.get(right.id) ?? 0))
}

function blockerAttribution(job: LandingQueueBlockerJob, groupKey: string, t: (key: string, opts?: Record<string, unknown>) => string) {
  if (job.epic_title) return t("epic_attribution", { title: job.epic_title })
  if (job.epic_id != null) return t("epic_attribution_by_id", { id: job.epic_id })
  if (job.bundle_other_job_count != null) {
    return t(job.bundle_other_job_count === 1 ? "bundle_attribution_one" : "bundle_attribution_other", { count: job.bundle_other_job_count })
  }
  if (Object.prototype.hasOwnProperty.call(job, "epic_id") && job.epic_id == null) return t("standalone")
  if (groupKey.startsWith("job:") && groupKey !== `job:${job.id}`) return t("standalone")
  return null
}

function MobileJobsList({
  groups,
  expandedBlockerGroups,
  groupByEpic,
  items,
  landingQueueGroups,
  onToggleBlockers,
  onToggleOne,
  prefix,
  selectedIds
}: {
  groups: Map<number, string>
  expandedBlockerGroups: Set<string>
  groupByEpic: boolean
  items: DashboardJobItem[]
  landingQueueGroups: LandingQueueDisplayGroup[]
  onToggleBlockers: (key: string) => void
  onToggleOne: (id: number) => void
  prefix: string
  selectedIds: Set<number>
}) {
  return (
    <div className="border-y border-border bg-surface sm:rounded sm:border">
      <div className="@container divide-y divide-border">
        {groupByEpic
          ? landingQueueGroups.map((group, index) => (
              <MobileLandingQueueJobGroup
                expanded={expandedBlockerGroups.has(group.key)}
                group={group}
                key={group.key}
                onToggleBlockers={onToggleBlockers}
                onToggleOne={onToggleOne}
                prefix={prefix}
                selectedIds={selectedIds}
                topSeparator={index > 0 && (isMultiJobLandingUnitKey(group.key) || isMultiJobLandingUnitKey(landingQueueGroups[index - 1].key))}
              />
            ))
          : items.map((job, index) => (
              <Fragment key={job.id}>
                {groups.has(job.id) && (!index || groups.get(job.id) !== groups.get(items[index - 1].id)) && (
                  <h3 className="bg-surface-raised px-4 py-2 text-sm font-semibold">{groups.get(job.id)}</h3>
                )}
                <MobileJobRow
                  job={job}
                  key={job.id}
                  navigationItems={items}
                  onToggleOne={onToggleOne}
                  prefix={prefix}
                  selected={selectedIds.has(job.id)}
                  topSeparator={startsNewEpicGroup(items, index, groupByEpic)}
                />
              </Fragment>
            ))}
      </div>
    </div>
  )
}

function MobileLandingQueueJobGroup({
  expanded,
  group,
  onToggleBlockers,
  onToggleOne,
  prefix,
  selectedIds,
  topSeparator
}: {
  expanded: boolean
  group: LandingQueueDisplayGroup
  onToggleBlockers: (key: string) => void
  onToggleOne: (id: number) => void
  prefix: string
  selectedIds: Set<number>
  topSeparator: boolean
}) {
  const { t } = useT("dashboard")
  const blockerCount = group.blockerJobs.length
  const rows = expanded ? group.rows : group.rows.filter((row) => row.kind === "approved")

  return (
    <div className={topSeparator ? "border-t-4 border-gray-300 dark:border-gray-600" : undefined}>
      {blockerCount > 0 ? (
        <div className="bg-gray-50 px-4 py-2 dark:bg-gray-950/40">
          <button
            aria-expanded={expanded}
            className="inline-flex min-h-8 items-center gap-2 rounded px-1 py-0.5 text-xs font-semibold text-gray-600 hover:text-gray-900 focus:outline-none focus-visible:ring-2 focus-visible:ring-brand dark:text-gray-300 dark:hover:text-gray-100"
            onClick={() => onToggleBlockers(group.key)}
            type="button"
          >
            <span aria-hidden="true">{expanded ? "▼" : "▶"}</span>
            <span>{t(blockerCount === 1 ? "blocker_one" : "blocker_other", { count: blockerCount })}</span>
          </button>
        </div>
      ) : null}
      {rows.map((row) =>
        row.kind === "blocker" ? (
          <MobileLandingQueueBlockerRow attribution={row.attribution} job={row.job} key={`blocker-${group.key}-${row.id}`} prefix={prefix} />
        ) : (
          <MobileJobRow
            job={row.job}
            key={row.job.id}
            navigationItems={group.jobs}
            onToggleOne={onToggleOne}
            prefix={prefix}
            selected={selectedIds.has(row.job.id)}
          />
        )
      )}
    </div>
  )
}

function MobileLandingQueueBlockerRow({ attribution, job, prefix }: { attribution: string | null; job: LandingQueueBlockerJob; prefix: string }) {
  const { t } = useT("dashboard")
  return (
    <article aria-label={job.title} className="relative grid grid-cols-[auto_minmax(0,1fr)] gap-3 bg-neutral-surface px-4 py-3 text-text-secondary">
      <div aria-hidden="true" className="mt-1 h-4 w-4 rounded border border-dashed border-gray-300 dark:border-gray-700" />
      <div className="min-w-0">
        <div className="flex flex-wrap items-center gap-x-2 gap-y-1">
          <DashboardJobStatus job={job} striped />
          <RepositorySlugLink
            className="font-mono text-xs text-gray-600 hover:text-brand hover:underline dark:text-gray-300"
            prefix={prefix}
            repository={job.repository}
          />
        </div>
        <div className="mt-1 min-w-0">
          <Link
            className="block max-w-full truncate rounded-sm text-sm font-semibold leading-snug text-brand underline focus:outline-none focus-visible:ring-2 focus-visible:ring-brand"
            title={job.title}
            to={withRoutePrefix(job.job_path, prefix)}
          >
            {job.title}
          </Link>
        </div>
        <MetadataLine className="mt-1 flex flex-wrap gap-x-1.5 gap-y-1 text-xs text-gray-500 dark:text-gray-400">
          <SlugHoverCard id={job.id} kind="job">
            <CopyableSlug slug={`JOB-${job.id}`} />
          </SlugHoverCard>
          {job.pr_number && job.pr_path ? (
            <PrHoverCard jobId={job.id} prNumber={job.pr_number} prUrl={job.pr_path}>
              <ExternalMetadataLink href={job.pr_path}>PR #{job.pr_number}</ExternalMetadataLink>
            </PrHoverCard>
          ) : null}
          {job.pr_is_external ? <ExternalPrBadge external={job.pr_is_external} /> : null}
          {attribution ? <span>{attribution}</span> : null}
          {job.latest_workflow_id == null ? null : (
            <WorkflowBadges
              state={job.latest_workflow_state ?? ""}
              triggerAriaPrefix={t("latest_workflow_trigger_aria")}
              triggerKind={job.latest_workflow_trigger_kind}
            />
          )}
          <span>
            <RelativeTimestamp value={job.started_at || job.created_at} />
          </span>
        </MetadataLine>
      </div>
    </article>
  )
}

function DashboardJobNavigationLink({
  ariaLabel,
  children,
  className,
  currentJob,
  items,
  prefix,
  title
}: {
  ariaLabel?: string
  children: ReactNode
  className: string
  currentJob: DashboardJobItem
  items: DashboardJobItem[]
  prefix: string
  title?: string
}) {
  const { t } = useT("dashboard")
  const navigate = useNavigate()
  const fallbackHref = withRoutePrefix(currentJob.paths.job_path, prefix)

  function onClick(event: MouseEvent<HTMLAnchorElement>) {
    if (event.defaultPrevented || event.button !== 0 || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return

    const context = createDashboardJobNavigationContext({
      currentJobId: currentJob.id,
      items,
      label: t("job_navigation_context_dashboard"),
      sourcePath: `${window.location.pathname}${window.location.search}`
    })
    const token = storeJobNavigationContext(context)
    if (!token) return

    event.preventDefault()
    navigate(jobNavigationHref(currentJob.paths.job_path, prefix, token))
  }

  return (
    <Link aria-label={ariaLabel} className={className} onClick={onClick} title={title} to={fallbackHref}>
      {children}
    </Link>
  )
}

function MobileJobRow({
  job,
  navigationItems,
  selected,
  onToggleOne,
  prefix,
  topSeparator = false
}: {
  job: DashboardJobItem
  navigationItems: DashboardJobItem[]
  selected: boolean
  onToggleOne: (id: number) => void
  prefix: string
  topSeparator?: boolean
}) {
  const { t } = useT("dashboard")

  const hasLatest = job.latest_workflow_id != null
  const triggerKind = hasLatest ? job.latest_workflow_trigger_kind : job.active_workflow_trigger_kind
  const started = job.latest_workflow_started_at || job.started_at
  const timestamp = started || job.created_at
  const [expanded, setExpanded] = useState(false)
  return (
    <article
      aria-label={job.title}
      className={[
        "relative grid grid-cols-[16px_minmax(0,1fr)] items-start gap-x-[10px] px-[14px] py-2 [overflow-wrap:anywhere]",
        topSeparator && "border-t-4 border-gray-300 dark:border-gray-600",
        job.priority === "urgent" ? "bg-danger-surface" : selected && "bg-brand/10"
      ]
        .filter(Boolean)
        .join(" ")}
    >
      <label className="-ml-[14px] -mt-2 grid size-10 cursor-pointer place-items-center">
        <Checkbox aria-label={t("select_item", { title: job.title })} checked={selected} onChange={() => onToggleOne(job.id)} />
      </label>
      <div className="min-w-0 text-text-primary">
        <div className="dashboard-mobile-badges flex flex-wrap items-center gap-1.5 pr-8">
          {triggerKind && (
            <WorkflowTriggerPill ariaPrefix={hasLatest ? t("latest_workflow_trigger_aria") : t("active_workflow_trigger_aria")} triggerKind={triggerKind} />
          )}
          {hasLatest && job.latest_workflow_state !== resolveJobStatus(job).key && <StatusPill state={job.latest_workflow_state} wrap />}
          <DashboardJobStatus job={job} striped />
          {job.priority === "urgent" && <TonePill tone="red">{t("priority_values.urgent")}</TonePill>}
          <button
            aria-expanded={expanded}
            aria-label={t("job_details", { slug: `JOB-${job.id}` })}
            className="absolute right-0 top-0 grid h-10 w-11 place-items-center rounded text-text-secondary hover:text-brand"
            onClick={() => setExpanded(!expanded)}
            type="button"
          >
            <ChevronIcon className={`size-4 ${expanded ? "-rotate-90" : "rotate-90"}`} />
          </button>
        </div>
        <div className="mt-1 flex min-w-0">
          <DashboardJobNavigationLink
            ariaLabel={job.title}
            className="min-w-0 max-w-full rounded-sm text-[0.9375rem] font-semibold leading-[1.2rem] tracking-[-0.01em] hover:text-brand hover:underline focus:outline-none focus-visible:ring-2 focus-visible:ring-brand"
            currentJob={job}
            items={navigationItems}
            prefix={prefix}
            title={job.title}
          >
            <PendingJobTitle pending={Boolean(job.title_pending)} title={job.title} />
          </DashboardJobNavigationLink>
        </div>
        <div className="-ml-1 mt-1 flex items-center gap-1 text-xs text-text-muted">
          <MetadataLine className="flex min-w-0 flex-wrap gap-x-1.5 gap-y-1">
            <JobSlug job={job} />
            {job.pr_number ? (
              <PrHoverCard jobId={job.id} prNumber={job.pr_number} prUrl={job.pr_url ?? ""}>
                <ExternalMetadataLink href={job.pr_url}>PR #{job.pr_number}</ExternalMetadataLink>
              </PrHoverCard>
            ) : null}
            <RepositorySlugLink className="min-w-0 hover:text-brand hover:underline" prefix={prefix} repository={job.repository} />
          </MetadataLine>
          <RelativeTimestamp className="ml-auto shrink-0 tabular-nums" format="compact" value={timestamp} />
        </div>
        <div className="mt-1 flex flex-wrap items-center gap-2 text-xs empty:hidden">
          {job.has_open_agent_question ? (
            <TonePill tone="amber" wrap>
              {t("nav:smart_folder.names.waiting_for_answer")}
            </TonePill>
          ) : null}
          {job.pr_is_external ? <ExternalPrBadge external /> : null}
          <ProviderAvailabilityWarning availability={job.provider_availability} />
          {job.landing_queue_blocked_reason || job.landing_queue_wait_reason || job.landing_blocker_override_requested_at ? (
            <LandingQueueStatusBadges job={job} wrapPill />
          ) : null}
        </div>
        <JobAttentionLine includeBlockedReason job={job} />
        {expanded ? (
          <div className="mt-2 space-y-1 text-sm text-text-secondary">
            <MetadataLine className="flex flex-wrap gap-x-1.5 gap-y-1">
              <span>{humanizeOption(job.kind)}</span>
              {job.epic ? <EpicSlug epic={job.epic} prefix={prefix} /> : null}
              {job.issue_number ? <IssueMetadata job={job} /> : null}
              {job.source_chat ? <JobSourceChatLink job={job} prefix={prefix} /> : null}
              {job.total_cost_usd != null ? <span>{formatCurrency(job.total_cost_usd)}</span> : null}
            </MetadataLine>
            {timestamp ? (
              <div>
                {t(started ? "column_label.started_at" : "column_label.created_at")} <RelativeTimestamp format="exact" value={timestamp} />
              </div>
            ) : null}
            <div className="flex flex-wrap items-center gap-2 empty:hidden">
              {job.claimed_by_user && !job.claimed_by_current_user ? <DashboardOwnerLabel job={job} prefix={prefix} quiet /> : null}
              {job.owner_badge ? <OwnerBadge badge={job.owner_badge} /> : null}
              <ProposerAttribution label={(values) => t("proposed_by", values)} proposer={job.proposer} />
              {job.tags.map((tag) => (
                <span className="rounded bg-surface-muted px-1.5 py-0.5 text-xs" key={tag.id}>
                  {tag.name}
                </span>
              ))}
            </div>
          </div>
        ) : null}
        <WorkflowProgress job={job} mobile />
      </div>
    </article>
  )
}

function JobCell({
  job,
  column,
  navigationItems,
  selected,
  onToggleOne,
  prefix
}: {
  job: DashboardJobItem
  column: string
  navigationItems: DashboardJobItem[]
  selected: boolean
  onToggleOne: (id: number) => void
  prefix: string
}) {
  const { t } = useT("dashboard")
  if (column === "checkbox") {
    return (
      <DataTable.Cell className="align-middle">
        <Checkbox aria-label={t("select_item", { title: job.title })} checked={selected} onChange={() => onToggleOne(job.id)} />
      </DataTable.Cell>
    )
  }
  if (column === "issue" || column === "title") {
    return (
      <DataTable.Cell className="max-w-md">
        <div className="flex min-w-0 items-center gap-1.5">
          <ProviderAvailabilityWarning availability={job.provider_availability} />
          <DashboardJobNavigationLink
            className="block min-w-0 max-w-full truncate font-medium text-brand hover:underline"
            currentJob={job}
            items={navigationItems}
            prefix={prefix}
            title={job.title}
          >
            <PendingJobTitle pending={Boolean(job.title_pending)} title={job.title} />
          </DashboardJobNavigationLink>
          {job.needs_attention ? (
            <span
              aria-label={t("needs_attention_aria")}
              className="shrink-0 rounded bg-amber-200 px-1 py-0.5 text-xs font-medium text-amber-800 dark:bg-amber-800 dark:text-amber-200"
            >
              !
            </span>
          ) : null}
        </div>
        <MetadataLine className="mt-1 flex flex-wrap gap-x-1.5 gap-y-1 text-xs text-gray-500 dark:text-gray-400">
          <JobSlugMetadata job={job} prefix={prefix} />
          {job.issue_number ? <IssueMetadata job={job} /> : null}
          {job.pr_number ? (
            <PrHoverCard jobId={job.id} prNumber={job.pr_number} prUrl={job.pr_url ?? ""}>
              <ExternalMetadataLink href={job.pr_url}>PR #{job.pr_number}</ExternalMetadataLink>
            </PrHoverCard>
          ) : null}
          {job.pr_is_external ? <ExternalPrBadge external={job.pr_is_external} /> : null}
          {job.source_chat ? <JobSourceChatLink job={job} prefix={prefix} /> : null}
          {job.owner_badge ? <OwnerBadge badge={job.owner_badge} /> : null}
          {job.tags.map((tag) => (
            <span className="rounded bg-gray-100 px-1.5 py-0.5 dark:bg-gray-800 dark:text-gray-300" key={tag.id}>
              {tag.name}
            </span>
          ))}
        </MetadataLine>
        <JobAttentionLine job={job} />
      </DataTable.Cell>
    )
  }
  if (column === "state") {
    return (
      <DataTable.Cell>
        <DashboardJobStatus job={job} />
      </DataTable.Cell>
    )
  }
  if (column === "landing_queue_position") {
    return (
      <DataTable.Cell>
        <div className="flex flex-wrap items-center gap-1.5">
          <span className="font-mono text-xs font-semibold text-gray-600 dark:text-gray-300">
            {job.landing_queue_position ? `#${job.landing_queue_position}` : "-"}
          </span>
          <LandingQueueStatusBadges job={job} showEmpty={false} truncate />
        </div>
      </DataTable.Cell>
    )
  }
  if (column === "landing_queue_blocked_reason") {
    return <LandingQueueStatusCell job={job} />
  }
  if (column === "landing_queue_wait_reason") {
    return <LandingQueueStatusCell job={job} />
  }
  if (column === "blocked_reason") {
    return (
      <DataTable.Cell className="text-xs text-gray-500 dark:text-gray-400">
        {job.blocked_reason ? <CopyableBlockedReason reason={translateBlockedReason(job.blocked_reason, t)} /> : "-"}
      </DataTable.Cell>
    )
  }
  if (column === "repository") {
    return (
      <DataTable.Cell>
        <RepositorySlugLink
          className="font-mono text-xs text-gray-600 hover:text-brand hover:underline dark:text-gray-300"
          prefix={prefix}
          repository={job.repository}
        />
      </DataTable.Cell>
    )
  }
  if (column === "owner")
    return (
      <DataTable.Cell>
        <div className="space-y-1">
          <DashboardOwnerLabel job={job} prefix={prefix} />
          <ProposerAttribution label={(values) => t("proposed_by", values)} proposer={job.proposer} />
        </div>
      </DataTable.Cell>
    )
  if (column === "latest") return <LatestWorkflowCell job={job} />
  if (column === "deployment") return <DeploymentStageCell job={job} prefix={prefix} />
  if (column === "workflows_count") return <DataTable.Cell className="text-gray-700 dark:text-gray-200">{job.workflows_count}</DataTable.Cell>
  if (column === "priority") return <PriorityPillCell priority={job.priority} />
  if (column === "commits_behind_base")
    return (
      <DataTable.Cell>
        <CommitsBehindBadge count={job.commits_behind_base} />
      </DataTable.Cell>
    )
  if (column === "kind" || column === "job_type") return <TextCell value={humanizeOption(job.kind)} />
  if (column === "agent_provider") return <TextCell value={job.agent_provider ? humanizeOption(job.agent_provider) : null} />
  if (column === "closure_reason") return <TextCell value={job.closure_reason ? humanizeOption(job.closure_reason) : null} />
  if (column === "triaging_reason") return <TextCell value={job.triaging_reason ? humanizeOption(job.triaging_reason) : null} />
  if (column === "validity") return <TextCell value={job.validity ? humanizeOption(job.validity) : null} />
  if (column === "pr_number") return <ExternalNumberCell href={job.pr_url ?? null} label={job.pr_number ? `#${job.pr_number}` : null} />
  if (column === "issue_number") return <ExternalNumberCell href={job.issue_url ?? null} label={job.issue_number ? `#${job.issue_number}` : null} />
  if (column === "branch_name") return <TextCell mono value={job.branch_name} />
  if (column === "claimed_by") return <ClaimedByCell job={job} prefix={prefix} />
  if (column === "manual_pause_state") return <TextCell value={job.manual_paused ? t("manual_pause_state_paused") : "-"} />
  if (column === "needs_attention_reason") return <TextCell value={job.needs_attention_reason ? humanizeOption(job.needs_attention_reason) : null} />

  return <TimestampCell value={jobDateValue(job, column)} />
}

function TextCell({ value, mono = false }: { value: string | null | undefined; mono?: boolean }) {
  return (
    <DataTable.Cell className={`max-w-56 truncate text-xs text-gray-700 dark:text-gray-200 ${mono ? "font-mono" : ""}`} title={value || undefined}>
      {value || "-"}
    </DataTable.Cell>
  )
}

function ExternalNumberCell({ href, label }: { href: string | null | undefined; label: string | null }) {
  if (!label) return <TextCell value={null} />

  return (
    <DataTable.Cell className="text-xs">
      <ExternalMetadataLink href={href ?? null}>{label}</ExternalMetadataLink>
    </DataTable.Cell>
  )
}

function ClaimedByCell({ job, prefix }: { job: DashboardJobItem; prefix: string }) {
  if (!job.claimed_by_user) return <TextCell value={null} />

  return (
    <DataTable.Cell className="text-xs">
      <Link className="font-medium text-brand hover:underline dark:text-brand-emphasis" to={withRoutePrefix(job.claimed_by_user.profile_path, prefix)}>
        {job.claimed_by_user.display_name}
      </Link>
    </DataTable.Cell>
  )
}

// Second, exceptional line under a job's issue/title metadata: only the
// pills/badges that flag something needs attention. Renders null when none
// apply so a normal job's subtitle stays a single line. `includeBlockedReason`
// is mobile-only -- desktop already exposes blocked_reason as its own
// optional column, so repeating it here would duplicate that column.
function JobAttentionLine({ job, includeBlockedReason = false }: { job: DashboardJobItem; includeBlockedReason?: boolean }) {
  const { t } = useT("dashboard")
  const hasUnreadFeedback = jobHasUnreadFeedback(job)
  const hasAttention =
    Boolean(job.needs_attention) ||
    hasUnreadFeedback ||
    Boolean(job.provider_mismatch) ||
    isNotableDeliveryStatus(job.delivery_status) ||
    Boolean(job.retry_state && job.retry_state.state_label !== "No failure") ||
    (job.state === "queued" && Boolean(job.start_blocked_reason)) ||
    Boolean(job.manual_paused) ||
    (includeBlockedReason && Boolean(job.blocked_reason))

  if (!hasAttention) return null

  return (
    <MetadataLine className="mt-1 flex flex-wrap gap-x-1.5 gap-y-1 text-xs text-text-secondary">
      {job.needs_attention || hasUnreadFeedback ? <NeedsAttentionReasonPill hasUnreadFeedback={hasUnreadFeedback} reason={job.needs_attention_reason} /> : null}
      {job.provider_mismatch ? <ProviderMismatchPill mismatch={job.provider_mismatch} /> : null}
      {isNotableDeliveryStatus(job.delivery_status) ? <DeliveryStatusBadge status={job.delivery_status} /> : null}
      {job.retry_state && job.retry_state.state_label !== "No failure" ? <RetryStateInline job={job} /> : null}
      {job.state === "queued" && job.start_blocked_reason ? (
        <StartBlockedReasonPill reason={job.start_blocked_reason} startBlockedAt={job.start_blocked_at} />
      ) : null}
      {job.manual_paused ? <ManualPauseInline job={job} /> : null}
      {includeBlockedReason && job.blocked_reason ? (
        <span>
          <CopyableBlockedReason reason={translateBlockedReason(job.blocked_reason, t)} />
        </span>
      ) : null}
    </MetadataLine>
  )
}

function NeedsAttentionReasonPill({ hasUnreadFeedback, reason }: { hasUnreadFeedback: boolean; reason: string | null }) {
  const { t } = useT("dashboard")
  let label = t("needs_attention")
  if (reason) {
    label = t(`attention_reason.${reason}`, { defaultValue: humanizeOption(reason) })
  } else if (hasUnreadFeedback) {
    label = t("attention_reason.unread_pr_feedback")
  }

  return (
    <TonePill ariaLabel={t("needs_attention_aria")} tone="amber">
      {label}
    </TonePill>
  )
}

function jobHasUnreadFeedback(job: DashboardJobItem) {
  if (!job.last_seen_comment_at) return false
  if (!job.last_feedback_addressed_at) return true

  return new Date(job.last_seen_comment_at).getTime() > new Date(job.last_feedback_addressed_at).getTime()
}

function LandingQueueStatusCell({ job }: { job: DashboardJobItem }) {
  return (
    <DataTable.Cell>
      <div className="flex flex-wrap items-center gap-1.5">
        <LandingQueueStatusBadges job={job} />
      </div>
    </DataTable.Cell>
  )
}

function LandingQueueStatusBadges({
  job,
  showEmpty = true,
  wrapPill = false,
  truncate = false
}: {
  job: DashboardJobItem
  showEmpty?: boolean
  wrapPill?: boolean
  truncate?: boolean
}) {
  const { t } = useT("dashboard")

  if (job.landing_queue_blocked_reason) {
    const reason = translateBlockedReason(job.landing_queue_blocked_reason, t)
    return (
      <>
        <TonePill
          title={truncate ? reason : undefined}
          tone={landingQueueBlockedReasonTone(job.landing_queue_blocked_reason)}
          truncate={truncate}
          wrap={wrapPill}
        >
          <CopyableBlockedReason reason={reason} />
        </TonePill>
        <LandingBlockerOverrideBadge job={job} />
      </>
    )
  }

  if (job.landing_queue_wait_reason) {
    const reason = translateBlockedReason(job.landing_queue_wait_reason, t)
    return (
      <>
        <TonePill title={truncate ? reason : undefined} tone="gray" truncate={truncate} wrap={wrapPill}>
          <CopyableBlockedReason reason={reason} />
        </TonePill>
        <LandingBlockerOverrideBadge job={job} />
      </>
    )
  }

  const overrideBadge = <LandingBlockerOverrideBadge job={job} />
  if (job.landing_blocker_override_requested_at) return overrideBadge
  if (!showEmpty) return null

  return <span className="text-xs text-gray-500 dark:text-gray-400">-</span>
}

function landingQueueBlockedReasonTone(reason: DashboardJobItem["landing_queue_blocked_reason"]) {
  if (typeof reason === "string") return LANDING_QUEUE_BLOCKED_REASON_TEXT_TONES[reason] ?? "red"
  if (!reason?.key) return "amber"
  return LANDING_QUEUE_BLOCKED_REASON_TONES[reason.key] ?? "amber"
}

const LANDING_QUEUE_BLOCKED_REASON_TEXT_TONES: Record<string, PillTone> = {
  "Merge train queued: urgent job active": "blue"
}

const LANDING_QUEUE_BLOCKED_REASON_TONES: Record<string, PillTone> = {
  active_workflow: "blue",
  auto_retry_backoff: "blue",
  blocked_by_active_landing_unit: "blue",
  ci_failure_in_progress: "blue",
  epic_sibling_implementation_active: "blue",
  epic_wide_workflow_active: "blue",
  landing_start_blocked_retrying: "blue",
  preempted: "blue",
  pr_checks_pending: "blue",
  queued_in_bundle: "blue",
  urgent_job_active: "blue",
  waiting_active_merge_train: "blue",
  waiting_epic_merge_train: "blue",
  waiting_epic_release: "blue",
  waiting_epic_siblings: "blue",
  waiting_epic_to_complete: "blue",
  waiting_epicless_bundle: "blue",
  waiting_for_capable_worker: "blue",
  waiting_for_deployment_stage: "blue",
  waiting_for_landing: "blue",
  waiting_github_mergeability: "blue",
  waiting_github_mergeability_noop: "blue",
  waiting_rebase_slot: "blue",
  waiting_to_merge: "blue",
  approval_not_satisfied: "red",
  ci_repair_no_effective_change: "red",
  dependency_approval_withdrawn: "red",
  dependency_failed: "red",
  missing_pull_request: "red",
  pr_checks_failing: "red",
  pr_checks_failing_base_stale: "red",
  pr_checks_failing_base_unknown: "red",
  pr_checks_failing_inherited: "red",
  pr_not_mergeable: "red",
  rebase_cap_reached: "red",
  review_requested_changes: "red",
  unapplied_chat_feedback: "red"
}

function CopyableBlockedReason({ reason }: { reason: string }) {
  return <>{linkifySlugs(reason, { hoverCards: false, slugStyle: "copyable" })}</>
}

function LandingBlockerOverrideBadge({ job }: { job: DashboardJobItem }) {
  const { t } = useT("dashboard")
  if (!job.landing_blocker_override_requested_at) return null

  const requestedBy = job.landing_blocker_override_requested_by?.name || job.landing_blocker_override_requested_by?.email_address
  const used = Boolean(job.landing_blocker_override_used_at)
  const title = requestedBy ? t("landing_blocker_override_granted_by", { time: job.landing_blocker_override_requested_at, user: requestedBy }) : undefined

  return (
    <TonePill title={title} tone={used ? "gray" : "amber"}>
      {used ? t("landing_blocker_override_used") : t("landing_blocker_override_pending")}
    </TonePill>
  )
}

export function CommitsBehindBadge({ count }: { count: number | null | undefined }) {
  const { t } = useT("dashboard")
  if (count == null || count === 0) return null

  const tone: "red" | "amber" | "gray" = count >= 20 ? "red" : count >= 10 ? "amber" : "gray"
  return (
    <TonePill ariaLabel={t("commits_behind_base_aria", { count })} tone={tone}>
      {t("commits_behind_base", { count })}
    </TonePill>
  )
}

export const PRIORITY_TONE: Record<string, "red" | "amber" | "blue"> = {
  urgent: "red",
  high: "amber",
  low: "blue"
}

function PriorityPillCell({ priority }: { priority: string }) {
  const { t } = useT("dashboard")
  const tone = PRIORITY_TONE[priority]
  if (!tone) return <DataTable.Cell />
  return (
    <DataTable.Cell>
      <TonePill tone={tone}>{t(`priority_values.${priority}`, { defaultValue: priority })}</TonePill>
    </DataTable.Cell>
  )
}

function DeploymentStageCell({ job, prefix }: { job: DashboardJobItem; prefix: string }) {
  const stage = job.latest_deployment_stage
  if (!stage) return <DataTable.Cell className="text-gray-400 dark:text-gray-500">—</DataTable.Cell>

  return (
    <DataTable.Cell>
      <Link
        className={`inline-flex items-center whitespace-nowrap rounded-full px-2 py-0.5 text-xs font-medium ring-1 hover:bg-emerald-100 focus:outline-none focus-visible:ring-2 focus-visible:ring-brand dark:hover:bg-emerald-900/70 ${PILL_TONE_CLASSES.green}`}
        title={stage.reached_at ?? undefined}
        to={withRoutePrefix(job.paths.job_path, prefix)}
      >
        {stage.label || stage.name}
      </Link>
    </DataTable.Cell>
  )
}

function DashboardOwnerLabel({ job, prefix, quiet = false }: { job: DashboardJobItem; prefix: string; quiet?: boolean }) {
  const { t } = useT("dashboard")
  const owner = job.owner_user
  if (!owner) return quiet ? null : <span className="text-xs text-gray-400 dark:text-gray-500">{t("unclaimed")}</span>

  return (
    <Link className="text-xs font-medium text-brand hover:underline dark:text-brand-emphasis" to={withRoutePrefix(`/profiles/${owner.id}`, prefix)}>
      {owner.name || owner.email_address}
    </Link>
  )
}

function LatestWorkflowCell({ job }: { job: DashboardJobItem }) {
  const { t } = useT("dashboard")
  if (job.latest_workflow_id == null) return <DataTable.Cell />

  const label = job.latest_workflow_trigger_kind
    ? t("latest_workflow_aria", { trigger: job.latest_workflow_trigger_kind, state: job.latest_workflow_state })
    : undefined
  return (
    <DataTable.Cell aria-label={label} className="align-middle has-[.dashboard-progress]:h-[97px]">
      <LatestWorkflow job={job} />
    </DataTable.Cell>
  )
}

function LatestWorkflow({ job }: { job: DashboardJobItem }) {
  const { t } = useT("dashboard")
  return (
    <div className="dashboard-latest">
      <div className="flex flex-wrap items-center gap-[5px]">
        {job.latest_workflow_trigger_kind ? (
          <WorkflowTriggerPill ariaPrefix={t("latest_workflow_trigger_aria")} triggerKind={job.latest_workflow_trigger_kind} />
        ) : null}
        <StatusPill state={job.latest_workflow_state} />
      </div>
      <WorkflowProgress job={job} />
    </div>
  )
}

function WorkflowProgress({ job, mobile = false }: { job: DashboardJobItem; mobile?: boolean }) {
  const { t } = useT("dashboard")
  const progress = job.latest_workflow_progress
  if (
    job.latest_workflow_id == null ||
    job.latest_workflow_state !== "running" ||
    !progress?.step ||
    !(progress.completed >= 0 && progress.completed < progress.total)
  )
    return null

  const { step, completed, total, graders, repair_round: round } = progress
  const label = t(`progress.steps.${step}`, { defaultValue: humanizeOption(step) })
  const description = t("progress.remaining", { completed, remaining: total - completed })
  const count = t("progress.done", { completed, total })
  const track = (
    <div className="dashboard-progress-track">
      <div style={{ width: `${(100 * completed) / total}%` }} />
    </div>
  )
  const meter = {
    role: "progressbar",
    "aria-label": label,
    "aria-valuenow": completed,
    "aria-valuemin": 0,
    "aria-valuemax": total,
    "aria-valuetext": `${count} · ${description}`
  }
  if (mobile)
    return (
      <div className="mt-2 dashboard-mobile-progress" {...meter}>
        {track}
      </div>
    )

  const detail = round ? t("progress.repair", { round }) : graders?.total ? t("progress.graders", { ...graders }) : null

  return (
    <div className="dashboard-progress" title={description}>
      <div {...meter}>
        <div className="flex items-center justify-between gap-1">
          <strong className="min-w-0 font-semibold [overflow-wrap:anywhere]">{label}</strong>
          <span className="shrink-0 whitespace-nowrap tabular-nums">{count}</span>
        </div>
        {track}
      </div>
      {detail ? <div className="dashboard-progress-detail">{detail}</div> : null}
    </div>
  )
}

function EpicSlug({ epic, prefix }: { epic: NonNullable<DashboardJobItem["epic"]>; prefix: string }) {
  return (
    <SlugHoverCard id={epic.id} kind="epic">
      <Link className="text-gray-500 hover:text-brand hover:underline dark:text-gray-400" to={withRoutePrefix(epic.path, prefix)}>
        {epic.display_number}
      </Link>
    </SlugHoverCard>
  )
}

function JobSlug({ job }: { job: DashboardJobItem }) {
  return (
    <SlugHoverCard id={job.id} kind="job">
      <CopyableSlug slug={`JOB-${job.id}`} />
    </SlugHoverCard>
  )
}

function JobSlugMetadata({ job, prefix }: { job: DashboardJobItem; prefix: string }) {
  if (!job.epic) return <JobSlug job={job} />
  return (
    <span className="inline-flex items-center">
      <EpicSlug epic={job.epic} prefix={prefix} />
      <span>/</span>
      <JobSlug job={job} />
    </span>
  )
}

function ManualPauseInline({ job }: { job: DashboardJobItem }) {
  const { t } = useT("dashboard")
  const queryClient = useQueryClient()
  const [notice, setNotice] = useState<string | null>(null)
  const unpauseMutation = useMutation({
    mutationFn: () => {
      return unpauseDashboardJob(`/api/v1/app/jobs/${job.id}/unpause`)
    },
    onSuccess: (payload) => {
      setNotice(payload.message ?? t("job_unpaused"))
      void queryClient.invalidateQueries({ queryKey: ["dashboard"] })
    }
  })

  if (!job.manual_paused) return null

  const title = t("manual_paused")
  const canUnpause = Boolean(job.bulk_actions?.unpause)

  return (
    <span className={`inline-flex items-center gap-1 rounded px-1.5 py-0.5 ring-1 ${PILL_TONE_CLASSES.amber}`} title={title}>
      <span>{t("manual_paused")}</span>
      <span aria-hidden="true" className="select-none">
        ·
      </span>
      <button
        className="rounded border border-amber-300 bg-white px-1 py-0 text-2xs font-semibold text-amber-900 hover:bg-amber-100 disabled:opacity-60 dark:border-amber-700 dark:bg-gray-950 dark:text-amber-100 dark:hover:bg-amber-900/50"
        disabled={!canUnpause || unpauseMutation.isPending}
        onClick={(event) => {
          event.preventDefault()
          event.stopPropagation()
          unpauseMutation.mutate()
        }}
        type="button"
      >
        {t("unpause")}
      </button>
      <NoticeToast message={notice} onDismiss={() => setNotice(null)} />
      {unpauseMutation.isError ? (
        <span className="text-red-700 dark:text-red-300" role="alert">
          {errorMessage(unpauseMutation.error, t("manual_pause_error"))}
        </span>
      ) : null}
    </span>
  )
}

// Only the delivery statuses a track/promotion/upstream-export
// flow actually produces are worth a badge here — the two default states
// (waiting_for_local_approval, approved_for_local_landing) match virtually
// every job on a repository with no delivery config and would just be noise.
const NOTABLE_DELIVERY_STATUSES = new Set([
  "waiting_for_upstream_approval",
  "waiting_for_promotion",
  "syncing_hotfix",
  "upstream_merged",
  "upstream_closed_without_merge",
  "delivery_needs_attention"
])

function isNotableDeliveryStatus(status: DashboardJobItem["delivery_status"]): status is NonNullable<DashboardJobItem["delivery_status"]> {
  return Boolean(status) && NOTABLE_DELIVERY_STATUSES.has(status as string)
}

function DeliveryStatusBadge({ status }: { status: NonNullable<DashboardJobItem["delivery_status"]> }) {
  const { t } = useT("dashboard")
  const tone = status === "delivery_needs_attention" ? "red" : status === "upstream_closed_without_merge" ? "amber" : "blue"
  return <TonePill tone={tone}>{t(`delivery_status.${status}`)}</TonePill>
}

function IssueMetadata({ job }: { job: DashboardJobItem }) {
  if (!job.issue_number) return null

  const label = `#${job.issue_number}`

  return <ExternalMetadataLink href={job.issue_url}>{label}</ExternalMetadataLink>
}

function JobSourceChatLink({ job, prefix }: { job: DashboardJobItem; prefix: string }) {
  if (!job.source_chat) return null

  return (
    <Link className="text-gray-500 hover:text-brand hover:underline dark:text-gray-400" to={withRoutePrefix(job.source_chat.path, prefix)}>
      <SlugHoverCard id={job.source_chat.chat_id} kind="chat">
        {/* Copy is a button nested inside this Link; preventDefault stops
            the anchor's native navigation (stopPropagation alone only
            blocks the Link's own onClick, which is what calls
            preventDefault — skip it and the native <a> still navigates). */}
        <span
          onClick={(event) => {
            event.preventDefault()
            event.stopPropagation()
          }}
        >
          <CopyableSlug slug={`CHAT-${job.source_chat.chat_id}`} />
        </span>
      </SlugHoverCard>
    </Link>
  )
}

function RetryStateInline({ job }: { job: DashboardJobItem }) {
  const { t } = useT("dashboard")
  const retry = job.retry_state
  if (!retry || retry.state_label === "No failure") return null

  const details = [
    retry.classification_label,
    retry.retryable ? t("retry_state.retryable") : t("retry_state.not_retryable"),
    t("retry_state.budget_remaining", { count: retry.retry_budget_remaining }),
    retry.next_auto_retry_at ? t("retry_state.next", { time: formatRelativeDate(new Date(retry.next_auto_retry_at)) }) : null,
    retry.provider_circuit_open ? t("retry_state.provider_circuit_open") : null
  ]
    .filter(Boolean)
    .join(" · ")

  const tone = retry.auto_retry_exhausted ? "red" : retry.provider_circuit_open ? "amber" : "gray"

  return (
    <TonePill title={details} tone={tone}>
      {retry.state_label}
    </TonePill>
  )
}
