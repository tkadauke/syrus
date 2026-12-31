import {
  useCallback,
  useEffect,
  useId,
  useMemo,
  useRef,
  useState,
  type KeyboardEvent as ReactKeyboardEvent,
  type MouseEvent as ReactMouseEvent,
  type ReactNode,
  type RefObject
} from "react"
import { useTranslation } from "react-i18next"
import { Modal } from "../components/Modal"
import { ShortcutLayer } from "../contexts/ShortcutsContext"
import * as styles from "./goToStyles"
import { goToIconKey, GoToIcon, tileTone } from "./GoToIcons"
import { highlightParts, matchTargets } from "./match"
import type { GoToHooks, RowTool } from "./dialogTypes"
import type { NavigationClient } from "./client"
import type { LocalTarget } from "./sidebarAdapter"
import type { Category, Context, Tab, Target } from "./types"

export type GoToDialogProps = {
  open: boolean
  onClose: () => void
  /** Authorized navigation catalog, already adapted to targets. */
  navigation: readonly LocalTarget[]
  client?: NavigationClient | null
  tabs: readonly Tab[]
  hooks?: GoToHooks
  page?: string
  shortcutEnabled: boolean
  onShortcutEnabledChange: (enabled: boolean) => void
  onActivate: (target: Target, info: { newTab: boolean }) => void
}

type Row = { target: LocalTarget; group: string }
type Group = { id: string; label: string; rows: Array<Row & { index: number }> }

const REMOTE_LIMIT = 20
const REMOTE_DEBOUNCE_MS = 120

export function GoToDialog(props: GoToDialogProps) {
  const inputRef = useRef<HTMLInputElement>(null)
  const label = useTranslation("nav").t("nav:go_to.title")
  return (
    <Modal backdropClassName={styles.backdrop} className={styles.panel} initialFocusRef={inputRef} label={label} onClose={props.onClose} open={props.open}>
      <ShortcutLayer>
        <GoToPanel {...props} inputRef={inputRef} />
      </ShortcutLayer>
    </Modal>
  )
}

function useViewportHeight(active: boolean) {
  // The virtual keyboard shrinks the visual viewport, not the layout viewport;
  // follow it so the footer and rows stay above the keyboard.
  useEffect(() => {
    if (!active) return
    const viewport = window.visualViewport
    if (!viewport) return
    const sync = () => document.documentElement.style.setProperty("--go-to-viewport-height", `${Math.round(viewport.height)}px`)
    sync()
    viewport.addEventListener("resize", sync)
    return () => {
      viewport.removeEventListener("resize", sync)
      document.documentElement.style.removeProperty("--go-to-viewport-height")
    }
  }, [active])
}

