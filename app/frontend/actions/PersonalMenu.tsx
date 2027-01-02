import { useQueryClient } from "@tanstack/react-query"
import { useEffect, useState } from "react"
import { ActionClient } from "./client"
import type { ActionContext } from "./context"
import type { Choice, Result, Row } from "./types"
import { Button } from "../components/Button"
import { Input } from "../components/Input"
import { Modal } from "../components/Modal"
import { useT } from "../hooks/useT"
import { reportHandledError } from "../lib/handledErrorReporting"
import { errorMessage } from "../lib/errorMessage"

type Review = { row: Row; choice?: Choice; execute: (confirmed: boolean) => Promise<Result | undefined> }

export const panelClass = "max-h-[85dvh] w-full max-w-2xl overflow-y-auto rounded-[var(--radius-panel)] bg-surface p-5 shadow-[var(--shadow-panel)]"

// An owner entry point uses the same discovery, picker and one-shot review
// as a shell client. Never render other providers in this local menu.
type MenuProps = {
  store: ActionContext
  group: string
  currentName?: string
  close(): void
  onCompleted(label: string): void
}

export function PersonalMenu({ store, group, currentName, close, onCompleted }: MenuProps) {
  const { t } = useT("common")
  const queryClient = useQueryClient()
  const inbox = store.snapshot().focus?.type === "inbox"
  const [attempt, setAttempt] = useState(0)
  const [client, setClient] = useState<ActionClient>()
  const [rows, setRows] = useState<Row[]>()
  const [picker, setPicker] = useState<Row>()
  const [query, setQuery] = useState("")
  const [choices, setChoices] = useState<Choice[]>()
  const [review, setReview] = useState<Review>()
  const [running, setRunning] = useState(false)
  const [error, setError] = useState<string>()

  useEffect(() => {
    const controller = new AbortController()
    const actions = new ActionClient(store)
    const unsubscribe = store.subscribe(close)
    setClient(actions)
    // Refresh is always available in the inbox. An empty result here means
    // discovery failed. Give startup requests time to drain between reads.
    const delays = inbox ? [1000, 2000] : []
    let retryTimer: number | undefined
    async function discover() {
      const results = await actions.search(group, controller.signal)
      if (controller.signal.aborted) return
      const personal = results.filter((row) => row.id.startsWith("core.personal."))
      const delay = delays.shift()
      if (!personal.length && delay !== undefined) {
        retryTimer = window.setTimeout(discover, delay)
        return
      }
      setRows(personal)
    }
    // On startup, finishing one query can immediately enable another. Give
    // the queue a quiet interval before starting the shared provider clock.
    // A stuck background query must not prevent discovery or manual retry.
    let unsubscribeQueries: (() => void) | undefined
    let deadline: number | undefined
    function stopWaiting() {
      unsubscribeQueries?.()
      window.clearTimeout(deadline)
      window.clearTimeout(retryTimer)
    }
    function start() {
      stopWaiting()
      void discover()
    }
    if (inbox && attempt === 0 && queryClient.isFetching()) {
      unsubscribeQueries = queryClient.getQueryCache().subscribe(() => {
        window.clearTimeout(retryTimer)
        if (!queryClient.isFetching()) retryTimer = window.setTimeout(start, 350)
      })
      deadline = window.setTimeout(start, 6000)
    } else start()
    return () => {
      stopWaiting()
      controller.abort()
      unsubscribe()
      actions.dispose()
    }
  }, [store, close, attempt, group, inbox, queryClient])

  useEffect(() => {
    if (!client || !picker) return
    const controller = new AbortController()
    setChoices(undefined)
    void client.lookup(picker, query, controller.signal).then((results) => {
      if (!controller.signal.aborted) setChoices(results)
    })
    return () => controller.abort()
  }, [client, picker, query])

  function retryDiscovery() {
    setRows(undefined)
    setAttempt((number) => number + 1)
  }

  function back() {
    if (review) setReview(undefined)
    else if (picker) {
      setPicker(undefined)
      setQuery("")
    } else close()
  }

  async function execute(operation: Review, confirmed: boolean) {
    setRunning(true)
    try {
      const result = await operation.execute(confirmed)
      if (result?.status === "cancelled") {
        setPicker(undefined)
        setReview(undefined)
        setQuery("")
        setRunning(false)
        retryDiscovery()
        return
      }
      if (result?.status === "completed") onCompleted(operation.row.label)
      close()
    } catch (cause) {
      reportHandledError(cause, { surface: "actions", operation: operation.row.key, stage: "execute", recoverability: "retryable" })
      setError(errorMessage(cause, t("personal.failed")))
      setRunning(false)
    }
  }

  function choose(row: Row, choice?: Choice) {
    if (row.target === "explicit" && !choice) return setPicker(row)
    const prepared = client?.prepare(row, undefined, choice)
    if (!prepared) return setError(t("personal.failed"))
    const operation = { row, choice, execute: prepared.execute }
    if (prepared.confirmation) setReview(operation)
    else void execute(operation, false)
  }

  const title = review?.row.label ?? picker?.label ?? t("personal.actions")
  return (
    <Modal open={!running} onClose={error ? close : back} label={title} className={panelClass}>
      <div className="space-y-4 text-sm text-text-primary">
        <h2 className="text-lg font-semibold">{title}</h2>
        {error ? (
          <p role="alert">{error}</p>
        ) : review ? (
          <>
            <p className="break-words">{review.choice?.label ?? currentName}</p>
            <p>{t("personal." + review.row.key + "_review")}</p>
            <div className="flex justify-end gap-2">
              <Button variant="secondary" onClick={back}>
                {t("personal.back")}
              </Button>
              <Button variant={review.row.key === "mark_all_read" ? "primary" : "danger"} onClick={() => void execute(review, true)}>
                {t("confirm")}
              </Button>
            </div>
          </>
        ) : picker ? (
          <>
            <Input
              aria-label={t("personal.find")}
              placeholder={t("personal.find")}
              maxLength={256}
              value={query}
              onChange={(event) => setQuery(event.target.value)}
            />
            {!choices ? (
              <p>{t("loading")}</p>
            ) : !choices.length ? (
              <p>{t("personal.empty")}</p>
            ) : (
              choices.map((choice) => (
                <button
                  type="button"
                  key={choice.id}
                  className="block w-full break-words rounded p-2 text-left hover:bg-surface-raised"
                  onClick={() => choose(picker, choice)}
                >
                  {choice.label}
                </button>
              ))
            )}
          </>
        ) : !rows ? (
          <p>{t("loading")}</p>
        ) : !rows.length && inbox ? (
          <p role="alert">{t("personal.discovery_failed")}</p>
        ) : !rows.length ? (
          <p>{t("personal.empty")}</p>
        ) : (
          <div>
            {rows.map((row) => (
              <button
                key={row.id}
                type="button"
                disabled={!!row.disabled}
                onClick={() => choose(row)}
                className="flex w-full flex-wrap items-center gap-2 rounded p-2 text-left hover:bg-surface-raised disabled:text-text-muted"
              >
                <row.icon className="size-4" />
                <span>
                  {row.group} · {row.label}
                </span>
                <span className="ml-auto min-w-0 break-words text-xs text-text-secondary">
                  {row.disabled || (row.target === "current" && currentName) || (row.key.endsWith("_from") && t("personal.choose_theme"))}
                </span>
              </button>
            ))}
          </div>
        )}
        {(!review || error) && (
          <div className="flex flex-wrap gap-2">
            <Button variant="secondary" onClick={error ? close : back}>
              {t(picker && !error ? "personal.back" : "cancel")}
            </Button>
            {inbox && rows?.length === 0 && !error && <Button onClick={retryDiscovery}>{t("personal.retry")}</Button>}
          </div>
        )}
      </div>
    </Modal>
  )
}
