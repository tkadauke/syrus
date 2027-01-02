import { useActionContext } from "@app/actions/ActionScope"
import { useRef, useState, type ComponentProps } from "react"
import type { DiffReviewComment } from "@app/api/jobs"
import { Button } from "@app/components/Button"
import { Select } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { useMediaQuery } from "@app/routes/dashboard/components"
import { ReviewWorkspace, type ReviewViewState } from "@app/routes/jobDetail/ReviewWorkspace"
import { useReviewDiffSettingsMutation } from "@app/routes/jobDetail/reviewDiffMetrics"
import type { ReviewWorkspaceJob } from "../api/reviewWorkspace"
import { useReviewActions, type ReviewControl } from "../lib/reviewActions"

export function QueueActions({
  active,
  jobs,
  selectJob,
  enabled
}: {
  active: ReviewWorkspaceJob
  jobs: ReviewWorkspaceJob[]
  selectJob: (offset: number) => void
  enabled: boolean
}) {
  const { t } = useT("review_workspace")
  const revision = JSON.stringify(jobs.map(({ id, revision }) => [id, revision]))
  const move = (direction: number) => {
    selectJob(direction)
    return { status: "completed" as const, message: jobs[(jobs.indexOf(active) + direction + jobs.length) % jobs.length].slug }
  }
  const disabled = jobs.length < 2 ? t("only_review") : undefined
  const controls: ReviewControl[] = [
    { key: "next_review", inventory: 565, target: "current", label: t("next_review"), disabled, run: () => move(1) },
    { key: "previous_review", inventory: 566, target: "current", label: t("previous_review"), disabled, run: () => move(-1) }
  ]
  useReviewActions("current", String(active.id), revision, { group: t("action_group"), controls }, enabled)
  const scope = useActionContext()?.snapshot()
  if (!enabled || !scope?.account || !scope.plugins.includes("review_workspace")) return null
  if (disabled) return <span className="max-w-32 text-xs text-text-secondary lg:max-w-none">{disabled}</span>
  return (
    <>
      {controls
        .slice()
        .reverse()
        .map((control) => (
          <button
            key={control.key}
            type="button"
            aria-label={control.label}
            className="min-h-11 min-w-11 rounded border border-border bg-surface px-2 text-sm hover:bg-surface-subtle"
            onClick={() => void control.run()}
          >
            <span aria-hidden="true">{control.key === "previous_review" ? "↑" : "↓"}</span>
            <span className="ml-2 hidden lg:inline">{control.label}</span>
          </button>
        ))}
    </>
  )
}

function unresolved(comment: DiffReviewComment) {
  return comment.state !== "superseded" && comment.state !== "resolved" && comment.workflow?.state !== "succeeded"
}

type Filters = { reviewer?: string; unresolved?: boolean }
function matches(comment: DiffReviewComment, filters: Filters) {
  return (!filters.reviewer || String(comment.user_id) === filters.reviewer) && (!filters.unresolved || unresolved(comment))
}

export function ControlledReview(props: ComponentProps<typeof ReviewWorkspace>) {
  const scope = useActionContext()?.snapshot()
  if (!scope?.account || !scope.plugins.includes("review_workspace")) return <ReviewWorkspace {...props} />
  return <EnabledReview key={`${scope.account}-${props.payload.job.id}`} {...props} />
}

function EnabledReview(props: ComponentProps<typeof ReviewWorkspace>) {
  const [filters, setFilters] = useState<Filters>({})
  const [collapsed, setCollapsed] = useState(new Set<string>())
  function setFile(path: string, value: boolean) {
    setCollapsed((previous) => {
      const next = new Set(previous)
      if (value) next.add(path)
      else next.delete(path)
      return next
    })
  }
  return (
    <ReviewWorkspace
      {...props}
      commentFilter={filters.reviewer || filters.unresolved ? (comment) => matches(comment, filters) : undefined}
      disclosure={{ collapsed, setCollapsed: setFile }}
      renderControls={(view) => (
        <DiffControls
          key={view.version}
          jobId={props.payload.job.id}
          view={view}
          filters={filters}
          setFilters={setFilters}
          collapsed={collapsed}
          setCollapsed={setCollapsed}
          reveal={(path, focus) => {
            setFile(path, false)
            view.revealPath(path, focus)
          }}
        />
      )}
    />
  )
}

