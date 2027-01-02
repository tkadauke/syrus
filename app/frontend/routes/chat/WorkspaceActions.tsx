import { useEffect, useRef, useState } from "react"
import { useActionContext } from "../../actions/ActionScope"
import { ActionClient } from "../../actions/client"
import type { ActionContext } from "../../actions/context"
import type { Choice, Row } from "../../actions/types"
import { NoticeToast } from "../../components/NoticeToast"
import { Button, Input, Modal } from "../../components/ui"
import { useShortcutPreferences } from "../../contexts/ShortcutsContext"
import { matches, owned } from "../../shortcuts/keyboard"
import { hasDismissLayers } from "../../lib/dismissLayers"
import { useT } from "../../hooks/useT"

type Props = { provider: string; target: string; consequence?: (key: string) => string }

// A local entry point for the mounted workspace only. Discovery, permission
// checks, picker identities and cancellation all go through the shared client.
export function WorkspaceActions(props: Props) {
  const context = useActionContext()
  const { t } = useT("chat")
  const [open, setOpen] = useState(false)
  const [notice, setNotice] = useState("")
  const { singleCharacter } = useShortcutPreferences()
  const enabled = context?.snapshot().plugins.includes(props.provider.split(".")[0])
  useEffect(() => {
    if (!enabled || open || !singleCharacter) return
    function shortcut(event: KeyboardEvent) {
      if (event.repeat || !matches(event, ">", false) || owned(event, false, false)) return
      if (
        // Inline editor toolbars can use aria-modal even when no overlay is open.
        hasDismissLayers() ||
        document.querySelector('dialog[open], [aria-modal="true"]:is([aria-labelledby],[aria-label],[role="alertdialog"])') ||
        (event.target instanceof Element && event.target.closest('[aria-modal="true"]'))
      )
        return
      event.preventDefault()
      setOpen(true)
    }
    document.addEventListener("keydown", shortcut)
    return () => document.removeEventListener("keydown", shortcut)
  }, [enabled, open, singleCharacter])
  if (!context || !enabled) return null
  return (
    <>
      <Button size="sm" variant="secondary" aria-haspopup="dialog" onClick={() => setOpen(true)}>
        {t("workspace_actions.title")}
      </Button>
      <NoticeToast message={notice} onDismiss={() => setNotice("")} />
      {open && <ActionDialog {...props} announce={setNotice} context={context} close={() => setOpen(false)} />}
    </>
  )
}

