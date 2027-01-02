import { Fragment, useCallback, useEffect, useLayoutEffect, useRef, useState } from "react"
import { useNavigate } from "react-router-dom"
import { useQueryClient } from "@tanstack/react-query"
import { useActionContext } from "../../actions/ActionScope"
import { ActionClient } from "../../actions/client"
import type { Row } from "../../actions/types"
import { groupKeys, sortOptions } from "../../actions/providers/dashboard"
import { requestJobs } from "../../actions/providers/dashboard_jobs"
import { useT } from "../../hooks/useT"
import { Button } from "../../components/Button"
import { ChevronIcon } from "../../components/ChevronIcon"
import { Checkbox } from "../../components/Checkbox"
import { NoticeToast } from "../../components/NoticeToast"
import { Input } from "../../components/Input"
import { Modal } from "../../components/Modal"
import { ApiError } from "../../api/client"
import { reportHandledError } from "../../lib/handledErrorReporting"
import { errorMessage } from "../../lib/errorMessage"
import { dashboardColumnLabel, withRoutePrefix } from "./helpers"
import { table, useDashboardBinding, type DashboardBinding, type Review } from "./actionBindings"

type Decision = { reviews: Review[]; finish: (approved: boolean) => void }
type Preparation = NonNullable<ReturnType<ActionClient["prepare"]>>

export function DashboardActions(props: Pick<DashboardBinding, "payload" | "pathname" | "search">) {
  const { t } = useT("dashboard")
  const store = useActionContext()
  const [decision, setDecision] = useState<Decision>()
  const [open, setOpen] = useState<symbol>()
  // A completed navigation can outlive the dialog that started it.
  const close = useCallback(() => setOpen((current) => (current === open ? undefined : current)), [open])
  const [message, setMessage] = useState("")
  const view: DashboardBinding = {
    ...props,
    t,
    navigate: useNavigate(),
    cache: useQueryClient(),
    review: (reviews, signal) =>
      new Promise((resolve) => {
        const abort = () => finish(false)
        function finish(approved: boolean) {
          signal.removeEventListener("abort", abort)
          setDecision(undefined)
          resolve(approved)
        }
        signal.addEventListener("abort", abort, { once: true })
        setDecision({ reviews, finish })
      })
  }
  useDashboardBinding(view)
  if (!store) return null
  return (
    <>
      <Button
        variant="secondary"
        size="sm"
        disabled={props.payload.rows_current_for_search === false}
        onClick={() => {
          setMessage("")
          setOpen(Symbol())
        }}
      >
        {t("actions.title")}
      </Button>
      <NoticeToast message={message} onDismiss={() => setMessage("")} />
      {open && <CommandList view={view} hidden={!!decision} onClose={close} notify={setMessage} />}
      {decision && <ReviewScreen decision={decision} prefix={props.pathname.startsWith("/app-shell") ? "/app-shell" : ""} />}
    </>
  )
}

const suggested = ["set_priority", "apply_tag", "assign_owner", "move_to_backlog", "claim", "copy_identifiers", "close", "export_selection", "add_to_epic"]

function commandRank(action: Row) {
  if (action.disabled) return suggested.length + 2
  if (action.target !== "selection") return suggested.length + 1
  const index = suggested.indexOf(action.key)
  return index < 0 ? suggested.length : index
}

