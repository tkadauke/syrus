import { useEffect, useRef, useState } from "react"
import { useActionContext } from "../../actions/ActionScope"
import { ActionClient } from "../../actions/client"
import type { Choice, Row } from "../../actions/types"
import { ChevronIcon } from "../../components/ChevronIcon"
import { Button } from "../../components/Button"
import { Input } from "../../components/Input"
import { Modal } from "../../components/Modal"
import { useT } from "../../hooks/useT"
import { ApiError } from "../../api/client"
import { reportHandledError } from "../../lib/handledErrorReporting"
import { errorMessage } from "../../lib/errorMessage"
import { collectChatInput } from "./ActionForm"
import { chatWorkspace } from "./actionContext"

// This entry is scoped to the conversation whose settings are open. Global
// discovery, shortcuts and recents remain the shell's responsibility.
export function ChatActionsMenu({ chatId, onClose }: { chatId: number; onClose(): void }) {
  const { t } = useT("chat")
  const store = useActionContext()
  const client = useRef<ActionClient | null>(null)
  const list = useRef<HTMLDivElement>(null)
  const inputRef = useRef<HTMLInputElement>(null)
  const formController = useRef<AbortController | null>(null)
  const [searchFocused, setSearchFocused] = useState(false)
  const [query, setQuery] = useState("")
  const [rows, setRows] = useState<Row[]>()
  const [incomplete, setIncomplete] = useState(false)
  const [picker, setPicker] = useState<Row>()
  const [filter, setFilter] = useState("")
  const [choices, setChoices] = useState<Choice[]>()
  const [review, setReview] = useState<Row>()
  const [busy, setBusy] = useState(false)
  const [failure, setFailure] = useState("")
  const [refresh, setRefresh] = useState(0)
  const current = store?.snapshot().current
  const workspace = chatWorkspace(current)
  const title = picker?.label ?? review?.label ?? t("actions.menu")

  useEffect(() => {
    if (!store) return
    const instance = new ActionClient(store, {
      stale() {
        formController.current?.abort()
        setRows(undefined)
        setReview(undefined)
        setPicker(undefined)
        setRefresh((n) => n + 1)
      }
    })
    client.current = instance
    return () => {
      formController.current?.abort()
      instance.dispose()
      client.current = null
    }
  }, [store])

  useEffect(() => {
    const controller = new AbortController()
    const signal = controller.signal
    setRows(undefined)
    setIncomplete(false)
    const group = t("title")
    void client.current
      ?.search(group + " " + query, signal, (missing) => {
        if (missing.some((id) => id.endsWith(".chat"))) setIncomplete(true)
      })
      .then((items) => {
        if (!signal.aborted) setRows(items.filter((item) => item.group === group && item.id.split(".")[1] === "chat"))
      })
    return () => controller.abort()
  }, [query, refresh, store, t])

  useEffect(() => {
    if (!picker) return
    const controller = new AbortController()
    setChoices(undefined)
    void client.current?.lookup(picker, filter, controller.signal).then((items) => {
      if (!controller.signal.aborted) setChoices(items)
    })
    return () => controller.abort()
  }, [picker, filter])

  function back() {
    if (review) setReview(undefined)
    else if (picker) {
      setPicker(undefined)
      setFilter("")
    } else onClose()
  }

  async function choose(row: Row, choice?: Choice) {
    const host = client.current
    const context = store?.snapshot()
    if (!host || !context?.current || busy || row.disabled) return
    if (row.target === "explicit" && !choice) return setPicker(row)
    if (row.flow === "confirmation" && review !== row) return setReview(row)
    setBusy(true)
    setFailure("")
    try {
      let input
      if (row.flow === "form-confirmation") {
        const controller = new AbortController()
        formController.current = controller
        try {
          input = await collectChatInput({
            keyName: row.key,
            label: row.label,
            review: true,
            request: { id: row.id, context, targets: [context.current], signal: controller.signal }
          })
          if (!input) return
        } finally {
          formController.current = null
        }
      }
      const prepared = host.prepare(row, input, choice)
      const result = await prepared?.execute(row.flow === "form-confirmation" || row === review)
      if (result && result.status !== "cancelled") return onClose()
      if (!result) setFailure(t("actions.stale"))
    } catch (error) {
      if (!(error instanceof ApiError)) reportHandledError(error, { surface: "actions", operation: "chat", stage: "execute", recoverability: "retryable" })
      setFailure(error instanceof ApiError && error.status === 409 ? t("actions.stale") : errorMessage(error, t("actions.stale")))
    } finally {
      setBusy(false)
      setReview(undefined)
      setPicker(undefined)
      setFilter("")
      setRefresh((n) => n + 1)
    }
  }

  if (busy) return null
  if (!workspace || current?.id !== String(chatId))
    return (
      <Modal open onClose={onClose} label={title}>
        <p role="alert">{t("actions.stale")}</p>
        <Button onClick={onClose}>{t("back")}</Button>
      </Modal>
    )
  const firstEnabled = rows?.find((row) => !row.disabled)
  const itemStyle =
    "flex w-full items-center gap-3 rounded-lg px-3 py-2 text-left hover:enabled:bg-brand/10 focus:bg-brand/10 focus:text-brand focus-visible:outline-brand disabled:text-text-secondary"
  const defaultStyle = searchFocused ? "bg-brand/10 text-brand" : ""
  const consequence =
    review?.key === "destroy"
      ? t("archive_confirm_body")
      : review?.key === "clear_messages"
        ? t("clear_confirm")
        : review?.key === "cancel_coding_checkout"
          ? t("actions.cancel_checkout")
          : undefined
  return (
    <Modal
      open
      label={title}
      onClose={back}
      className="flex max-h-[85dvh] w-full max-w-2xl flex-col rounded-[var(--radius-panel)] bg-surface text-text-primary shadow-xl"
    >
      <div className="flex items-center gap-3 border-b border-border p-4">
        <span aria-hidden className="text-xl font-semibold text-brand">
          &gt;
        </span>
        {review ? (
          <h2 className="flex-1 font-semibold">{title}</h2>
        ) : (
          <Input
            ref={inputRef}
            onFocus={() => setSearchFocused(true)}
            onBlur={() => setSearchFocused(false)}
            aria-label={title}
            onKeyDown={(event) => {
              if (event.nativeEvent.isComposing) return
              const first = list.current?.querySelector<HTMLButtonElement>("button:enabled")
              if (event.key === "Enter") {
                // The editor may take focus during this keydown. Suppress the
                // browser's implicit form submission for the opening key.
                event.preventDefault()
                event.stopPropagation()
                if (!event.repeat) first?.click()
              }
              if (event.key === "ArrowDown") {
                event.preventDefault()
                first?.focus()
              }
            }}
            placeholder={title}
            value={picker ? filter : query}
            onChange={(event) => (picker ? setFilter(event.target.value) : setQuery(event.target.value))}
          />
        )}
        <Button size="sm" variant="secondary" onClick={back}>
          {t("back")}
        </Button>
      </div>
      <div className="truncate px-5 py-2 text-sm text-text-secondary">
        CHAT-{chatId} · {workspace.payload.chat.title}
      </div>
      {incomplete && !picker && !review && (
        <div role="alert" className="flex items-center justify-between gap-3 border-b border-border px-5 py-3 text-sm">
          <span>{t("actions.incomplete")}</span>
          <Button
            size="sm"
            variant="secondary"
            onClick={() => {
              inputRef.current?.focus()
              setRefresh((n) => n + 1)
            }}
          >
            {t("actions.retry")}
          </Button>
        </div>
      )}
      {failure && (
        <p role="alert" className="px-5 py-2 text-danger">
          {failure}
        </p>
      )}
      <div
        ref={list}
        className="overflow-y-auto p-2"
        onKeyDown={(event) => {
          if (review || !["ArrowUp", "ArrowDown"].includes(event.key)) return
          event.preventDefault()
          const buttons = Array.from(event.currentTarget.querySelectorAll<HTMLButtonElement>("button:enabled"))
          const index = buttons.indexOf(event.target as HTMLButtonElement) + (event.key === "ArrowDown" ? 1 : -1)
          if (index < 0) inputRef.current?.focus()
          else buttons[index]?.focus()
        }}
      >
        {review ? (
          <div className="space-y-4 p-3">
            <p>{consequence ?? t("confirm_command", { command: review.label })}</p>
            <div className="flex justify-end gap-2">
              <Button variant="secondary" onClick={back}>
                {t("cancel")}
              </Button>
              <Button variant={consequence ? "danger" : "primary"} onClick={() => void choose(review)}>
                {t("confirm")}
              </Button>
            </div>
          </div>
        ) : (
          <>
            {!(picker ? choices : rows) && <p role="status">{t("loading_chat")}</p>}
            {(picker || !incomplete) && (picker ? choices : rows)?.length === 0 && <p>{t("actions.empty")}</p>}
            {picker
              ? choices?.map((choice, index) => (
                  <button
                    key={choice.id}
                    className={`${itemStyle} [overflow-wrap:anywhere] ${index === 0 ? defaultStyle : ""}`}
                    onClick={() => void choose(picker, choice)}
                  >
                    {choice.label}
                  </button>
                ))
              : rows?.map((row) => (
                  <button
                    key={row.id}
                    disabled={!!row.disabled}
                    className={`${itemStyle} ${row === firstEnabled ? defaultStyle : ""}`}
                    onClick={() => void choose(row)}
                  >
                    <span className="rounded-lg bg-brand/10 p-2 text-brand">
                      <row.icon className="h-4 w-4" />
                    </span>
                    <span className="min-w-0 flex-1 font-semibold [overflow-wrap:anywhere]">
                      {row.label}
                      {row.flow !== "direct" && "…"}
                      {row.disabled && <small className="block font-normal">{row.disabled}</small>}
                    </span>
                    <span className="max-w-[32%] text-right text-xs text-text-secondary [overflow-wrap:anywhere]">
                      {row.target === "global"
                        ? t("actions.workspace")
                        : row.target === "explicit"
                          ? row.key === "new_in_repository"
                            ? t("actions.choose_repository")
                            : t("actions.choose")
                          : `CHAT-${chatId}`}
                    </span>
                    {row.flow === "direct" ? (
                      <span aria-hidden className="w-4">
                        ↵
                      </span>
                    ) : (
                      <ChevronIcon className="h-4 w-4 shrink-0" />
                    )}
                  </button>
                ))}
          </>
        )}
      </div>
    </Modal>
  )
}