function ActionDialog({
  context,
  provider,
  target,
  consequence,
  close,
  announce
}: Props & { announce: (message: string) => void; context: ActionContext; close: () => void }) {
  const { t } = useT("chat")
  const [client, setClient] = useState<ActionClient>()
  const [epoch, refresh] = useState(0)
  const [rows, setRows] = useState<Row[]>([])
  const [choices, setChoices] = useState<Choice[]>([])
  const [row, setRow] = useState<Row>()
  const [search, setSearch] = useState("")
  const [value, setValue] = useState("")
  const [busy, setBusy] = useState(false)
  const [loading, setLoading] = useState(true)
  const [readFailed, setReadFailed] = useState(false)
  const [error, setError] = useState("")
  const input = useRef<HTMLInputElement>(null)
  const backButton = useRef<HTMLButtonElement>(null)
  const list = useRef<HTMLDivElement>(null)
  const [active, setActive] = useState(0)
  function back() {
    setRow(undefined)
    setValue("")
    setChoices([])
    setError("")
    setActive(0)
  }
  useEffect(() => {
    const instance = new ActionClient(context, {
      readFailed() {
        setReadFailed(true)
      },
      stale() {
        setRows([])
        back()
        refresh((n) => n + 1)
      }
    })
    setClient(instance)
    return () => instance.dispose()
  }, [context])
  useEffect(() => {
    if (!client || busy || (row && row.flow !== "picker")) return
    const cancel = new AbortController()
    const { signal } = cancel
    setReadFailed(false)
    setLoading(true)
    setActive(0)
    if (row) {
      setChoices([])
      void client.lookup(row, value, signal).then((result) => {
        if (!signal.aborted) {
          setChoices(result)
          setLoading(false)
        }
      })
    } else {
      setRows([])
      void client.search(search, signal, provider).then((result) => {
        if (!signal.aborted) {
          setRows(result)
          setLoading(false)
        }
      })
    }
    return () => cancel.abort()
  }, [client, epoch, provider, search, row, value, busy])
  useEffect(() => {
    const target = input.current ?? backButton.current
    target?.focus()
  }, [row])
  useEffect(() => {
    list.current?.children[active]?.scrollIntoView?.({ block: "nearest" })
  }, [active])
  async function execute(item: Row, choice?: Choice) {
    const prepared = client?.prepare(item, value, choice)
    if (!prepared || busy) return
    setBusy(true)
    const result = await prepared.execute(item.flow === "confirmation" && row === item)
    if (result?.status === "cancelled") {
      setBusy(false)
      setError(result.message || t("workspace_actions.unavailable"))
    } else {
      if (result?.status === "completed") announce(t("workspace_actions.done", { action: item.label }))
      close()
    }
  }
  const items = row ? choices : rows
  function choose(index: number) {
    if (busy || loading) return
    if (row && choices[index]) return void execute(row, choices[index])
    const item = rows[index]
    if (row || !item || item.disabled) return
    if (item.flow === "direct") return void execute(item)
    setRow(item)
    setActive(0)
    setValue("")
  }
  const title = t("workspace_actions.title")
  return (
    <Modal
      open
      label={title}
      onClose={close}
      initialFocusRef={input}
      backdropClassName="fixed inset-0 z-[70] flex items-start justify-center bg-black/40 px-2 pt-[max(1rem,env(safe-area-inset-top))] backdrop-blur-sm sm:pt-[7vh]"
      className="flex max-h-[85dvh] w-full max-w-2xl flex-col overflow-hidden rounded-2xl bg-surface text-text-primary shadow-xl"
    >
      <div className="flex items-center gap-3 border-b border-border p-4">
        <span aria-hidden className="font-bold text-brand">
          &gt;
        </span>
        <div className="min-w-0 flex-1">
          <strong>{row?.label ?? title}</strong>
          <div className="truncate text-xs text-text-secondary">{target}</div>
        </div>
        <Button variant="secondary" size="sm" onClick={close}>
          {t("cancel")}
        </Button>
      </div>
      {error && (
        <p role="alert" className="p-3 text-danger">
          {error}
        </p>
      )}
      {row?.flow === "form" || row?.flow === "confirmation" ? (
        <form
          className="space-y-4 p-4"
          onSubmit={(event) => {
            event.preventDefault()
            void execute(row)
          }}
        >
          {row.flow === "form" ? (
            <Input ref={input} aria-label={row.label} required maxLength={200} value={value} onChange={(e) => setValue(e.target.value)} />
          ) : (
            <p>{consequence?.(row.key)}</p>
          )}
          <Button type="submit" variant={row.flow === "confirmation" ? "danger" : "primary"} disabled={busy || (row.flow === "form" && !value.trim())}>
            {row.label}
          </Button>
        </form>
      ) : (
        <>
          <div className="p-3">
            <Input
              ref={input}
              aria-label={t("workspace_actions.search")}
              placeholder={t("workspace_actions.search")}
              maxLength={256}
              value={row ? value : search}
              onChange={(e) => (row ? setValue : setSearch)(e.target.value)}
              onKeyDown={(event) => {
                if (event.nativeEvent.isComposing) return
                if (event.key === "Enter") {
                  event.preventDefault()
                  event.stopPropagation()
                  if (!event.repeat) choose(active)
                }
                if (event.key === "ArrowDown" || event.key === "ArrowUp") {
                  event.preventDefault()
                  setActive((i) => (i + (event.key === "ArrowDown" ? 1 : -1) + items.length) % (items.length || 1))
                }
              }}
            />
          </div>
          <div ref={list} className="min-h-0 overflow-y-auto px-3 pb-3">
            {readFailed ? (
              <div role="alert" className="space-y-3 p-4 text-center">
                <p>{t("workspace_actions.load_failed")}</p>
                <Button
                  variant="secondary"
                  size="sm"
                  onClick={() => {
                    input.current?.focus()
                    refresh((n) => n + 1)
                  }}
                >
                  {t("workspace_actions.retry")}
                </Button>
              </div>
            ) : loading || !items.length ? (
              <p role="status" className="p-4 text-center text-text-secondary">
                {t(loading ? "workspace_actions.loading" : "workspace_actions.empty")}
              </p>
            ) : (
              items.map((item, i) => (
                <button
                  key={item.id}
                  type="button"
                  disabled={busy || ("disabled" in item && !!item.disabled)}
                  className={`flex w-full items-center gap-3 rounded-lg p-2 text-left text-sm hover:bg-surface-raised disabled:text-text-secondary ${active === i ? "bg-brand/10" : ""}`}
                  onClick={() => choose(i)}
                >
                  {"icon" in item && <item.icon className="h-5 w-5 shrink-0 text-brand" />}
                  <span className="min-w-0 break-words">
                    {"group" in item && <span className="text-text-secondary">{item.group} · </span>}
                    <strong>{item.label}</strong>
                    {"disabled" in item && item.disabled && <span className="block text-xs">{item.disabled}</span>}
                  </span>
                </button>
              ))
            )}
          </div>
        </>
      )}
      {row && (
        <div className="border-t border-border p-3">
          <Button ref={backButton} variant="secondary" size="sm" disabled={busy} onClick={back}>
            {t("workspace_actions.back")}
          </Button>
        </div>
      )}
    </Modal>
  )
}