function GoToPanel({
  navigation,
  client,
  tabs,
  hooks,
  page,
  shortcutEnabled,
  onShortcutEnabledChange,
  onActivate,
  onClose,
  inputRef
}: GoToDialogProps & { inputRef: RefObject<HTMLInputElement> }) {
  const { t } = useTranslation("nav")
  const listId = useId()
  const statusId = useId()
  const [query, setQuery] = useState("")
  const [tabId, setTabId] = useState<Category>("all")
  const [selected, setSelected] = useState(0)
  const [remote, setRemote] = useState<{ key: string; targets: Target[] }>({ key: "", targets: [] })
  const [searching, setSearching] = useState(false)
  const listRef = useRef<HTMLDivElement>(null)
  const panelRef = useRef<HTMLDivElement>(null)
  const tabRefs = useRef<Record<string, HTMLButtonElement | null>>({})
  useViewportHeight(true)

  const allTabs = useMemo(() => {
    const seen = new Set<string>()
    return [...tabs, ...(hooks?.tabs ?? [])].filter((tab) => !seen.has(tab.id) && seen.add(tab.id)).sort((a, b) => a.order - b.order)
  }, [tabs, hooks?.tabs])
  const trimmed = query.trim()
  const remoteKey = `${tabId}\u0000${trimmed}`
  const showsNavigation = tabId === "all" || tabId === "navigation"

  useEffect(() => {
    if (!client || tabId === "navigation") return
    const controller = new AbortController()
    let current = true
    setSearching(true)
    const timer = window.setTimeout(async () => {
      const context: Context = { category: tabId, page, limit: REMOTE_LIMIT, signal: controller.signal }
      try {
        const targets = await client.search(trimmed, context)
        if (current) setRemote({ key: remoteKey, targets })
      } catch {
        // handled-error-expected: provider failures degrade to an empty tab; NavigationClient reports unexpected ones.
        if (current) setRemote({ key: remoteKey, targets: [] })
      } finally {
        if (current) setSearching(false)
      }
    }, REMOTE_DEBOUNCE_MS)
    return () => {
      current = false
      controller.abort()
      window.clearTimeout(timer)
    }
  }, [client, tabId, trimmed, remoteKey, page])

  const groups = useMemo<Group[]>(() => {
    const localUrls = new Set(navigation.map((target) => target.url))
    // Live results only count once they belong to the current query and tab.
    const live = remote.key === remoteKey ? remote.targets.filter((target) => !(target.category === "navigation" && localUrls.has(target.url))) : []
    const inTab = (target: Target) => tabId === "all" || target.category === tabId
    const local = navigation.filter(inTab)
    const built: Array<{ id: string; label: string; targets: Target[] }> = []
    const seen = new Set<string>()
    const unique = (targets: readonly Target[]) => targets.filter((target) => inTab(target) && !seen.has(target.id) && seen.add(target.id))
    if (trimmed) {
      const matched = matchTargets(local, trimmed).map(({ target, score }) => ({ target, score }))
      const merged = [...matched, ...live.map((target) => ({ target, score: Math.max(100, scoreFloor(target, trimmed)) }))]
        .sort((a, b) => b.score - a.score)
        .map(({ target }) => target)
      const ranked = hooks?.rank ? hooks.rank(merged, trimmed, { category: tabId, page, limit: REMOTE_LIMIT, signal: new AbortController().signal }) : merged
      built.push({ id: "results", label: t("nav:go_to.results"), targets: unique(ranked) })
    } else {
      built.push({ id: "favorites", label: t("nav:go_to.favorites"), targets: unique(hooks?.favorites ?? []) })
      built.push({ id: "recent", label: t("nav:go_to.recent"), targets: unique(hooks?.recents ?? []) })
      if (showsNavigation)
        built.push({ id: "navigation", label: t("nav:go_to.navigation"), targets: unique(local.filter((target) => target.category === "navigation")) })
      if (tabId !== "all" && tabId !== "navigation") {
        const tab = allTabs.find((entry) => entry.id === tabId)
        built.push({ id: tabId, label: tab ? t(tab.labelKey) : tabId, targets: unique(live) })
      }
    }
    let index = 0
    return built
      .filter((group) => group.targets.length > 0)
      .map((group) => ({
        id: group.id,
        label: group.label,
        rows: group.targets.map((target) => ({ target: target as LocalTarget, group: group.id, index: index++ }))
      }))
  }, [navigation, remote, remoteKey, trimmed, tabId, hooks, showsNavigation, allTabs, page, t])

  const flat = useMemo(() => groups.flatMap((group) => group.rows), [groups])
  const active = flat.length ? Math.min(selected, flat.length - 1) : -1
  const activeRow = active >= 0 ? flat[active] : undefined
  const optionId = (index: number) => `${listId}-option-${index}`

  useEffect(() => {
    setSelected(0)
    if (listRef.current) listRef.current.scrollTop = 0
  }, [trimmed, tabId])

  useEffect(() => {
    if (active > 0) document.getElementById(optionId(active))?.scrollIntoView?.({ block: "nearest" })
  }, [active])

  const switchTab = useCallback(
    (offset: number) => {
      const index = allTabs.findIndex((tab) => tab.id === tabId)
      const next = allTabs[(index + offset + allTabs.length) % allTabs.length]
      if (next) setTabId(next.id)
    },
    [allTabs, tabId]
  )

  const activate = (row: Row | undefined, newTab: boolean) => {
    if (row) onActivate(row.target, { newTab })
  }

  const toolsFor = (target: Target): RowTool[] => hooks?.rowTools?.(target) ?? []

  // Alternative focus path: F6 cycles input -> tabs -> active row's tools.
  const cycleZone = (backwards: boolean) => {
    const zones: Array<() => HTMLElement | null | undefined> = [
      () => inputRef.current,
      () => tabRefs.current[tabId],
      () => document.getElementById(optionId(active))?.querySelector<HTMLElement>("[data-row-tool]")
    ]
    const current = zones.findIndex((zone) => {
      const element = zone()
      return element && element === document.activeElement
    })
    for (let step = 1; step <= zones.length; step += 1) {
      const next = zones[((((current < 0 ? 0 : current) + (backwards ? -step : step)) % zones.length) + zones.length) % zones.length]()
      if (next) {
        next.focus()
        return
      }
    }
  }

  const onInputKeyDown = (event: ReactKeyboardEvent<HTMLInputElement>) => {
    if (event.nativeEvent.isComposing || event.keyCode === 229) return
    switch (event.key) {
      case "ArrowDown":
      case "ArrowUp":
        event.preventDefault()
        if (flat.length) setSelected(Math.max(0, Math.min(flat.length - 1, active + (event.key === "ArrowDown" ? 1 : -1))))
        break
      case "Home":
      case "End":
        if (!event.ctrlKey && !event.metaKey) break
        event.preventDefault()
        setSelected(event.key === "Home" ? 0 : Math.max(0, flat.length - 1))
        break
      case "Enter":
        event.preventDefault()
        activate(activeRow, event.metaKey || event.ctrlKey)
        break
      case "Tab":
        // Keep Modal's own trap out of it: Tab switches tabs while typing.
        event.preventDefault()
        event.stopPropagation()
        switchTab(event.shiftKey ? -1 : 1)
        break
      case "F6":
        event.preventDefault()
        cycleZone(event.shiftKey)
        break
    }
  }

  const onPanelKeyDown = (event: ReactKeyboardEvent<HTMLDivElement>) => {
    const source = event.target instanceof HTMLElement ? event.target : null
    if (!source || source === inputRef.current) return
    if (event.key === "F6") {
      event.preventDefault()
      cycleZone(event.shiftKey)
    } else if (source.dataset.goToTab && (event.key === "ArrowLeft" || event.key === "ArrowRight")) {
      event.preventDefault()
      const from = source.dataset.goToTab
      const index = allTabs.findIndex((tab) => tab.id === from)
      const next = allTabs[(index + (event.key === "ArrowRight" ? 1 : -1) + allTabs.length) % allTabs.length]
      if (next) {
        setTabId(next.id)
        requestAnimationFrame(() => tabRefs.current[next.id]?.focus())
      }
    }
  }

  const onRowClick = (event: ReactMouseEvent, row: Row & { index: number }) => {
    setSelected(row.index)
    activate(row, event.metaKey || event.ctrlKey)
  }

  const status = flat.length === 0 ? (searching ? t("nav:go_to.searching") : t("nav:go_to.no_results")) : t("nav:go_to.result_count", { count: flat.length })

  return (
    <div className="flex min-h-0 flex-1 flex-col" onKeyDown={onPanelKeyDown} ref={panelRef}>
      <div className={styles.searchBar}>
        <GoToIcon className="h-[22px] w-[22px] text-brand" name="search" />
        {/* eslint-disable-next-line design-system/no-raw-form-elements -- borderless combobox, not a form field */}
        <input
          aria-activedescendant={active >= 0 ? optionId(active) : undefined}
          aria-autocomplete="list"
          aria-controls={listId}
          aria-describedby={statusId}
          aria-expanded="true"
          aria-label={t("nav:go_to.input_label")}
          autoComplete="off"
          autoCorrect="off"
          className={styles.searchInput}
          enterKeyHint="go"
          onChange={(event) => setQuery(event.target.value)}
          onKeyDown={onInputKeyDown}
          placeholder={t("nav:go_to.placeholder")}
          ref={inputRef}
          role="combobox"
          spellCheck={false}
          type="text"
          value={query}
        />
        <button aria-label={t("nav:go_to.close")} className={styles.closeButton} onClick={onClose} type="button">
          <Kbd className="max-[620px]:hidden">Esc</Kbd>
          <span className="hidden px-1 text-[13px] font-medium max-[620px]:inline">{t("nav:go_to.close_short")}</span>
        </button>
      </div>
      <div aria-label={t("nav:go_to.tabs_label")} className={styles.tabBar} role="group">
        {allTabs.map((tab) => {
          const on = tab.id === tabId
          return (
            <button
              aria-pressed={on}
              className={styles.tab(on)}
              data-go-to-tab={tab.id}
              key={tab.id}
              onClick={() => {
                setTabId(tab.id)
                inputRef.current?.focus()
              }}
              ref={(node) => {
                tabRefs.current[tab.id] = node
              }}
              tabIndex={-1}
              type="button"
            >
              {t(tab.labelKey)}
            </button>
          )
        })}
      </div>
      <div aria-label={t("nav:go_to.destinations")} className={styles.list} id={listId} ref={listRef} role="listbox">
        {groups.map((group) => (
          <div aria-labelledby={`${listId}-${group.id}`} key={group.id} role="group">
            <div className={styles.heading} id={`${listId}-${group.id}`} role="presentation">
              {group.label}
            </div>
            {group.rows.map((row) => (
              <ResultRow
                active={row.index === active}
                id={optionId(row.index)}
                key={row.target.id}
                onClick={(event) => onRowClick(event, row)}
                onHover={() => setSelected(row.index)}
                query={trimmed}
                target={row.target}
                tools={toolsFor(row.target)}
                renderResult={hooks?.renderResult}
              />
            ))}
          </div>
        ))}
        {flat.length === 0 ? (
          <div className={styles.emptyState}>
            <b className="mb-[7px] block font-semibold text-text-primary">
              {searching ? t("nav:go_to.searching") : trimmed ? t("nav:go_to.empty_title") : t("nav:go_to.empty_tab_title")}
            </b>
            {trimmed ? t("nav:go_to.empty_hint") : tabId === "all" || tabId === "navigation" ? t("nav:go_to.empty_hint") : t("nav:go_to.empty_tab_hint")}
          </div>
        ) : null}
      </div>
      <div aria-live="polite" className="sr-only" id={statusId} role="status">
        {status}
      </div>
      <footer className={styles.footer}>
        <span className="flex items-center gap-[5px]">
          <Kbd>↑</Kbd>
          <Kbd>↓</Kbd> {t("nav:go_to.hint_move")}
        </span>
        <span className="flex items-center gap-[5px]">
          <Kbd>↵</Kbd> {t("nav:go_to.hint_open")}
        </span>
        <span className="flex items-center gap-[5px]">
          <Kbd>{isMac() ? "⌘" : "Ctrl"}</Kbd>
          <Kbd>↵</Kbd> {t("nav:go_to.hint_new_tab")}
        </span>
        <span className="flex items-center gap-[5px]">
          <Kbd>Tab</Kbd> {t("nav:go_to.hint_switch_tab")}
        </span>
        <span className="ml-auto flex items-center gap-[10px]">
          <button aria-pressed={!shortcutEnabled} className={styles.plainButton} onClick={() => onShortcutEnabledChange(!shortcutEnabled)} type="button">
            {shortcutEnabled ? t("nav:go_to.shortcut_turn_off") : t("nav:go_to.shortcut_turn_on")}
          </button>
          <span className="flex items-center gap-[5px]">
            <Kbd>Esc</Kbd> {t("nav:go_to.hint_close")}
          </span>
        </span>
      </footer>
    </div>
  )
}

