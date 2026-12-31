import {
  useCallback,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type KeyboardEvent as ReactKeyboardEvent,
  type MouseEvent as ReactMouseEvent
} from "react"
import { useTranslation } from "react-i18next"
import { Modal } from "../Modal"
import { withRoutePrefix } from "../../lib/routing"
import { keyboardVisualViewport } from "../../lib/visualViewport"
import { tabs as manifestTabs } from "../../navigation/catalog"
import type { NavigationClient } from "../../navigation/client"
import { defaultRank, highlightParts } from "../../navigation/ranking"
import { standardCategories, type Category, type Manifest, type Tab, type Target } from "../../navigation/types"
import { styles } from "./styles"
import { GoToIcon, TONE_CLASSES, targetIcon } from "./icons"
import { useGoToExtensions, type GoToActivation } from "./extensions"
import { setGoToShortcutEnabled, useGoToShortcutEnabled } from "./shortcut"

type Group = { id: string; label: string; rows: Target[] }

const REMOTE_LIMIT = 20
const SEARCH_DEBOUNCE_MS = 150

function categoryTabs(manifest: Manifest | null | undefined): Tab[] {
  if (manifest) return manifestTabs(manifest)
  return standardCategories.map((id, order) => ({ id, order, labelKey: `nav:go_to.${id}` }))
}

function crumb(target: Target) {
  return (target.breadcrumbs ?? []).join(" › ") || target.repository || ""
}

function dedupe(targets: readonly Target[], seen: Set<string>) {
  return targets.filter((target) => {
    const key = target.id || target.url
    if (seen.has(key)) return false
    seen.add(key)
    return true
  })
}

function inCategory(target: Target, category: Category) {
  return category === "all" || target.category === category || target.category === "all"
}

function Marked({ text, query }: { text: string; query: string }) {
  return (
    <>
      {highlightParts(text, query).map((part, index) =>
        part.match ? (
          <mark className={styles.mark} key={index}>
            {part.text}
          </mark>
        ) : (
          <span key={index}>{part.text}</span>
        )
      )}
    </>
  )
}

function useKeyboardHeight(open: boolean) {
  const [height, setHeight] = useState<number | null>(null)
  useEffect(() => {
    if (!open || !window.visualViewport) return
    const viewport = window.visualViewport
    const update = () => setHeight(keyboardVisualViewport() ? Math.round(viewport.height) : null)
    update()
    viewport.addEventListener("resize", update)
    return () => viewport.removeEventListener("resize", update)
  }, [open])
  return height
}

export type GoToDialogProps = {
  open: boolean
  onClose: () => void
  prefix: string
  /** Authorized local destinations (e.g. from the shared sidebar adapter). */
  targets: readonly Target[]
  manifest?: Manifest | null
  client?: NavigationClient | null
  navigate: (to: string) => void
}

export function GoToDialog(props: GoToDialogProps) {
  const { t } = useTranslation("nav")
  const keyboardHeight = useKeyboardHeight(props.open)
  const maxHeight = keyboardHeight ? `${keyboardHeight - 24}px` : undefined
  return (
    <Modal open={props.open} backdropClassName={styles.backdrop} className={styles.panel} label={t("nav:go_to.dialog_label")} onClose={props.onClose}>
      <GoToPanel {...props} maxHeight={maxHeight} />
    </Modal>
  )
}