function CommandList({ view, hidden, onClose, notify }: { view: DashboardBinding; hidden: boolean; onClose: () => void; notify: (message: string) => void }) {
  const store = useActionContext()!
  const { t, payload: p } = view
  const [rows, setRows] = useState<Row[]>()
  const [query, setQuery] = useState("")
  const [active, setActive] = useState(0)
  const [row, setRow] = useState<Row>()
  const [options, setOptions] = useState<string[][]>([])
  const [value, setValue] = useState("")
  const [review, setReview] = useState<Preparation>()
  const [error, setError] = useState("")
  const [pending, setPending] = useState(false)
  const client = useRef<ActionClient | null>(null)
  const abort = useRef(new AbortController())
  const panel = useRef<HTMLDivElement>(null)
  useEffect(() => {
    if (hidden || !panel.current) return
    panel.current.scrollTop = 0
    panel.current.querySelector<HTMLElement>("input,button:not(:disabled)")?.focus()
  }, [row, review, hidden])
  const folder = p.smart_folders.find((f) => f.id === p.active_smart_folder_id)
  useEffect(() => {
    const controller = new AbortController()
    abort.current = controller
    const actions = new ActionClient(store, { stale: onClose })
    client.current = actions
    void actions.search("", controller.signal).then((results) => {
      if (controller.signal.aborted) return
      const commands = results.filter((r) => r.id.startsWith("core.dashboard.") || r.id.startsWith("core.dashboard_jobs."))
      setRows(commands.sort((a, b) => commandRank(a) - commandRank(b)))
    })
    return () => {
      controller.abort()
      actions.dispose()
    }
  }, [store, onClose])
  const matches =
    rows?.filter((r) =>
      query
        .toLocaleLowerCase()
        .split(/\s+/)
        .every((term) => (r.group + " " + r.label).toLocaleLowerCase().includes(term))
    ) ?? []
  const activeId = matches[active]?.id
  useLayoutEffect(() => {
    if (!row && activeId) document.getElementById(activeId)?.scrollIntoView?.({ block: "nearest" })
  }, [activeId, row, hidden])
  const context = store.snapshot()
  const selected = context.selection.map((target, index) => (
    <Fragment key={target.id}>
      {index > 0 && " "}
      <span className="whitespace-nowrap">
        JOB-{target.id}
        {index < context.selection.length - 1 && ","}
      </span>
    </Fragment>
  ))
  const priorities = new Set(table(context)?.selected.flatMap((item) => (item.type === "job" ? [item.priority] : [])))
  const priorityHint =
    priorities.size === 1 ? t("actions.current_priority", { priority: t("priority_values." + [...priorities][0]) }) : t("actions.mixed_priorities")
  function fail(reason: unknown) {
    setPending(false)
    setError(errorMessage(reason, t("bulk_action_error")))
  }
  async function execute(prepared: Preparation) {
    setPending(true)
    try {
      const result = await prepared.execute(prepared.confirmation)
      if (result?.message) notify(result.message)
      onClose()
    } catch (reason) {
      if (abort.current.signal.aborted) return
      if (!(reason instanceof ApiError))
        reportHandledError(reason, { surface: "dashboard", operation: "action", stage: "execute", recoverability: "retryable" })
      notify(errorMessage(reason, t("bulk_action_error")))
      onClose()
    }
  }
  function prepare(action: Row, input?: string) {
    try {
      const prepared = client.current?.prepare(action, input)
      if (!prepared) throw new Error(t("actions.stale"))
      if (prepared.confirmation) {
        setRow(action)
        setReview(prepared)
        setValue(input ?? "")
      } else void execute(prepared)
    } catch (reason) {
      // handled-error-expected: owner input validation or a stale prepared row.
      fail(reason)
    }
  }
  async function choose(action: Row) {
    if (pending || action.disabled) return
    setError("")
    if (!["form", "picker", "form-confirmation"].includes(action.flow)) return prepare(action)
    setRow(action)
    setValue(
      action.key === "edit_folder"
        ? (folder?.name ?? "")
        : action.key === "columns"
          ? JSON.stringify(p.preferences.visible_columns.filter((key) => p.controls.columns.optional.some((col) => col.key === key)))
          : ""
    )
    const choices: Record<string, () => string[][]> = {
      group: () => groupKeys.map((key) => [key, key === "none" ? t("actions.none") : dashboardColumnLabel("job", key, t)]),
      sort: () => sortOptions(view),
      set_priority: () => p.controls.priorities?.map((option) => [option.value, t("priority_values." + option.value)]) ?? [],
      export_selection: () => [
        ["csv", "CSV"],
        ["json", "JSON"]
      ]
    }
    setOptions(choices[action.key]?.() ?? [])
    if (["retry_provider", "add_to_epic", "apply_tag", "assign_owner"].includes(action.key)) {
      setPending(true)
      try {
        const result = await requestJobs(store.snapshot(), action.key, { options_only: true }, abort.current.signal)
        setOptions(result.options ?? [])
        setPending(false)
      } catch (reason) {
        // handled-error-expected: the API reports request failures and cancellation needs no alert.
        if (!abort.current.signal.aborted) fail(reason)
      }
    }
  }
  function back() {
    if (pending || !row) return onClose()
    setError("")
    if (review && row.flow === "form-confirmation") {
      setReview(undefined)
      return
    }
    setRow(undefined)
    setOptions([])
    setReview(undefined)
    setValue("")
  }
  const title = row?.label ?? t("actions.title")
  const columns: string[] = row?.key === "columns" ? JSON.parse(value) : []
  return (
    <Modal
      open={!hidden}
      label={title}
      onClose={back}
      backdropClassName="fixed inset-0 z-50 flex items-start justify-center bg-black/50 px-3 pt-[7dvh] backdrop-blur-sm"
      className="w-full max-w-2xl overflow-hidden rounded-2xl bg-surface shadow-xl"
    >
      <div ref={panel} className={`min-h-[min(24rem,60dvh)] max-h-[75dvh] p-3 ${row ? "overflow-y-auto" : "flex flex-col"}`}>
        {row && (
          <div className="mb-4 flex items-center gap-3 border-b border-border px-2 pb-3">
            <Button variant="secondary" size="sm" onClick={back} disabled={pending}>
              {t("actions.back")}
            </Button>
            <span className="text-lg text-brand" aria-hidden>
              &gt;
            </span>
            <span className="truncate text-text-secondary">{title}</span>
            <kbd className="ml-auto rounded border border-border px-1 text-xs">Esc</kbd>
          </div>
        )}
        {!row ? (
          <>
            <div className="mb-2 flex shrink-0 items-center gap-2 border-b border-border bg-surface pb-3">
              <span aria-hidden className="text-xl font-bold text-brand">
                &gt;
              </span>
              <Input
                aria-label={title}
                placeholder={title}
                aria-activedescendant={activeId}
                value={query}
                onChange={(event) => {
                  setQuery(event.target.value)
                  setActive(0)
                }}
                onKeyDown={(event) => {
                  if (!matches.length || event.nativeEvent.isComposing) return
                  if (event.key === "Enter") {
                    // Opening a picker moves focus to Back before the browser activates Enter.
                    event.preventDefault()
                    if (!event.repeat) void choose(matches[active])
                    return
                  }
                  if (event.key === "ArrowDown" || event.key === "ArrowUp") {
                    event.preventDefault()
                    const next = (active + (event.key === "ArrowDown" ? 1 : -1) + matches.length) % matches.length
                    setActive(next)
                  }
                }}
              />
            </div>
            <div className="min-h-0 overflow-y-auto">
              {selected.length > 0 && p.subject === "job" && <p className="mb-2 wrap-anywhere px-3 font-mono text-xs text-text-secondary">{selected}</p>}
              {rows && !matches.length && <p>{t("actions.empty")}</p>}
              {matches.map((action, i) => (
                <button
                  type="button"
                  key={action.id}
                  id={action.id}
                  disabled={!!action.disabled || pending}
                  onClick={() => void choose(action)}
                  className={
                    "flex w-full items-center gap-3 rounded-lg px-3 py-2 text-left text-sm hover:bg-surface-raised disabled:opacity-60 " +
                    (active === i ? "bg-brand/10 text-brand-emphasis" : "")
                  }
                >
                  <span
                    className={
                      "grid size-8 shrink-0 place-items-center rounded-lg " +
                      (active === i
                        ? "bg-brand/20 text-brand"
                        : action.target === "selection"
                          ? "bg-info-surface text-info-text"
                          : "bg-neutral-surface text-neutral-text")
                    }
                  >
                    <action.icon className="size-4" />
                  </span>
                  <span>
                    {action.group} · <strong>{action.label}</strong>
                    {action.key === "set_priority" && <span className="block text-xs text-text-secondary">{priorityHint}</span>}
                    {action.disabled && <span className="block text-xs">{action.disabled}</span>}
                  </span>
                  {action.flow !== "direct" && <ChevronIcon className="ml-auto size-4 shrink-0" />}
                </button>
              ))}
            </div>
          </>
        ) : (
          <>
            <div className="space-y-3 px-2 text-sm">
              <h2 className="text-lg font-semibold">{title}</h2>
              {row.target === "selection" && <p className="wrap-anywhere font-mono text-sm">{selected}</p>}
              {["edit_folder", "delete_folder"].includes(row.key) && (
                <p>
                  {folder?.name} · #{folder?.id}
                </p>
              )}
              {review ? (
                <>
                  <p>{options.find(([key]) => key === value)?.[1] ?? value}</p>
                  <p>
                    {t(
                      "actions." +
                        (row.key.startsWith("retry")
                          ? "retry_warning"
                          : row.key === "close"
                            ? "close_warning"
                            : row.key === "delete_folder"
                              ? "delete_warning"
                              : "confirm_all")
                    )}
                  </p>
                </>
              ) : (
                <>
                  {row.key === "set_priority" && <p className="text-text-secondary">{priorityHint}</p>}
                  {options.map(([key, label]) => (
                    <Button key={key} className="w-full justify-start" variant="secondary" disabled={pending} onClick={() => prepare(row, key)}>
                      {label}
                    </Button>
                  ))}
                  {row.key === "columns" &&
                    p.controls.columns.optional.map((col) => (
                      <div key={col.key}>
                        <Checkbox
                          label={col.title}
                          checked={columns.includes(col.key)}
                          onChange={(event) =>
                            setValue(JSON.stringify(event.target.checked ? [...columns, col.key] : columns.filter((key) => key !== col.key)))
                          }
                        />
                      </div>
                    ))}
                  {["save_folder", "edit_folder", "apply_tag", "columns"].includes(row.key) ? (
                    <form
                      className="flex gap-2"
                      onSubmit={(event) => {
                        event.preventDefault()
                        prepare(row, value)
                      }}
                    >
                      {row.key !== "columns" && <Input required aria-label={title} value={value} onChange={(event) => setValue(event.target.value)} />}
                      <Button type="submit" disabled={pending || !value.trim()}>
                        {t(row.flow === "form-confirmation" ? "actions.review" : "actions.apply")}
                      </Button>
                    </form>
                  ) : (
                    !pending && !options.length && <p>{t("actions.empty")}</p>
                  )}
                </>
              )}
            </div>
          </>
        )}
        {(pending || !rows) && <p role="status">{t("loading")}</p>}
        {error && <p role="alert">{error}</p>}
      </div>
      <div className="flex justify-end gap-2 border-t border-border bg-surface-raised px-4 py-2">
        <Button size="sm" variant="secondary" onClick={onClose}>
          {t("cancel")}
        </Button>
        {review && row && (
          <Button
            size="sm"
            disabled={pending}
            variant={["close", "delete_folder"].includes(row.key) ? "danger" : "primary"}
            onClick={() => void execute(review)}
          >
            {t("actions.confirm")}
          </Button>
        )}
      </div>
    </Modal>
  )
}