function scoreFloor(target: Target, query: string) {
  return matchTargets([target], query)[0]?.score ?? 0
}

function isMac() {
  return typeof navigator !== "undefined" && /Mac|iPhone|iPad/.test(navigator.platform ?? "")
}

export function Kbd({ children, className = "" }: { children: ReactNode; className?: string }) {
  return <kbd className={`${styles.kbd} ${className}`}>{children}</kbd>
}

function ResultRow({
  active,
  id,
  query,
  target,
  tools,
  onClick,
  onHover,
  renderResult
}: {
  active: boolean
  id: string
  query: string
  target: LocalTarget
  tools: RowTool[]
  onClick: (event: ReactMouseEvent) => void
  onHover: () => void
  renderResult?: GoToHooks["renderResult"]
}) {
  const icon = goToIconKey(target.icon, target.category)
  const crumb = target.breadcrumbs?.join(" › ")
  const excerpt = query && target.slug && target.excerpt && target.excerpt.toLowerCase().includes(query.toLowerCase()) ? target.excerpt : undefined
  const secondary = excerpt ?? target.subtitle ?? target.description ?? (target.slug ? undefined : crumb)
  const custom = renderResult?.(target, { active, query })
  return (
    // Options own the click; the tools inside are the keyboard-reachable controls.
    <div aria-selected={active} className={styles.row(active)} id={id} onClick={onClick} onMouseMove={onHover} role="option">
      <span className={`grid h-8 w-8 flex-none place-items-center rounded-lg ${tileTone(icon, active)}`}>{target.iconNode ?? <GoToIcon name={icon} />}</span>
      {custom ?? (
        <>
          <span className="min-w-0 flex-1">
            <b className="block truncate text-sm font-medium">
              <Highlight query={query} text={target.title} />
            </b>
            {secondary ? (
              <small className={styles.rowSecondary(active, Boolean(excerpt || target.slug || target.subtitle))}>
                {excerpt ? <Highlight query={query} text={excerpt} /> : secondary}
              </small>
            ) : null}
          </span>
          {target.slug ? (
            <span className={styles.rowSlug}>
              <Highlight query={query} text={target.slug} />
            </span>
          ) : crumb ? (
            <span className={styles.rowCrumb}>{crumb}</span>
          ) : null}
        </>
      )}
      {tools.map((tool) => (
        <button
          aria-label={tool.label}
          aria-pressed={tool.pressed}
          className={styles.rowTool(active)}
          data-row-tool
          key={tool.id}
          onClick={(event) => {
            event.stopPropagation()
            tool.onSelect(target)
          }}
          tabIndex={-1}
          type="button"
        >
          {tool.icon}
        </button>
      ))}
    </div>
  )
}

function Highlight({ text, query }: { text: string; query: string }) {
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
