import { reportHandledError } from "../../lib/handledErrorReporting"
import { ApiError } from "../../api/client"
import { useEffect, useRef, useState, type FormEvent } from "react"
import { useTranslation } from "react-i18next"
import { Button } from "../../components/Button"
import { CloseIcon } from "../../components/CloseIcon"
import { Input } from "../../components/Input"
import { Modal } from "../../components/Modal"
import { styles } from "../../components/goto/styles"
import { GoToIcon } from "../../components/goto/icons"
import { ShortcutLayer } from "../../contexts/ShortcutsContext"

type Answer = { rows: { title: string; text: string }[]; incomplete?: boolean }
export type Search = (query: string, path: string, signal: AbortSignal) => Promise<Answer | void>

export function SearchForm({ title, close, search, code }: { title: string; close(): void; search: Search; code?: boolean }) {
  const { t } = useTranslation("nav")
  const pending = useRef<AbortController>()
  const [answer, setAnswer] = useState<Answer>()
  const [busy, setBusy] = useState(false)
  const [failed, setFailed] = useState(false)
  useEffect(() => () => pending.current?.abort(), [])
  function reset() {
    pending.current?.abort()
    setBusy(false)
    setAnswer(undefined)
    setFailed(false)
  }
  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const data = new FormData(event.currentTarget)
    const query = String(data.get("query")).trim()
    if (!query || busy) return
    reset()
    const controller = new AbortController()
    pending.current = controller
    const signal = controller.signal
    setBusy(true)
    try {
      const result = await search(query, String(data.get("path") ?? "").trim(), signal)
      if (!signal.aborted && result) setAnswer(result)
    } catch (error) {
      if (!signal.aborted && !(error instanceof ApiError))
        reportHandledError(error, { surface: "actions", operation: "search", stage: "request", recoverability: "retryable" })
      if (!signal.aborted) setFailed(true)
    } finally {
      if (!signal.aborted) setBusy(false)
    }
  }
  return (
    <ShortcutLayer>
      <Modal open label={title} onClose={close} backdropClassName={styles.backdrop} className={styles.panel + " max-h-[80dvh]"}>
        <form onSubmit={submit} onChange={reset} className="space-y-3 p-4">
          <h2 className="break-words text-sm font-semibold">{title}</h2>
          <div className="flex items-center gap-3">
            <GoToIcon name="search" className="size-5 shrink-0 text-brand" />
            <Input name="query" required maxLength={256} className="min-w-0 flex-1" aria-label={t("search_label")} placeholder={t("search_placeholder")} />
            <Button type="submit" disabled={busy}>
              {t("workspace_actions.search")}
            </Button>
            <Button type="button" size="icon" variant="secondary" aria-label={t("go_to.close_label")} onClick={close}>
              <CloseIcon />
            </Button>
          </div>
          {code && <Input name="path" maxLength={512} aria-label={t("workspace_actions.path")} placeholder={t("workspace_actions.path")} />}
        </form>
        <div role="status" className="overflow-y-auto px-4 text-sm">
          {busy && <p className="pb-4">{t("go_to.searching")}</p>}
          {failed && <p className="pb-4 text-danger">{t("workspace_actions.unavailable")}</p>}
          {answer?.incomplete && <p className="pb-4">{t("workspace_actions.partial")}</p>}
          {answer && !answer.rows.length && !answer.incomplete && <p className="pb-4">{t("workspace_actions.none")}</p>}
          {answer?.rows.map(({ title: heading, text }, index) => (
            <article key={index} className="break-words border-t border-border py-3">
              <h3 className="font-semibold">{heading}</h3>
              <p className="mt-1 whitespace-pre-wrap text-text-muted">{text}</p>
            </article>
          ))}
        </div>
      </Modal>
    </ShortcutLayer>
  )
}
