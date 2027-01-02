import { useQueryClient } from "@tanstack/react-query"
import { useEffect, useRef, useState } from "react"
import { useActionContext } from "@app/actions/ActionScope"
import { ActionClient } from "@app/actions/client"
import type { Choice, Row } from "@app/actions/types"
import { Input } from "@app/components/Input"
import { Modal } from "@app/components/Modal"
import { buttonClasses } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { useActionPublisher } from "@app/pluginSdk"
import type { CoworkerSummary } from "../api/coworkers"

type Review = { row: Row; target: string; prepared: NonNullable<ReturnType<ActionClient["prepare"]>> }

export function CoworkerActions({ coworker }: { coworker?: CoworkerSummary }) {
  const { t } = useT("coworkers")
  const store = useActionContext()
  const queries = useQueryClient()
  const [client, setClient] = useState<ActionClient>()
  useEffect(() => () => client?.dispose(), [client, store])
  const [message, setMessage] = useState("")
  useActionPublisher(coworker?.action_revision ? { current: { type: "coworkers.coworker", id: String(coworker.id), revision: coworker.action_revision } } : {})
  if (!store?.snapshot().plugins.includes("coworkers")) return null
  return (
    <>
      <button
        className={buttonClasses("secondary", "sm")}
        onClick={() => {
          setMessage("")
          setClient(
            new ActionClient(store, {
              stale: () => setClient(undefined),
              result: (result) => setMessage(result.message || ""),
              invalidate: (keys) => keys.forEach((key) => void queries.invalidateQueries({ queryKey: [key] }))
            })
          )
        }}
      >
        {t("actions.title")}
      </button>
      {message && (
        <span role="status" className="text-sm">
          {message}
        </span>
      )}
      {client && <Controls handle={coworker?.handle} close={() => setClient(undefined)} client={client} />}
    </>
  )
}