function GoToPanel({ onClose, prefix, targets, manifest, client, navigate, maxHeight }: GoToDialogProps & { maxHeight?: string }) {
  const { t } = useTranslation("nav")
  const extensions = useGoToExtensions()
  const shortcutEnabled = useGoToShortcutEnabled()
  const listId = useId()
  const inputRef = useRef<HTMLInputElement>(null)
  const listRef = useRef<HTMLDivElement>(null)
  const tabRefs = useRef<Array<HTMLButtonElement | null>>([])
  const [query, setQuery] = useState("")
  const [category, setCategory] = useState<Category>("all")
  const [selected, setSelected] = useState(0)
  // Remote rows are only ever shown for the exact query, category and manifest
  // scope that produced them, so a stale destination is never selectable.
  const [remoteResult, setRemoteResult] = useState<{ key: string; rows: Target[] }>({ key: "", rows: [] })
  const [pending, setPending] = useState(false)
  const scope = manifest?.scope ?? ""

  const allTabs = useMemo(() => categoryTabs(manifest), [manifest])
  const tabLabel = useCallback((tab: Tab) => t(tab.labelKey, { defaultValue: tab.labelKey, ns: "nav" }), [t])
  const trimmed = query.trim()
  const searchKey = JSON.stringify([trimmed, category, scope])
  const remote = useMemo(() => (remoteResult.key === searchKey ? remoteResult.rows : []), [remoteResult, searchKey])

  // Remote providers (Epics, Jobs, Chats, plugin tabs). Local matching never waits on them.
  useEffect(() => {
    if (!client) return
    const controller = new AbortController()
    const key = searchKey
    setPending(true)
    const timer = window.setTimeout(
      async () => {
        const rows = await client.search(trimmed, { category, limit: REMOTE_LIMIT, signal: controller.signal })
        if (controller.signal.aborted) return
        setRemoteResult({ key, rows })
        setPending(false)
      },
      trimmed ? SEARCH_DEBOUNCE_MS : 0
    )
    return () => {
      controller.abort()
      window.clearTimeout(timer)
    }
  }, [client, trimmed, category, searchKey])

  const groups = useMemo<Group[]>(() => {
    const rank = extensions.rank ?? defaultRank
    const context = { category, limit: REMOTE_LIMIT, signal: new AbortController().signal }
    const local = targets.filter((target) => inCategory(target, category))
    const seen = new Set<string>()
    const remoteRows = remote.filter((target) => inCategory(target, category))
    if (trimmed) {
      const pool = [...(extensions.favorites ?? []), ...(extensions.recents ?? []), ...local].filter((target) => inCategory(target, category))
      const ranked = dedupe(rank(dedupe(pool, new Set()), trimmed, context), seen)
      const rows = [...ranked, ...dedupe(remoteRows, seen)]
      return rows.length ? [{ id: "results", label: t("nav:go_to.results"), rows }] : []
    }
    const favorites = dedupe(
      (extensions.favorites ?? []).filter((target) => inCategory(target, category)),
      seen
    )
    const recents = dedupe(
      (extensions.recents ?? []).filter((target) => inCategory(target, category)),
      seen
    )
    const rest = dedupe([...local, ...remoteRows], seen)
    const tab = allTabs.find((entry) => entry.id === category)
    const restLabel = category === "all" ? t("nav:go_to.navigation") : tab ? tabLabel(tab) : t("nav:go_to.results")
    return [
      { id: "favorites", label: t("nav:go_to.favorites"), rows: favorites },
      { id: "recent", label: t("nav:go_to.recent"), rows: recents },
      { id: "rest", label: restLabel, rows: category === "all" ? rest.filter((target) => target.category === "navigation") : rest }
    ].filter((group) => group.rows.length > 0)
  }, [allTabs, category, extensions, remote, t, tabLabel, targets, trimmed])

  const rows = useMemo(() => groups.flatMap((group) => group.rows), [groups])
  const activeIndex = Math.min(selected, Math.max(rows.length - 1, 0))
  const activeId = rows.length ? `${listId}-row-${activeIndex}` : undefined

  useLayoutEffect(() => {
    if (!activeId) return
    const element = document.getElementById(activeId)
    if (activeIndex === 0 && listRef.current) listRef.current.scrollTop = 0
    else element?.scrollIntoView?.({ block: "nearest" })
  }, [activeId, activeIndex])

  const activate = useCallback(
    (target: Target | undefined, mode: GoToActivation) => {
      if (!target) return
      const href = withRoutePrefix(target.deepLink ?? target.url, prefix)
      onClose()
      if (extensions.onActivate?.(target, mode) === false) return
      if (mode === "new_tab") {
        window.open(href, "_blank", "noopener,noreferrer")
        return
      }
      navigate(href)
      extensions.onVisit?.({ id: target.id, owner: target.owner, parentId: target.parentId }, true)
    },
    [extensions, navigate, onClose, prefix]
  )

  const switchTab = useCallback(
    (index: number, focus: "input" | "tab" = "input") => {
      const next = allTabs[(index + allTabs.length) % allTabs.length]
      if (!next) return
      setCategory(next.id)
      setSelected(0)
      window.requestAnimationFrame(() => (focus === "tab" ? tabRefs.current[allTabs.indexOf(next)] : inputRef.current)?.focus())
    },
    [allTabs]
  )
  const tabIndex = Math.max(
    allTabs.findIndex((tab) => tab.id === category),
    0
  )

  // F6 / Shift+F6: an alternative focus path that reaches row tools and tabs
  // without relying on Tab, which belongs to tab switching while typing.
  const cycleFocus = (backwards: boolean) => {
    const tools = Array.from(listRef.current?.querySelectorAll<HTMLElement>("[role='option'][aria-selected='true'] [data-goto-tool]") ?? [])
    const stops: HTMLElement[] = [inputRef.current, ...tools, tabRefs.current[tabIndex]].filter((el): el is HTMLElement => Boolean(el))
    const at = stops.indexOf(document.activeElement as HTMLElement)
    stops[(at + (backwards ? -1 : 1) + stops.length) % stops.length]?.focus()
  }

  function onInputKeyDown(event: ReactKeyboardEvent<HTMLInputElement>) {
    if (event.nativeEvent.isComposing) return
    const { key } = event
    if (key === "Tab" && !event.ctrlKey && !event.altKey && !event.metaKey) {
      event.preventDefault()
      event.stopPropagation()
      switchTab(tabIndex + (event.shiftKey ? -1 : 1))
    } else if (key === "ArrowDown" || key === "ArrowUp") {
      event.preventDefault()
      if (rows.length) setSelected(Math.max(0, Math.min(rows.length - 1, activeIndex + (key === "ArrowDown" ? 1 : -1))))
    } else if (key === "Enter") {
      event.preventDefault()
      activate(rows[activeIndex], event.ctrlKey || event.metaKey ? "new_tab" : "same_tab")
    }
  }

  function onPanelKeyDown(event: ReactKeyboardEvent<HTMLDivElement>) {
    // The sidebar Search shortcuts live on window; keep them from reaching the
    // background field while this dialog owns the keyboard.
    if (event.key === "/" || ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "k")) event.stopPropagation()
    if (event.key === "F6") {
      event.preventDefault()
      cycleFocus(event.shiftKey)
    }
  }

  function onRowClick(event: ReactMouseEvent, target: Target) {
    activate(target, event.ctrlKey || event.metaKey ? "new_tab" : "same_tab")
  }

  const count = rows.length
  const announcement = pending && !count ? t("nav:go_to.searching") : t("nav:go_to.result_count", { count })
  let rowIndex = -1

  return (
    <div className="flex min-h-0 flex-1 flex-col" onKeyDown={onPanelKeyDown} style={{ maxHeight: maxHeight ?? "min(82dvh,690px)" }} data-testid="goto-dialog">
      <div className={styles.bar}>
        <GoToIcon className="h-[22px] w-[22px] shrink-0 text-brand" name="search" />
        {/* eslint-disable-next-line design-system/no-raw-form-elements -- the combobox is a borderless field inside the dialog bar, unlike the boxed <Input> primitive */}
        <input
          aria-activedescendant={activeId}
          aria-autocomplete="list"
          aria-controls={listId}
          aria-expanded="true"
          aria-label={t("nav:go_to.input_label")}
          aria-haspopup="listbox"
          autoComplete="off"
          autoCapitalize="off"
          autoCorrect="off"
          className={styles.input}
          enterKeyHint="go"
          onChange={(event) => {
            setQuery(event.target.value)
            setSelected(0)
          }}
          onKeyDown={onInputKeyDown}
          placeholder={t("nav:go_to.placeholder")}
          ref={inputRef}
          role="combobox"
          spellCheck={false}
          type="text"
          value={query}
        />
        <button aria-label={t("nav:go_to.close")} className={styles.closeButton} onClick={onClose} type="button">
          <kbd className={styles.escKey}>{"Esc"}</kbd>
          <span className="hidden max-[620px]:inline">{t("nav:go_to.close_label")}</span>
        </button>
      </div>

      <div aria-label={t("nav:go_to.tabs_label")} className={styles.tabs} role="group">
        {allTabs.map((tab, index) => (
          <button
            aria-pressed={tab.id === category}
            className={`${styles.tabBase} ${tab.id === category ? styles.tabOn : styles.tabOff}`}
            key={tab.id}
            onClick={() => switchTab(index)}
            onKeyDown={(event) => {
              if (event.key === "ArrowRight" || event.key === "ArrowLeft") {
                event.preventDefault()
                switchTab(index + (event.key === "ArrowRight" ? 1 : -1), "tab")
              }
            }}
            ref={(element) => {
              tabRefs.current[index] = element
            }}
            type="button"
          >
            {tabLabel(tab)}
          </button>
        ))}
      </div>

      <div aria-label={t("nav:go_to.list_label")} className={styles.list} id={listId} ref={listRef} role="listbox">
        {groups.map((group) => (
          <div aria-labelledby={`${listId}-${group.id}`} key={group.id} role="group">
            <div className={styles.heading} id={`${listId}-${group.id}`} role="presentation">
              {group.label}
            </div>
            {group.rows.map((target) => {
              rowIndex += 1
              const index = rowIndex
              const active = index === activeIndex
              const { name, tone } = targetIcon(target)
              const tools = extensions.rowTools?.(target) ?? []
              const custom = extensions.renderResult?.(target, { active, query: trimmed })
              const where = crumb(target)
              const detail = trimmed && target.slug && target.excerpt ? target.excerpt : (target.subtitle ?? target.description)
              return (
                <div
                  aria-selected={active}
                  className={`${styles.rowBase} ${active ? styles.rowActive : styles.rowIdle}`}
                  id={`${listId}-row-${index}`}
                  key={`${target.id}:${index}`}
                  onClick={(event) => onRowClick(event, target)}
                  onMouseDown={(event) => event.preventDefault()}
                  role="option"
                >
                  <span className={`${styles.iconTile} ${active ? styles.iconTileActive : TONE_CLASSES[tone]}`}>
                    <GoToIcon name={name} />
                  </span>
                  {custom ? (
                    <div className="min-w-0 flex-1">{custom}</div>
                  ) : (
                    <>
                      <div className="min-w-0 flex-1">
                        <b className="block truncate text-sm font-medium">
                          <Marked query={trimmed} text={target.title} />
                        </b>
                        {detail || (!target.slug && where) ? (
                          <small className={`${styles.detail} ${target.slug || detail ? "" : "hidden max-[620px]:block"}`}>
                            {detail ? <Marked query={trimmed} text={detail} /> : where}
                          </small>
                        ) : null}
                      </div>
                      {target.slug ? (
                        <span className={styles.slug}>
                          <Marked query={trimmed} text={target.slug} />
                        </span>
                      ) : where ? (
                        <span className={styles.crumb}>{where}</span>
                      ) : null}
                    </>
                  )}
                  {tools.map((tool) => (
                    <button
                      aria-label={tool.label}
                      aria-pressed={tool.pressed}
                      className={styles.tool}
                      data-goto-tool
                      key={tool.id}
                      onClick={(event) => {
                        event.stopPropagation()
                        tool.onSelect(target)
                        inputRef.current?.focus()
                      }}
                      tabIndex={-1}
                      type="button"
                    >
                      {tool.icon}
                    </button>
                  ))}
                </div>
              )
            })}
          </div>
        ))}
        {!rows.length && !pending ? (
          <div className="px-3 py-[65px] text-center text-text-muted">
            <b className="mb-[7px] block text-text">{t("nav:go_to.empty_title")}</b>
            {t("nav:go_to.empty_body")}
          </div>
        ) : null}
      </div>

      <div aria-live="polite" className="sr-only" role="status">
        {announcement}
      </div>

      <div className={styles.footer}>
        <FooterKeys keys={["↑", "↓"]} label={t("nav:go_to.footer_move")} />
        <FooterKeys keys={["↵"]} label={t("nav:go_to.footer_open")} />
        <FooterKeys keys={["Tab"]} label={t("nav:go_to.footer_switch_tab")} />
        <FooterKeys keys={["Esc"]} label={t("nav:go_to.footer_close")} />
        <button className={styles.optOut} onClick={() => setGoToShortcutEnabled(!shortcutEnabled)} type="button">
          {shortcutEnabled ? t("nav:go_to.shortcut_off") : t("nav:go_to.shortcut_on")}
        </button>
      </div>
    </div>
  )
}

function FooterKeys({ keys, label }: { keys: string[]; label: string }) {
  return (
    <span className="flex items-center gap-[5px] max-[620px]:hidden">
      {keys.map((key) => (
        <kbd className={styles.footerKey} key={key}>
          {key}
        </kbd>
      ))}
      {label}
    </span>
  )
}
