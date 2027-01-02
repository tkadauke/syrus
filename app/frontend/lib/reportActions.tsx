import { useId, type KeyboardEvent, useLayoutEffect, useRef, useState } from "react"
import { Input } from "../components/Input"
import { reportHandledError } from "./handledErrorReporting"
import { Modal } from "../components/Modal"
import { useActionContext, useActionPublisher } from "../actions/ActionScope"
import { ActionContext } from "../actions/context"
import { ActionClient } from "../actions/client"
import { adapter, type Choice, type Command, type Context, type Provider, type Row } from "../actions/types"
import { useT } from "../hooks/useT"

export type ReportOption = { id: string; label: string; run: (signal: AbortSignal) => unknown }
export type ReportAction = {
  key: string
  inventory: number
  group: string
  label: string
  disabled?: string
  flow: "direct" | "picker" | "confirmation"
  options?: ReportOption[]
  run?: ReportOption["run"]
  confirmation?: string
}

function Mark({ className }: { className?: string }) {
  return (
    <span aria-hidden className={className}>
      ›
    </span>
  )
}

// Keep callbacks and report data inside the mounted owner. Only opaque identities
// travel through the shell, including when two reports share a route.
export function reportActions(plugin: string, key: string, source: Provider["source"] = "browser") {
  const type = plugin + "_" + key
  let sequence = 0
  const views = new Map<string, { id: string; account: number; items: ReportAction[] }>()
  function actions(context: Context) {
    if (context.focus?.type !== type || !context.plugins.includes(plugin)) return []
    const view = views.get(context.focus.revision)
    return view && view.id === context.focus.id && view.account === context.account ? view.items : []
  }
  const provider: Provider = {
    source,
    commands(context) {
      return actions(context).map((action): Command => ({
        key: action.key,
        inventory: [action.inventory],
        group: action.group,
        label: action.label,
        aliases: [],
        icon: Mark,
        target: action.options ? "explicit" : "focus",
        flow: action.flow,
        eligible: (next) => actions(next).some((item) => item.key === action.key) && (action.disabled || true),
        prepare: adapter(
          () => null,
          async ({ signal, targets }) => {
            const current = actions(context).find((item) => item.key === action.key)
            const run = current?.options ? current.options.find((option) => option.id === targets[0]?.id)?.run : current?.run
            if (!current || !run || current.disabled || signal.aborted) return { status: "cancelled" }
            const result = await run(signal)
            return result === false ? { status: "cancelled" } : { status: "completed", message: current.label }
          }
        )
      }))
    },
    async lookup(command, query, context) {
      const options = actions(context).find((item) => item.key === command)?.options ?? []
      return options
        .filter((o) => o.label.toLocaleLowerCase().includes(query.toLocaleLowerCase()))
        .slice(0, 40)
        .map(({ id, label }) => ({ type, id, label, revision: context.focus!.revision }))
    }
  }
  function Panel({ id, revision, items, title, error }: { id: string; revision: string; items: ReportAction[]; title: string; error: string }) {
    const store = useActionContext()
    if (!store?.snapshot().plugins.includes(plugin) || !items.length) return null
    return <Mounted key={revision} id={id} items={items} store={store} title={title} error={error} />
  }
  function Mounted({
    id,
    items,
    store,
    title,
    error
  }: {
    id: string
    items: ReportAction[]
    store: NonNullable<ReturnType<typeof useActionContext>>
    title: string
    error: string
  }) {
    const [revision] = useState(() => String(++sequence))
    useLayoutEffect(() => {
      views.set(revision, { id, account: store.snapshot().account, items })
      return () => {
        views.delete(revision)
      }
    }, [revision, items, id, store])
    useActionPublisher({ focus: { type, id, revision } })
    return <ReportMenu store={store} owner={plugin + "." + key + "."} focus={{ type, id, revision }} items={items} title={title} error={error} />
  }
  return { provider, Panel }
}