function Controls({ handle, close, client }: { handle?: string; close: () => void; client: ActionClient }) {
  const { t } = useT("coworkers")
  const [rows, setRows] = useState<Row[]>([])
  const [picker, setPicker] = useState<Row>()
  const [choices, setChoices] = useState<Choice[]>([])
  const [query, setQuery] = useState("")
  const input = useRef<HTMLInputElement>(null)
  const [previousQuery, setPreviousQuery] = useState("")
  const [review, setReview] = useState<Review>()
  const [loading, setLoading] = useState(true)
  const [attempt, setAttempt] = useState(0)
  const [busy, setBusy] = useState(false)
  const [index, setIndex] = useState(0)

  // Discovery returns the complete coworker command list. Only target
  // lookups need a new server request when the search text changes.
  const targetQuery = picker ? query : ""
  useEffect(() => {
    const abort = new AbortController()
    const { signal } = abort
    setLoading(true)
    setIndex(0)
    async function load() {
      if (picker) {
        const results = await client.lookup(picker, targetQuery, signal)
        if (!signal.aborted) setChoices(results)
      } else {
        const results = await client.search(t("actions.group"), signal)
        if (!signal.aborted) setRows(results.filter((row) => row.id.startsWith("coworkers.controls.")))
      }
      if (!signal.aborted) setLoading(false)
    }
    void load()
    return () => abort.abort()
  }, [client, picker, targetQuery, attempt, t])

  async function execute(item: Review) {
    setBusy(true)
    try {
      await item.prepared.execute(item.prepared.confirmation)
    } finally {
      setBusy(false)
    }
  }
  function select(row: Row, choice?: Choice) {
    if (row.disabled || choice?.type === "coworkers.busy" || busy) return
    if (row.target === "explicit" && !choice) {
      setPreviousQuery(query)
      input.current?.focus()
      setPicker(row)
      setQuery("")
      return
    }
    const prepared = client.prepare(row, undefined, choice)
    if (!prepared) return
    const item = { row, target: choice?.label || "@" + handle, prepared }
    if (prepared.confirmation) setReview(item)
    else void execute(item)
  }
  const terms = query.trim().toLocaleLowerCase().split(/\s+/)
  const matches = rows.filter((row) => {
    const text = [row.group, row.label, ...row.aliases].join(" ").toLocaleLowerCase()
    return terms.every((term) => text.includes(term))
  })
  // ActionClient intentionally isolates failed providers as empty batches.
  // Only filtering a populated list can establish a genuine no-match result.
  const noMatch = !picker && rows.length > 0 && !matches.length
  const options = picker
    ? choices.map((choice) => ({ label: choice.label, row: picker, choice }))
    : matches.map((row) => ({ label: row.label, row, choice: undefined }))
  const note =
    review &&
    (review.row.key === "destroy"
      ? t("archive.consequences")
      : review.row.key === "restore"
        ? t("archive.restore_summary")
        : t("actions.consequence." + review.row.key))
  return (
    <Modal
      open
      label={t("actions.title")}
      onClose={close}
      backdropClassName="fixed inset-0 z-50 flex items-center justify-center bg-black/40 px-2 pt-[max(0.5rem,env(safe-area-inset-top))] pb-[max(0.5rem,env(safe-area-inset-bottom))] backdrop-blur-sm sm:p-4"
      className={`flex w-full max-w-2xl flex-col overflow-y-auto rounded-2xl bg-surface text-text-primary shadow-xl sm:max-h-[90dvh] ${review ? "max-sm:max-h-full" : "max-sm:h-full"}`}
    >
      {review ? (
        <div className="space-y-3 p-5">
          <h2 className="wrap-anywhere font-semibold">
            {review.row.label} · {review.target}
          </h2>
          <p className="text-sm text-text-secondary">{note}</p>
          <div className="flex flex-wrap justify-end gap-2">
            <button className={buttonClasses("secondary", "sm")} onClick={close}>
              {t("archive.cancel")}
            </button>
            <button className={buttonClasses("primary", "sm")} disabled={busy} onClick={() => void execute(review)}>
              {review.row.label}
            </button>
          </div>
        </div>
      ) : (
        <>
          <div className="flex shrink-0 items-center gap-3 border-b border-border p-3 sm:p-4">
            <span className="text-xl font-bold text-brand">&gt;</span>
            <Input
              ref={input}
              className="min-w-0 border-0! focus:ring-0!"
              aria-label={picker?.label || t("actions.title")}
              placeholder={picker?.label || t("actions.search")}
              value={query}
              disabled={busy}
              maxLength={220}
              onChange={(e) => {
                setIndex(0)
                setQuery(e.target.value)
              }}
              onKeyDown={(e) => {
                if (loading || !options.length) return
                if (e.key === "ArrowDown" || e.key === "ArrowUp") {
                  e.preventDefault()
                  setIndex((index + (e.key === "ArrowDown" ? 1 : -1) + options.length) % options.length)
                }
                if (e.key === "Enter" && options[index]) select(options[index].row, options[index].choice)
              }}
            />
            <button className="rounded border border-border px-1 text-xs text-text-secondary" onClick={close}>
              {t("archive.cancel")}
            </button>
          </div>
          <div className="min-h-0 flex-1 overflow-y-auto p-2 sm:max-h-[60dvh]">
            {picker && (
              <button
                className="p-2 text-sm text-brand"
                onClick={() => {
                  setPicker(undefined)
                  setQuery(previousQuery)
                  input.current?.focus()
                }}
              >
                ← {picker.label}
              </button>
            )}
            {loading ? (
              <p className="p-3">{t("loading")}</p>
            ) : options.length ? (
              options.map(({ row, label, choice }, i) => {
                const blocked = row.disabled || choice?.type === "coworkers.busy"
                const picking = !choice && row.target === "explicit"
                const immediate = !picking && (row.flow === "direct" || row.flow === "picker")
                const context = picking ? t("actions.choose") : row.target === "current" && handle ? "@" + handle : null
                return (
                  <button
                    key={choice?.id || row.id}
                    ref={(node) => {
                      if (i === index) node?.scrollIntoView?.({ block: "nearest" })
                    }}
                    disabled={busy || !!blocked}
                    className={`flex w-full items-center gap-2 rounded-lg p-2 text-left sm:gap-3 sm:px-3 text-sm hover:bg-brand/10 disabled:opacity-60 ${i === index ? "bg-brand/10 text-brand" : ""}`}
                    onClick={() => select(row, choice)}
                  >
                    <span className="grid size-8 shrink-0 place-items-center rounded-lg bg-brand/10 text-brand">
                      <row.icon className="size-4" />
                    </span>
                    <span className="min-w-0 wrap-anywhere">
                      {!choice && row.group + " · "}
                      <strong>{label}</strong>
                      {(row.disabled || context) && <span className="block text-xs text-text-secondary">{row.disabled || context}</span>}
                    </span>
                    {!blocked && (
                      <span className="ml-auto shrink-0 text-lg">
                        <span aria-hidden>{immediate ? "↵" : "›"}</span>
                        <span className="sr-only">{t(immediate ? "actions.immediate" : "actions.continue")}</span>
                      </span>
                    )}
                  </button>
                )
              })
            ) : (
              <div className="space-y-3 px-4 py-12 text-center text-sm">
                <p role="status" className="font-semibold">
                  {noMatch ? t("actions.empty") : picker ? t("actions.noTargets") : t("actions.unavailable")}
                </p>
                <button
                  className={buttonClasses("secondary", "sm")}
                  onClick={() => {
                    if (noMatch) setQuery("")
                    else setAttempt((value) => value + 1)
                    input.current?.focus()
                  }}
                >
                  {noMatch ? t("actions.showAll") : t("actions.retry")}
                </button>
              </div>
            )}
          </div>
          <div className="hidden shrink-0 flex-wrap items-center gap-4 border-t sm:flex border-border px-5 py-3 text-xs text-text-secondary">
            <span>{t("actions.moveHint")}</span>
            <span>{t("actions.selectHint")}</span>
            <span>{t("actions.cancelHint")}</span>
            {handle && <strong className="ml-auto">@{handle}</strong>}
          </div>
        </>
      )}
    </Modal>
  )
}