// Use actual rendered changes, including lazily loaded patches. Context and
// hunk headers separate runs of additions/deletions in either layout.
function changes(file: HTMLElement) {
  const starts: HTMLElement[] = []
  let inChange = false
  for (const row of file.querySelectorAll<HTMLElement>("[data-diff-kind]")) {
    const changed = row.dataset.diffKind === "delete" || row.dataset.diffKind === "add"
    if (changed && !inChange) starts.push(row)
    inChange = changed
  }
  return starts.length ? starts : [file]
}

function DiffControls({
  jobId,
  view,
  filters,
  setFilters,
  collapsed,
  setCollapsed,
  reveal
}: {
  jobId: number
  view: ReviewViewState
  filters: Filters
  setFilters: (value: Filters) => void
  collapsed: Set<string>
  setCollapsed: (value: Set<string>) => void
  reveal: (path: string, focus: (file: HTMLElement) => void) => void
}) {
  const { t } = useT("review_workspace")
  const settings = useReviewDiffSettingsMutation(view.settings)
  const mobile = useMediaQuery("(max-width: 767px)", false)
  const current = useRef<HTMLElement | null>(null)
  const [position, setPosition] = useState(0)
  const [message, setMessage] = useState("")
  const { paths, comments, selectedPath } = view
  const authors = new Map<string, string>()
  for (const comment of comments ?? []) {
    const author = comment.user
    const label = author?.display_name?.trim() || author?.email_address
    if (label) authors.set(String(comment.user_id), label)
  }
  const labels = new Set<string>()
  const duplicates = new Set<string>()
  for (const label of authors.values()) {
    if (labels.has(label)) duplicates.add(label)
    labels.add(label)
  }
  const reviewers = Array.from(authors, ([id, label]) => ({ id, label: duplicates.has(label) ? `${label} (#${id})` : label }))
  if (filters.reviewer) reviewers.unshift({ id: "all", label: t("all_reviewers") })
  const noFiles = paths.length ? undefined : t("no_files")
  const completed = (message: string) => {
    setMessage(message)
    return { status: "completed" as const, message }
  }
  function move(direction: number) {
    const file = current.current?.closest<HTMLElement>("[data-diff-file]")
    const rows = file?.isConnected && file.dataset.diffFile === selectedPath ? changes(file) : []
    const index = current.current ? rows.indexOf(current.current) : -1
    const adjacent = index >= 0 ? rows[index + direction] : undefined
    const from = selectedPath ? paths.indexOf(selectedPath) : -1
    const first = direction > 0 ? 0 : paths.length - 1
    const next = from < 0 ? first : (from + direction + paths.length) % paths.length
    const path = selectedPath && from >= 0 && (adjacent || index < 0) ? selectedPath : paths[next]
    reveal(path, (element) => {
      const target = adjacent ?? changes(element).at(direction > 0 ? 0 : -1)!
      current.current = target
      target.tabIndex = -1
      target.focus({ preventScroll: true })
      target.scrollIntoView({ block: "center" })
      setMessage(path)
    })
    setPosition((value) => value + 1)
    return { status: "handoff" as const }
  }
  const splitReason = mobile
    ? t("desktop_only")
    : view.settingsStatus === "error"
      ? t("settings_error")
      : view.settingsStatus === "pending" || settings.isPending
        ? t("common:loading")
        : noFiles
  const controls: ReviewControl[] = [
    ...(comments
      ? [
          {
            key: "reviewer",
            inventory: 567,
            label: t("reviewer"),
            reviewers,
            disabled: reviewers.length ? undefined : t("no_reviewers"),
            run: (id?: string) => {
              const choice = reviewers.find((item) => item.id === id)
              if (!choice) return { status: "cancelled" as const }
              setFilters({ ...filters, reviewer: id === "all" ? undefined : id })
              return completed(choice.label)
            }
          },
          {
            key: "unresolved",
            inventory: 568,
            label: t("unresolved"),
            disabled: filters.unresolved
              ? t("already_unresolved")
              : comments.some((item) => matches(item, filters) && unresolved(item))
                ? undefined
                : t("no_unresolved"),
            run: () => {
              setFilters({ ...filters, unresolved: true })
              return completed(t("unresolved"))
            }
          }
        ]
      : []),
    {
      key: "split",
      inventory: 569,
      label: t("split"),
      disabled: splitReason,
      run: async () => {
        const desktop_view = view.settings.desktop_view === "split" ? "unified" : "split"
        try {
          await settings.mutateAsync({ desktop_view })
          return completed(t(desktop_view === "split" ? "split_on" : "split_off"))
        } catch {
          // handled-error-expected: the settings mutation reports and rolls back the failed API request.
          const message = t("jobs:review_settings_save_error")
          setMessage(message)
          return { status: "cancelled", message }
        }
      }
    },
    {
      key: "expand",
      inventory: 570,
      label: t("expand"),
      disabled: noFiles ?? (paths.some((path) => collapsed.has(path)) ? undefined : t("expanded")),
      run: () => {
        setCollapsed(new Set())
        return completed(t("expanded"))
      }
    },
    {
      key: "collapse",
      inventory: 571,
      label: t("collapse"),
      disabled: noFiles ?? (paths.every((path) => collapsed.has(path)) ? t("collapsed") : undefined),
      run: () => {
        setCollapsed(new Set(paths))
        return completed(t("collapsed"))
      }
    },
    { key: "next_change", inventory: 572, label: t("next_change"), disabled: noFiles, run: () => move(1) },
    { key: "previous_change", inventory: 573, label: t("previous_change"), disabled: noFiles, run: () => move(-1) }
  ]
  const revision = JSON.stringify([
    view.version,
    paths,
    selectedPath,
    position,
    filters,
    [...collapsed],
    view.settings.desktop_view,
    view.settingsStatus,
    reviewers,
    mobile,
    comments?.map((item) => [item.id, item.user_id, item.state, item.workflow?.state, item.updated_at])
  ])
  useReviewActions("focus", String(jobId), revision, { group: t("action_group"), controls }, view.ready)
  return (
    <div className="space-y-2 text-xs">
      {filters.reviewer || filters.unresolved ? (
        <div className="flex flex-wrap items-center gap-2">
          <Button className="max-w-full whitespace-normal break-all" size="sm" variant="secondary" onClick={() => setFilters({})}>
            {t("clear_filters")} ·{" "}
            {[filters.reviewer && (authors.get(filters.reviewer) ?? t("reviewer")), filters.unresolved && t("unresolved")].filter(Boolean).join(" · ")}
          </Button>
          <span className="text-text-secondary">{t("filter_submission")}</span>
        </div>
      ) : null}
      <details>
        <summary className="cursor-pointer font-medium text-brand">{t("controls")}</summary>
        <div className="mt-2 flex flex-wrap items-center gap-2">
          {controls.map((item) =>
            item.reviewers ? (
              <Select
                key={item.key}
                aria-label={item.label}
                className="max-w-full"
                disabled={!view.ready || !!item.disabled}
                fullWidth={false}
                value={filters.reviewer ?? ""}
                onChange={(event) => void item.run(event.target.value)}
              >
                <option value="" disabled>
                  {item.label}
                </option>
                {item.reviewers.map(({ id, label }) => (
                  <option key={id} value={id}>
                    {label}
                  </option>
                ))}
              </Select>
            ) : (
              <Button
                key={item.key}
                size="sm"
                variant="secondary"
                title={item.disabled}
                disabled={!view.ready || !!item.disabled}
                onClick={() => void item.run()}
              >
                {item.label}
              </Button>
            )
          )}
        </div>
        {splitReason && (
          <p className="mt-2 text-text-secondary">
            {t("split")} · <span>{splitReason}</span>
          </p>
        )}
      </details>
      <span className={settings.isError ? "text-danger-text" : "sr-only"} role="status">
        {message}
      </span>
    </div>
  )
}