function ReportMenu({
  store,
  owner,
  focus,
  items,
  title,
  error
}: {
  store: NonNullable<ReturnType<typeof useActionContext>>
  owner: string
  focus: NonNullable<Context["focus"]>
  items: ReportAction[]
  title: string
  error: string
}) {
  const { t } = useT("common")
  const backButton = useRef<HTMLButtonElement>(null)
  const searchInput = useRef<HTMLInputElement>(null)
  const [completed, setCompleted] = useState("")
  const [visible, setVisible] = useState(false)
  const client = useRef<ActionClient | null>(null)
  const [query, setQuery] = useState("")
  const [rows, setRows] = useState<Row[]>([])
  const [selected, setSelected] = useState<Row>()
  const listId = useId()
  const [cursor, setCursor] = useState(0)
  const [choices, setChoices] = useState<Choice[]>([])
  const [failed, setFailed] = useState(false)
  const [busy, setBusy] = useState(false)
  useLayoutEffect(() => {
    if (visible && !busy) (searchInput.current ?? backButton.current)?.focus()
  }, [visible, busy, selected])
  function back() {
    setCursor(selected ? Math.max(0, commands.indexOf(selected)) : 0)
    setSelected(undefined)
    setChoices([])
  }
  function close() {
    client.current?.dispose()
    client.current = null
    setVisible(false)
  }
  useLayoutEffect(() => {
    const unsubscribe = store.subscribe(close)
    return () => {
      unsubscribe()
      client.current?.dispose()
      client.current = null
    }
  }, [store])
  async function open() {
    // A panel-local search must neither load unrelated plugins nor pick the
    // last mounted sibling as its target. The parent still invalidates it.
    const snapshot = store.snapshot()
    const plugin = owner.split(".")[0]
    if (!snapshot.plugins.includes(plugin)) return
    const { account, route, accessVersion } = snapshot
    const local = new ActionContext({ account, route, accessVersion, plugins: [plugin] })
    local.publish({ focus })
    const active = new ActionClient(local, {
      stale: close,
      result: (result) => {
        if (result.status === "completed") setCompleted(result.message ?? "")
      }
    })
    client.current = active
    setCompleted("")
    setCursor(0)
    setQuery("")
    setSelected(undefined)
    setFailed(false)
    setBusy(true)
    setVisible(true)
    const found = await active.search(items.every((item) => item.group === items[0].group) ? items[0].group : "", new AbortController().signal)
    if (client.current !== active) return
    setRows(found.filter((row) => row.id.startsWith(owner)))
    setBusy(false)
  }
  async function lookup(row: Row, query: string) {
    const active = client.current
    if (!active) return
    setCursor(0)
    setChoices([])
    const found = await active.lookup(row, query, new AbortController().signal)
    if (client.current === active && found.length) {
      const options = items.find((item) => item.key === row.key)?.options
      setChoices(found.filter((choice) => options?.some((option) => option.id === choice.id)))
    }
  }
  async function choose(row: Row, choice?: Choice) {
    if (row.target === "explicit" && !choice) {
      setSelected(row)
      await lookup(row, "")
      return
    }
    if (row.flow === "confirmation" && !selected) {
      setSelected(row)
      return
    }
    const active = client.current
    if (!active) return
    setBusy(true)
    // The client retires its search on execution, including failed requests.
    try {
      const result = await active.prepare(row, undefined, choice)?.execute(true)
      if (result?.status === "cancelled") setFailed(true)
    } catch (cause) {
      reportHandledError(cause, { surface: "actions", operation: row.key, stage: "execute", recoverability: "retryable" })
      setFailed(true)
    } finally {
      if (client.current === active) close()
      setBusy(false)
    }
  }
  const matches = rows.filter((row) =>
    query
      .toLocaleLowerCase()
      .trim()
      .split(/\s+/)
      .every((term) => (row.group + " " + row.label).toLocaleLowerCase().includes(term))
  )
  const commands = matches.filter((row) => !row.disabled)
  const enabled: (Row | Choice)[] = selected ? choices : commands
  const activeIndex = cursor < enabled.length ? cursor : 0
  const current = enabled[activeIndex]
  const activeId = current ? listId + "-" + activeIndex : undefined
  useLayoutEffect(() => {
    if (visible && activeId) document.getElementById(activeId)?.scrollIntoView?.({ block: "nearest" })
  }, [visible, activeId, selected])
  function navigateRows(event: KeyboardEvent<HTMLInputElement>) {
    if (event.nativeEvent.isComposing || !current) return
    if (event.key === "Enter") {
      event.preventDefault()
      if (selected) void choose(selected, choices[activeIndex])
      else void choose(commands[activeIndex])
    } else if (event.key === "ArrowUp" || event.key === "ArrowDown") {
      event.preventDefault()
      const delta = event.key === "ArrowDown" ? 1 : -1
      setCursor((activeIndex + delta + enabled.length) % enabled.length)
    }
  }
  const style = "block w-full break-words rounded-lg px-3 py-2 text-left text-sm focus-visible:ring-2 disabled:opacity-60"
  function rowProps(item: Row | Choice) {
    const index = enabled.indexOf(item)
    return {
      id: index >= 0 ? listId + "-" + index : undefined,
      className: style + (item === current ? " bg-brand/10 text-brand" : " text-text-primary hover:bg-surface-muted"),
      onMouseMove: () => {
        if (index >= 0) setCursor(index)
      }
    }
  }
  return (
    <>
      <button type="button" className="text-sm font-medium text-brand" onClick={open}>
        › {title}
      </button>
      <span role="status" className="ml-2 text-xs text-text-muted">
        {completed && "✓ " + completed}
      </span>
      {failed && (
        <p role="alert" className="text-sm text-danger">
          {error}
        </p>
      )}
      <Modal
        open={visible}
        label={title}
        onClose={close}
        backdropClassName="fixed inset-0 z-50 flex justify-center items-start pt-[8vh] bg-black/40 backdrop-blur-sm"
        className="flex max-h-[80vh] w-[min(42rem,94vw)] flex-col overflow-hidden rounded-xl bg-surface p-3 text-text-primary shadow-xl"
      >
        <div
          className="flex min-h-0 flex-col"
          onKeyDown={(event) => {
            if (event.key !== "Escape" || !selected || busy || event.nativeEvent.isComposing) return
            event.preventDefault()
            event.stopPropagation()
            back()
          }}
        >
          <header className="mb-2 flex shrink-0 items-center justify-between border-b border-border p-2">
            {selected && (
              <button ref={backButton} type="button" className="shrink-0 text-sm text-brand" onClick={back}>
                ← {title}
              </button>
            )}
            <strong className="min-w-0 break-words px-2">{selected?.label ?? title}</strong>
            <button type="button" onClick={close}>
              {t("cancel")}
            </button>
          </header>
          {busy ? (
            t("loading")
          ) : selected?.flow === "confirmation" ? (
            <>
              <p className="min-h-0 overflow-y-auto p-3">{items.find((i) => i.key === selected.key)?.confirmation}</p>
              <button type="button" className={style} onClick={() => choose(selected)}>
                {t("confirm")}
              </button>
            </>
          ) : selected ? (
            <>
              <Input
                ref={searchInput}
                key={selected.key}
                placeholder={t("search.heading")}
                type="search"
                className="w-full shrink-0 rounded border border-border bg-surface p-2"
                aria-label={selected.label}
                onChange={(e) => lookup(selected, e.target.value)}
                aria-controls={listId}
                aria-activedescendant={activeId}
                onKeyDown={navigateRows}
              />
              {!choices.length && <p className="p-3">{t("search.no_results")}</p>}
              <div id={listId} className="min-h-0 overflow-y-auto overscroll-contain">
                {choices.map((choice) => (
                  <button type="button" {...rowProps(choice)} key={choice.id} onClick={() => choose(selected, choice)}>
                    {items.find((item) => item.key === selected.key)?.options?.find((option) => option.id === choice.id)?.label ?? choice.label}
                  </button>
                ))}
              </div>
            </>
          ) : (
            <>
              <Input
                ref={searchInput}
                key="commands"
                className="shrink-0"
                placeholder={t("search.heading")}
                type="search"
                aria-label={t("search.heading")}
                value={query}
                onChange={(e) => {
                  setCursor(0)
                  setQuery(e.target.value)
                }}
                aria-controls={listId}
                aria-activedescendant={activeId}
                onKeyDown={navigateRows}
              />
              {!matches.length && <p className="p-3">{t("search.no_results")}</p>}
              <div id={listId} className="min-h-0 overflow-y-auto overscroll-contain">
                {matches.map((row) => (
                  <button type="button" {...rowProps(row)} key={row.id} disabled={!!row.disabled} onClick={() => choose(row)}>
                    <span className="float-right ml-2" aria-hidden="true">
                      {row.target === "explicit" || row.flow === "confirmation" ? "›" : "↵"}
                    </span>
                    <span>{row.group} · </span>
                    <strong className="font-semibold">{row.label}</strong>
                    {row.disabled && <small className="block">{row.disabled}</small>}
                  </button>
                ))}
              </div>
            </>
          )}
        </div>
      </Modal>
    </>
  )
}
