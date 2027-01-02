import { Fragment, useEffect, useId, useLayoutEffect, useRef, useState } from "react"
import { useQueryClient } from "@tanstack/react-query"
import { ApiError } from "../../api/client"
import { reportHandledError } from "../../lib/handledErrorReporting"
import { ActionClient, targetsFor } from "../../actions/client"
import type { ActionContext } from "../../actions/context"
import type { Choice, Row } from "../../actions/types"
import { useT } from "../../hooks/useT"
import { Modal } from "../Modal"
import { Button } from "../Button"
import { ActionDetails, identity, type Values } from "./ActionDetails"
import { actionRows, contextual, tabs, type Item, type Tab } from "./actionRows"
import { useKeyboardHeight } from "./GoToDialog"
import { GoToIcon, TONE_CLASSES } from "./icons"
import { styles } from "./styles"

type Props = {
  store: ActionContext
  initialQuery: string
  recent: string[]
  onRecent: (id: string) => void
  onNotice: (message: string) => void
  onClose: () => void
  onGoTo: () => void
}
type Preparation = NonNullable<ReturnType<ActionClient["prepare"]>>
type Step = { row: Row; choice?: Choice; review?: Preparation }

export function ActionsDialog({ store, initialQuery, recent, onRecent, onNotice, onClose, onGoTo }: Props) {
  const { t } = useT("nav")
  const text = (key: string) => t("palette." + key)
  const cache = useQueryClient()
  const [query, setQuery] = useState(initialQuery)
  const [tab, setTab] = useState<Tab>("all")
  const [rows, setRows] = useState<Row[]>([])
  const [active, setActive] = useState<string>()
  const [picker, setPicker] = useState<Row>()
  const [filter, setFilter] = useState("")
  const [choices, setChoices] = useState<Choice[]>([])
  const [highlight, setHighlight] = useState<string>()
  const [step, setStep] = useState<Step>()
  const [values, setValues] = useState<Values>({})
  const [loading, setLoading] = useState(true)
  const [partial, setPartial] = useState(false)
  const [error, setError] = useState("")
  const [busy, setBusy] = useState(false)
  const [version, setVersion] = useState(0)
  const client = useRef<ActionClient | null>(null)
  const running = useRef(false)
  const previousStore = useRef(store)
  const panel = useRef<HTMLDivElement>(null)
  const input = useRef<HTMLInputElement>(null)
  const listId = useId()
  const height = useKeyboardHeight(true)

  function resetSteps() {
    setStep(undefined)
    setValues({})
    setPicker(undefined)
    setFilter("")
    setHighlight(undefined)
    setChoices([])
  }

  useLayoutEffect(() => {
    if (previousStore.current !== store) {
      resetSteps()
      setError(t("palette.stale"))
      previousStore.current = store
    }
    const session = new ActionClient(store, {
      invalidate: (keys) => keys.forEach((key) => void cache.invalidateQueries({ queryKey: [key] })),
      failure: () => setPartial(true),
      stale: () => {
        resetSteps()
        setRows([])
        setVersion((v) => v + 1)
        setError(t("palette.stale"))
      }
    })
    client.current = session
    return () => {
      session.dispose()
      client.current = null
    }
  }, [cache, store, t])

  useLayoutEffect(() => {
    const cancel = new AbortController()
    setRows([])
    setLoading(true)
    setPartial(false)
    void client
      .current!.search(
        query,
        cancel.signal,
        (row) =>
          ({
            all: true,
            context: contextual(row),
            global: row.target === "global",
            recent: recent.includes(row.id) && !row.disabled && row.target !== "explicit"
          })[tab]
      )
      .then((result) => {
        if (!cancel.signal.aborted) {
          setRows(result)
          setLoading(false)
        }
      })
    return () => cancel.abort()
  }, [query, tab, store, version, recent, t])

  useLayoutEffect(() => {
    if (!picker) return
    const cancel = new AbortController()
    setChoices([])
    setLoading(true)
    setPartial(false)
    void client.current!.lookup(picker, filter, cancel.signal).then((result) => {
      if (!cancel.signal.aborted) {
        setChoices(result)
        setLoading(false)
      }
    })
    return () => cancel.abort()
  }, [filter, picker, version])

  const context = store.snapshot()
  const items: Item[] = picker
    ? choices.map((choice) => ({
        row: picker,
        choice,
        id: JSON.stringify([choice.type, choice.id]),
        section: "options",
        target: identity(choice)
      }))
    : actionRows(rows, context, recent, query, text)
  const selected = picker ? highlight : active
  const index = Math.max(
    0,
    items.findIndex((item) => item.id === selected)
  )
  const activeId = items.length ? listId + "-" + index : undefined
  const sub = Boolean(step || picker)
  const value = picker ? filter : query
  const label = picker ? picker.label + " · " + text("target") : text("placeholder")
  const badge = context.selection.length
    ? t("palette.selected", { count: context.selection.length })
    : [context.current, context.focus].flatMap((target) => (target ? [identity(target)] : [])).join(" · ")
  useEffect(() => {
    if (!step) input.current?.focus()
    else panel.current?.querySelector<HTMLElement>("form input, form select, form button")?.focus()
  }, [step, picker])
  useEffect(() => {
    if (!activeId || step) return
    if (index === 0) document.getElementById(listId)!.scrollTop = 0
    else document.getElementById(activeId)?.scrollIntoView?.({ block: "nearest" })
  }, [activeId, index, listId, step])

  function back() {
    if (running.current) return
    setError("")
    if (step?.review && step.row.flow === "form-confirmation") setStep({ ...step, review: undefined })
    else if (step) {
      setStep(undefined)
      setValues({})
    } else if (picker) {
      resetSteps()
      setLoading(false)
    } else onClose()
  }

  async function execute(row: Row, preparation: Preparation, confirmed = false) {
    if (running.current) return
    running.current = true
    setBusy(true)
    const session = client.current
    try {
      const result = await preparation.execute(confirmed)
      if (session !== client.current) return
      if (!result) {
        session?.invalidate()
        return
      }
      setError("")
      if (result.status === "cancelled") return
      onRecent(row.id)
      if (result.message || result.status === "completed") onNotice(result.message ?? text("success"))
      if (!row.id.startsWith("core.palette.")) onClose()
    } catch (error) {
      if (session !== client.current) return
      if (!(error instanceof ApiError)) reportHandledError(error, { surface: "actions", operation: "execute", stage: "owner", recoverability: "retryable" })
      setError(text(error instanceof ApiError && error.status === 409 ? "stale" : "failed"))
    } finally {
      running.current = false
      setBusy(false)
    }
  }

  function prepare(row: Row, choice?: Choice, data?: unknown) {
    try {
      const prepared = client.current?.prepare(row, data, choice)
      if (!prepared) {
        client.current?.invalidate()
        return
      }
      setError("")
      if (prepared.confirmation) setStep({ row, choice, review: prepared })
      else void execute(row, prepared)
    } catch {
      // handled-error-expected: the owner parser rejects invalid input before review.
      setError(text("invalid"))
    }
  }

  function select(item?: Item) {
    if (!item || running.current || loading) return
    const { row, choice } = item
    if (row.disabled) {
      setError(row.disabled)
      return
    }
    setError("")
    if (picker) setHighlight(item.id)
    else setActive(item.id)
    if (row.target === "explicit" && !choice) setPicker(row)
    else if (row.flow === "form" || row.flow === "form-confirmation" || (row.flow === "picker" && (!choice || row.fields))) setStep({ row, choice })
    else prepare(row, choice)
  }

  function changeTab(next: Tab) {
    setTab(next)
    setActive(undefined)
    setError("")
    input.current?.focus()
  }

  return (
    <Modal
      open
      label={text("title")}
      onClose={back}
      initialFocusRef={input}
      backdropClassName={styles.backdrop + " sm:!pt-[clamp(12px,7vh,80px)] max-[760px]:!pt-[9px]"}
      className={styles.panel}
    >
      <div
        ref={panel}
        className="flex h-[min(77dvh,660px)] min-h-0 flex-col max-[760px]:h-[calc(100dvh-24px)]"
        style={{ maxHeight: height ? height - 24 : "calc(100dvh - 24px)" }}
        onKeyDown={(event) => {
          if (event.key === "Tab") return
          if (
            step &&
            event.key === "Backspace" &&
            event.target instanceof HTMLInputElement &&
            !event.target.value &&
            !event.nativeEvent.isComposing &&
            !event.repeat &&
            !event.altKey &&
            !event.ctrlKey &&
            !event.metaKey
          ) {
            event.preventDefault()
            back()
          }
          if (event.key === "F6" && !step) {
            event.preventDefault()
            if (event.target === input.current) panel.current?.querySelector<HTMLButtonElement>(picker ? "button" : "button[aria-pressed=true]")?.focus()
            else input.current?.focus()
          }
          if (
            event.key === "Escape" &&
            event.keyCode !== 229 &&
            !event.nativeEvent.isComposing &&
            !event.repeat &&
            !event.altKey &&
            !event.ctrlKey &&
            !event.metaKey
          )
            return
          event.stopPropagation()
          if (
            event.key === "Enter" &&
            (event.nativeEvent.isComposing || event.keyCode === 229 || event.repeat || busy || event.ctrlKey || event.altKey || event.metaKey)
          )
            event.preventDefault()
        }}
      >
        <div className="flex h-[57px] shrink-0 items-center gap-3 px-[22px] pt-2 max-[620px]:pr-2 max-[620px]:pt-0">
          {sub && (
            <button type="button" className={styles.closeButton + " min-w-8 max-[620px]:min-w-11"} aria-label={text("back")} onClick={back}>
              ←
            </button>
          )}
          <span aria-hidden className="font-mono text-[23px] font-bold leading-none text-brand">
            &gt;
          </span>
          {step ? (
            <span className="min-w-0 flex-1 truncate text-lg text-text-muted">{step.row.label}</span>
          ) : (
            // eslint-disable-next-line design-system/no-raw-form-elements -- borderless command combobox shared with Go to
            <input
              ref={input}
              role="combobox"
              aria-expanded
              aria-autocomplete="list"
              aria-controls={listId}
              aria-activedescendant={activeId}
              className={styles.input}
              aria-label={label}
              placeholder={label}
              autoCapitalize="off"
              autoComplete="off"
              spellCheck={false}
              maxLength={256}
              value={value}
              readOnly={busy}
              onChange={(event) => {
                setError("")
                if (picker) setFilter(event.target.value)
                else setQuery(event.target.value)
              }}
              onKeyDown={(event) => {
                if (event.nativeEvent.isComposing || event.keyCode === 229 || event.ctrlKey || event.metaKey || event.altKey || busy) return
                if (event.key === "Tab" && !picker) {
                  event.preventDefault()
                  event.stopPropagation()
                  changeTab(tabs[(tabs.indexOf(tab) + (event.shiftKey ? -1 : 1) + tabs.length) % tabs.length])
                } else if (event.key === "Enter") {
                  event.preventDefault()
                  if (!event.repeat) select(items[index])
                } else if (event.key === "Backspace" && !value && !event.repeat) {
                  event.preventDefault()
                  if (picker) back()
                  else onGoTo()
                } else if (["ArrowDown", "ArrowUp"].includes(event.key) && items.length) {
                  event.preventDefault()
                  const next = items[(index + (event.key === "ArrowDown" ? 1 : -1) + items.length) % items.length]
                  if (picker) setHighlight(next.id)
                  else setActive(next.id)
                }
              }}
            />
          )}
          <button
            type="button"
            className={styles.closeButton + " min-w-8 max-[620px]:min-w-11"}
            aria-label={t("go_to.close")}
            disabled={busy}
            onClick={onClose}
          >
            <kbd className={styles.escKey}>Esc</kbd>
            <span className="hidden max-[620px]:inline">✕</span>
          </button>
        </div>
        {!sub && (
          <div className={styles.actionTabs}>
            {tabs.map((key) => (
              <button
                key={key}
                type="button"
                disabled={busy}
                aria-pressed={key === tab}
                onClick={() => changeTab(key)}
                className={styles.tabBase + " !h-11 !py-0 !font-semibold " + (key === tab ? styles.tabOn : styles.tabOff)}
              >
                {text(key)}
              </button>
            ))}
            {badge && (
              <span className="ml-auto truncate text-xs text-text-muted max-[760px]:hidden" title={badge}>
                <span className="text-brand">● </span>
                {badge}
              </span>
            )}
          </div>
        )}
        {error && (
          <div role="alert" className="px-5 py-2 text-sm text-danger">
            {error}
          </div>
        )}
        {step ? (
          <ActionDetails
            row={step.row}
            choice={step.choice?.label}
            targets={step.review?.targets ?? targetsFor(step.row, context, step.choice)}
            values={values}
            change={setValues}
            review={!!step.review}
            busy={busy}
            cancel={() => {
              resetSteps()
              setError("")
            }}
            submit={(data) => (step.review ? void execute(step.row, step.review, true) : prepare(step.row, step.choice, data))}
          />
        ) : (
          <div id={listId} role="listbox" aria-label={label} aria-busy={loading || busy} className={styles.list + " !min-h-0"}>
            {items.map((item, at) => {
              const { row, choice, target, section } = item
              const current = at === index
              const detail = row.disabled || (!choice && (row.description || (row.target === "explicit" && text("find"))))
              const next = !choice && (row.flow !== "direct" || row.target === "explicit")
              return (
                <Fragment key={item.id}>
                  {section !== items[at - 1]?.section && (
                    <div className={styles.heading + " !mb-1 " + (at ? "!mt-2 border-t border-border pt-3" : "")}>{text(section)}</div>
                  )}
                  <div
                    role="option"
                    id={listId + "-" + at}
                    aria-disabled={!!row.disabled}
                    aria-selected={current}
                    className={
                      styles.rowBase +
                      " !min-h-[50px] !py-1.5 max-[620px]:!min-h-[57px] max-[620px]:!py-[9px] " +
                      (current ? styles.rowActive : styles.rowIdle) +
                      (row.disabled ? " opacity-60" : "")
                    }
                    onMouseDown={(event) => event.preventDefault()}
                    onMouseMove={() => (picker ? setHighlight(item.id) : setActive(item.id))}
                    onClick={() => select(item)}
                  >
                    <span aria-hidden className={styles.iconTile + " " + (current ? styles.iconTileActive : TONE_CLASSES.neutral)}>
                      <row.icon className="size-[18px]" />
                    </span>
                    <div className="min-w-0 flex-1 text-sm leading-[1.3] [overflow-wrap:anywhere]">
                      {!choice && <span>{row.group}: </span>}
                      <b className="font-semibold">{choice?.label ?? row.label}</b>
                      {detail && <small className="mt-[3px] block text-xs text-text-muted">{detail}</small>}
                    </div>
                    <span className={styles.slug + " max-w-[30%] !whitespace-normal [overflow-wrap:anywhere]"}>{target}</span>
                    <GoToIcon name={next ? "next" : "enter"} className="size-4 shrink-0 text-text-muted" />
                  </div>
                </Fragment>
              )
            })}
            {!loading && !items.length && (
              <div className="px-3 py-16 text-center text-sm text-text-muted">
                <b className="mb-1 block text-text">{text("empty")}</b>
                {text("hint")}
                <div className="mt-4">
                  <Button
                    variant="secondary"
                    onClick={() => {
                      resetSteps()
                      setQuery("")
                      changeTab("all")
                      setVersion((v) => v + 1)
                    }}
                  >
                    {text("reset")}
                  </Button>
                </div>
              </div>
            )}
          </div>
        )}
        <div role="status" className={partial || loading || busy ? styles.status : "sr-only"}>
          {busy
            ? text("running")
            : loading
              ? t("go_to.searching")
              : partial
                ? t("go_to.partial_note")
                : step
                  ? step.row.label
                  : t("palette.count", { count: items.length })}
        </div>
        <div className={styles.footer + " !gap-[15px] min-[621px]:!py-3.5"}>
          {!step && (
            <>
              <span className="max-[620px]:hidden">
                <kbd className={styles.footerKey}>↑</kbd> <kbd className={styles.footerKey}>↓</kbd> {t("go_to.footer_move")}
              </span>
              <span className="max-[620px]:hidden">
                <kbd className={styles.footerKey}>↵</kbd> {text("select")}
              </span>
            </>
          )}
          <span className="max-[620px]:hidden">
            <kbd className={styles.footerKey}>Esc</kbd> {sub ? text("back") : t("go_to.close")}
          </span>
          <button type="button" disabled={busy} onClick={sub ? back : onGoTo} className={styles.optOut + " !text-brand max-[620px]:min-h-11"}>
            ← {sub ? text("back") : t("go_to.trigger")}
          </button>
        </div>
      </div>
    </Modal>
  )
}