function ReviewScreen({ decision, prefix }: { decision: Decision; prefix: string }) {
  const { t } = useT("dashboard")
  const [approved, setApproved] = useState<number[]>([])
  return (
    <Modal open label={t("actions.commit_review_approval")} onClose={() => decision.finish(false)} className="w-full max-w-5xl rounded-lg bg-surface p-5">
      <h2 className="font-semibold">{t("actions.review_approve")}</h2>
      <div className="max-h-[65dvh] overflow-auto">
        {decision.reviews.map((job) => (
          <section className="space-y-2 border-b border-border py-4" key={job.id}>
            <a className="text-brand" href={withRoutePrefix(job.job_path, prefix)} target="_blank" rel="noreferrer">
              JOB-{job.id} · {job.repository.slug} · {job.title}
            </a>
            <code className="block wrap-anywhere text-xs text-text-secondary">{job.head_sha}</code>
            <pre className="overflow-x-auto bg-surface-raised p-3 text-xs">{job.diff || t("actions.no_diff")}</pre>
            <Checkbox
              label={t("approve") + " JOB-" + job.id}
              checked={approved.includes(job.id)}
              onChange={(event) => setApproved(event.target.checked ? [...approved, job.id] : approved.filter((id) => id !== job.id))}
            />
          </section>
        ))}
      </div>
      <div className="mt-4 flex flex-wrap justify-end gap-2">
        <Button variant="secondary" onClick={() => decision.finish(false)}>
          {t("cancel")}
        </Button>
        <Button disabled={approved.length !== decision.reviews.length} onClick={() => decision.finish(true)}>
          {t("actions.commit_review_approval")}
        </Button>
      </div>
    </Modal>
  )
}
