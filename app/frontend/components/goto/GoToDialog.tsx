import { ShortcutLayer } from "../../contexts/ShortcutsContext"
import {
  useCallback,
  useContext,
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
import { mergeSources, TOTAL_LIMIT } from "../../navigation/merge"
import { usageScore, excerptWindow, highlightParts, rankTargets, safeText, type Rank } from "../../navigation/ranking"
import { sidebarPageMatches } from "../../navigation/sidebarAdapter"
import { standardCategories, type Category, type Manifest, type Tab, type Target } from "../../navigation/types"
import { useFavorites } from "./useFavorites"
import { styles } from "./styles"
import { GoToIcon, TONE_CLASSES, targetIcon } from "./icons"
import { useGoToExtensions, type GoToActivation } from "./extensions"
import { favoritePosition, favoriteSurface } from "./shortcut"
import { ShortcutPreference } from "./shortcutPreference"
import { REMOTE_LIMIT, useLiveSearch } from "./useLiveSearch"

type QueuedEnter = { mode: GoToActivation; key: string } | null

type Group = { id: string; label: string; rows: Target[] }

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

// A scoped tab shows exactly its own category. A Jobs *folder* is navigation; only Jobs are "jobs".
function inCategory(target: Target, category: Category) {
  return category === "all" || target.category === category
}

/**
 * While the user is steering (arrowed, or the pointer is over the list) rows that are already on
 * screen keep their order and late arrivals are appended, so nothing moves under the pointer.
 */
function stabilize(rows: Target[], previous: readonly string[] | undefined, frozen: boolean) {
  if (!frozen || !previous?.length) return rows
  const rank = new Map(previous.map((id, index) => [id, index]))
  const known = rows.filter((row) => rank.has(row.id)).sort((a, b) => (rank.get(a.id) ?? 0) - (rank.get(b.id) ?? 0))
  return [...known, ...rows.filter((row) => !rank.has(row.id))]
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

export function useKeyboardHeight(open: boolean) {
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
  onActions?: (query: string) => void
  onClose: () => void
  prefix: string
  /** Authorized local destinations (e.g. from the shared sidebar adapter). */
  targets: readonly Target[]
  persistFavorites?: boolean
  onPick?: (target: Target, newTab: boolean) => void
  manifest?: Manifest | null
  client?: NavigationClient | null
  /** Current route context: the repository being viewed gets a modest preference, never exclusivity. */
  repositoryId?: number
  page?: string
  navigate: (to: string) => void
}

/**
 * Trims to the cap but never evicts the best-ranked row, even when a hovered list appended it past the cap.
 * Making room replaces the last row that is neither selected nor under the pointer, in place, so the
 * destination a stationary pointer or the selection rests on never changes.
 */
function capKeeping(rows: Target[], limit: number, keepId?: string, protectedIds: ReadonlySet<string> = new Set()): Target[] {
  if (rows.length <= limit) return rows
  const head = rows.slice(0, limit)
  const keep = keepId ? rows.find((row) => row.id === keepId) : undefined
  if (!keep || head.includes(keep)) return head
  for (let at = head.length - 1; at >= 0; at -= 1) {
    if (!protectedIds.has(head[at].id)) {
      head[at] = keep
      return head
    }
  }
  return head
}

export function GoToDialog(props: GoToDialogProps) {
  const { t } = useTranslation("nav")
  const [editing, setEditing] = useState(false)
  const preference = useContext(ShortcutPreference)
  const shortcutEnabled = preference.enabled
  const saved = useFavorites(props.open, props.persistFavorites && (props.open || shortcutEnabled) ? props.client : null, props.manifest)
  const { open, navigate, prefix, onClose, onPick } = props
  const { list, busy, verify } = saved
  const activation = useRef<AbortController | null>(null)
  const queuedEnter = useRef<QueuedEnter>(null)
  useLayoutEffect(() => () => activation.current?.abort(), [open, editing, prefix, shortcutEnabled, props.manifest?.scope])
  useEffect(() => {
    if (!shortcutEnabled || editing || busy || !list || list.failed) return
    function onKeyDown(event: KeyboardEvent) {
      const position = favoritePosition(event, open)
      if (!position) return
      const assigned = list?.targets.find((row) => row.position === position)
      if (!assigned) return
      event.preventDefault()
      queuedEnter.current = null
      activation.current?.abort()
      const attempt = new AbortController()
      activation.current = attempt
      // Listen only during verification. Typing, Escape or a click supersedes the request.
      const options = { capture: true, signal: attempt.signal }
      const cancel = () => attempt.abort()
      window.addEventListener(
        "keydown",
        (next) => {
          if (!next.repeat) cancel()
        },
        options
      )
      window.addEventListener("pointerdown", cancel, options)
      window.addEventListener("input", cancel, options)
      window.addEventListener("blur", cancel, { signal: attempt.signal })
      const location = window.location.href
      void verify().then((fresh) => {
        if (attempt.signal.aborted) return
        cancel()
        if (location !== window.location.href || !fresh || fresh.failed) return
        if (fresh.shortcutsEnabled !== true || !favoriteSurface(open, event.target)) return
        // A concurrent reorder must not send the user somewhere unexpected.
        const current = fresh.targets.find((row) => row.position === position)
        if (current?.id !== assigned.id || current.owner !== assigned.owner) return
        if (open) onClose()
        onPick?.(current, false)
        navigate(withRoutePrefix(current.url, prefix))
      })
    }
    window.addEventListener("keydown", onKeyDown)
    return () => window.removeEventListener("keydown", onKeyDown)
  }, [open, editing, busy, list, shortcutEnabled, verify, navigate, onClose, onPick, prefix])
  useEffect(() => {
    if (!props.open) {
      setEditing(false)
      queuedEnter.current = null
    }
  }, [props.open])
  const close = () => {
    if (editing) setEditing(false)
    else props.onClose()
  }
  const keyboardHeight = useKeyboardHeight(props.open)
  const maxHeight = keyboardHeight ? `${keyboardHeight - 24}px` : undefined
  return (
    <Modal open={props.open} backdropClassName={styles.backdrop} className={styles.panel} label={t("nav:go_to.dialog_label")} onClose={close}>
      <ShortcutLayer>
        <GoToPanel queuedEnter={queuedEnter} {...props} saved={saved} onClose={close} editing={editing} setEditing={setEditing} maxHeight={maxHeight} />
      </ShortcutLayer>
    </Modal>
  )
}

function GoToPanel({
  onActions,
  saved,
  editing,
  setEditing,
  queuedEnter,
  persistFavorites,
  onPick,
  onClose,
  prefix,
  targets,
  manifest,
  client,
  repositoryId,
  page,
  navigate,
  maxHeight
}: GoToDialogProps & {
  queuedEnter: React.MutableRefObject<QueuedEnter>
  saved: ReturnType<typeof useFavorites>
  maxHeight?: string
  editing: boolean
  setEditing: (value: boolean) => void
}) {
  const { t } = useTranslation("nav")
  const extensions = useGoToExtensions()
  const slots = useMemo(() => new Map(saved.list?.targets.map((row) => [row.id, row.position])), [saved.list])
  const favoriteRows = persistFavorites ? saved.list?.targets : extensions.favorites
  const starred = useMemo(() => new Set(favoriteRows?.map((row) => row.id)), [favoriteRows])
  const dragged = useRef<Target | null>(null)
  const preference = useContext(ShortcutPreference)
  const shortcutEnabled = preference.enabled
  const listId = useId()
  const inputRef = useRef<HTMLInputElement>(null)
  const listRef = useRef<HTMLDivElement>(null)
  const tabRefs = useRef<Array<HTMLButtonElement | null>>([])
  const [query, setQuery] = useState("")
  const [category, setCategory] = useState<Category>("all")
  // Until the user moves, the best row is the default and may change as better results arrive.
  // After that the choice is held by identity and never follows the ordering.
  const [selection, setSelection] = useState<{ id: string | null; moved: boolean }>({ id: null, moved: false })
  const pointerInside = useRef(false)
  const hoveredId = useRef<string | null>(null)
  const orderRef = useRef<{ key: string; ids: string[] }>({ key: "", ids: [] })
  const previousIndex = useRef(0)

  const allTabs = useMemo(() => categoryTabs(manifest), [manifest])
  const tabLabel = useCallback((tab: Tab) => t(tab.labelKey, { defaultValue: tab.labelKey, ns: "nav" }), [t])
  const trimmed = query.trim()
  const scope = manifest?.scope ?? ""
  const live = useLiveSearch({ client, manifest, query: trimmed, category, repositoryId, page })
  const { loading, failed, expected, identifier } = live.status

  const resetSelection = useCallback(() => {
    setSelection({ id: null, moved: false })
    queuedEnter.current = null
  }, [queuedEnter])

  // A tab owned by a plugin that was just disabled cannot stay selected.
  useEffect(() => {
    if (!allTabs.some((tab) => tab.id === category)) {
      setCategory("all")
      resetSelection()
    }
  }, [allTabs, category, resetSelection])

  useEffect(() => {
    if (editing && !favoriteRows?.length) setEditing(false)
  }, [editing, favoriteRows, setEditing])

  const orderKey = JSON.stringify([trimmed, category, scope])
  const frozen = selection.moved || pointerInside.current

  const matches = useMemo(() => sidebarPageMatches(targets, live.rows), [targets, live.rows])
  const canonicalId = useCallback((id: string) => matches.get(id)?.id ?? id, [matches])
  const selectedId = selection.id && canonicalId(selection.id)

  const { groups, bestId } = useMemo<{ groups: Group[]; bestId: string | undefined }>(() => {
    const context = { category, repositoryId, limit: REMOTE_LIMIT, signal: new AbortController().signal }
    const favorites = (favoriteRows ?? []).filter((target) => inCategory(target, category))
    const recents = (saved.list?.recents ?? extensions.recents ?? []).filter((target) => inCategory(target, category))
    const local = client?.isRejected() ? [] : targets.filter((target) => inCategory(target, category)).map((target) => matches.get(target.id) ?? target)
    const remoteRows = live.rows.filter((target) => inCategory(target, category))
    const previous = orderRef.current.key === orderKey ? orderRef.current.ids.map(canonicalId) : undefined
    let groups: Group[]
    let bestId: string | undefined
    if (trimmed) {
      const favoriteIds = new Set(favorites.map((target) => target.id))
      const personal = usageScore(saved.list?.usage, favoriteIds, page, manifest)
      const rank: Rank =
        extensions.rank ??
        ((rows, text, ctx, trusted) =>
          rankTargets(rows, text, ctx, {
            trusted,
            personal: (target, text) => personal(target) + (extensions.personalScore?.(target, text) ?? 0)
          }))
      // Local rows come first so an equally good local match keeps its place; the same canonical
      // id found by several sources collapses into one row carrying the best match.
      const pool = mergeSources([favorites, recents, local, remoteRows], Infinity)
      // Keep on-screen rows first, then trim: a selected row must not be evicted by a stronger late arrival.
      const byRank = rank(pool, trimmed, context, live.trusted)
      // The best match is tracked by identity, independent of how the list is displayed while steering.
      bestId = byRank[0]?.id
      const ranked = capKeeping(
        stabilize(byRank, previous, frozen),
        TOTAL_LIMIT,
        selection.moved ? (selectedId ?? undefined) : bestId,
        new Set([selection.id, hoveredId.current].filter((id): id is string => Boolean(id)).map(canonicalId))
      )
      groups = ranked.length ? [{ id: "results", label: t("nav:go_to.results"), rows: ranked }] : []
      if (live.advanced) {
        const link = live.advanced
        const advanced: Target = {
          id: `advanced:${link.source}`,
          owner: link.source,
          title: safeText(link.title) || t("nav:go_to.view_all", { query: trimmed }),
          url: link.url,
          category: "all",
          icon: "search"
        }
        groups.push({ id: "advanced", label: "", rows: [advanced] })
      }
      return { groups, bestId }
    }
    const seen = new Set<string>()
    const tab = allTabs.find((entry) => entry.id === category)
    const restLabel = category === "all" ? t("nav:go_to.navigation") : tab ? tabLabel(tab) : t("nav:go_to.results")
    const shownFavorites = dedupe(favorites, seen)
    const shownRecents = dedupe(recents, new Set(seen)).slice(0, 5)
    shownRecents.forEach((row) => seen.add(row.id))
    const rest = capKeeping(stabilize(dedupe(mergeSources([local, remoteRows], Infinity), seen), previous, frozen), TOTAL_LIMIT)
    const browse = [
      { id: "favorites", label: t("nav:go_to.favorites"), rows: shownFavorites },
      { id: "recent", label: t("nav:go_to.recent"), rows: shownRecents },
      { id: "rest", label: restLabel, rows: category === "all" ? rest.filter((target) => target.category === "navigation") : rest }
    ].filter((group) => group.rows.length > 0)
    return { groups: editing ? browse.filter((group) => group.id === "favorites") : browse, bestId: undefined }
  }, [
    allTabs,
    canonicalId,
    matches,
    selectedId,
    category,
    extensions,
    editing,
    favoriteRows,
    saved.list,
    page,
    manifest,
    client,
    frozen,
    selection.id,
    selection.moved,
    live.advanced,
    live.rows,
    live.trusted,
    orderKey,
    repositoryId,
    t,
    tabLabel,
    targets,
    trimmed
  ])

  const rows = useMemo(() => groups.flatMap((group) => group.rows), [groups])
  const found = rows.filter((row) => !row.id.startsWith("advanced:")).length
  let activeIndex = 0
  if (selection.moved && selectedId) {
    const at = rows.findIndex((row) => row.id === selectedId)
    activeIndex = at >= 0 ? at : Math.min(previousIndex.current, rows.length - 1)
  } else if (bestId) {
    // Before any manual movement the default is the best match even when a hovered list keeps its order.
    activeIndex = Math.max(
      rows.findIndex((row) => row.id === bestId),
      0
    )
  }
  activeIndex = Math.max(activeIndex, 0)
  const activeId = rows.length ? `${listId}-row-${activeIndex}` : undefined
  const rowsRef = useRef(rows)
  const activeRef = useRef(activeIndex)
  useEffect(() => {
    rowsRef.current = rows
    activeRef.current = activeIndex
    previousIndex.current = activeIndex
    orderRef.current = { key: orderKey, ids: rows.map((row) => row.id) }
  })

  useLayoutEffect(() => {
    if (!activeId) return
    const element = document.getElementById(activeId)
    // A late default under a stationary pointer must not scroll the list out from under it.
    if (pointerInside.current && !selection.moved) return
    if (activeIndex === 0 && listRef.current) listRef.current.scrollTop = 0
    else element?.scrollIntoView?.({ block: "nearest" })
  }, [activeId, activeIndex, selection.moved])

  const activate = useCallback(
    (target: Target | undefined, mode: GoToActivation) => {
      // Only a row that is on screen for the current query can be opened.
      if (editing || !target || !rowsRef.current.some((row) => row.id === target.id)) return
      const href = withRoutePrefix(target.deepLink ?? target.url, prefix)
      onClose()
      if (extensions.onActivate?.(target, mode) === false) return
      onPick?.(target, mode === "new_tab")
      if (mode === "new_tab") {
        window.open(href, "_blank", "noopener,noreferrer")
        return
      }
      navigate(href)
      if (!target.id.startsWith("advanced:")) extensions.onVisit?.({ id: target.id, owner: target.owner, parentId: target.parentId }, true)
    },
    [editing, extensions, navigate, onClose, onPick, prefix]
  )

  // Enter pressed while a slug lookup is still in flight waits for that answer instead of opening
  // whatever local row happened to be first a moment ago.
  useEffect(() => {
    const queued = queuedEnter.current
    if (!queued) return
    // Bound to the search it was pressed in: any other query, tab, scope or provider set drops it.
    if (queued.key !== live.key) {
      queuedEnter.current = null
      return
    }
    if (loading) return
    queuedEnter.current = null
    activate(rowsRef.current[activeRef.current], queued.mode)
  }, [activate, live.key, loading, rows, queuedEnter])

  const switchTab = useCallback(
    (index: number, focus: "input" | "tab" = "input") => {
      const next = allTabs[(index + allTabs.length) % allTabs.length]
      if (!next) return
      setEditing(false)
      setCategory(next.id)
      resetSelection()
      window.requestAnimationFrame(() => (focus === "tab" ? tabRefs.current[allTabs.indexOf(next)] : inputRef.current)?.focus())
    },
    [allTabs, resetSelection, setEditing]
  )
  const tabIndex = Math.max(
    allTabs.findIndex((tab) => tab.id === category),
    0
  )

  // F6 / Shift+F6: an alternative focus path that reaches row tools and tabs
  // without relying on Tab, which belongs to tab switching while typing.
  const cycleFocus = (backwards: boolean) => {
    const tools = Array.from(listRef.current?.querySelectorAll<HTMLElement>("[data-active='true'] [data-goto-tool]:not(:disabled), [data-goto-edit]") ?? [])
    tools.sort((a, b) => Number(a.hasAttribute("data-goto-edit")) - Number(b.hasAttribute("data-goto-edit")))
    const stops: HTMLElement[] = [inputRef.current, ...tools, tabRefs.current[tabIndex]].filter((el): el is HTMLElement => Boolean(el))
    const at = stops.indexOf(document.activeElement as HTMLElement)
    stops[(at + (backwards ? -1 : 1) + stops.length) % stops.length]?.focus()
  }

  function move(target: Target, index: number) {
    if (saved.busy || saved.list?.failed || !editing || index < 0 || index >= rows.length) return
    saved.move(target, index)
    setSelection({ id: target.id, moved: true })
    inputRef.current?.focus()
  }

  function onInputKeyDown(event: ReactKeyboardEvent<HTMLInputElement>) {
    if (event.nativeEvent.isComposing || event.keyCode === 229) return
    if (event.key === ">" && !query && event.repeat) {
      event.preventDefault()
      return
    }
    const { key } = event
    if (key === "Tab" && !event.ctrlKey && !event.altKey && !event.metaKey) {
      event.preventDefault()
      event.stopPropagation()
      switchTab(tabIndex + (event.shiftKey ? -1 : 1))
    } else if (key === "ArrowDown" || key === "ArrowUp") {
      event.preventDefault()
      if (rows.length) {
        const next = Math.max(0, Math.min(rows.length - 1, activeIndex + (key === "ArrowDown" ? 1 : -1)))
        if (editing && event.shiftKey) {
          if (next !== activeIndex || (key === "ArrowUp" && saved.list?.targets[activeIndex]?.position !== next + 1)) move(rows[activeIndex], next)
          return
        }
        setSelection({ id: rows[next].id, moved: true })
        queuedEnter.current = null
      }
    } else if (key === "Enter") {
      event.preventDefault()
      const mode = event.ctrlKey || event.metaKey ? "new_tab" : "same_tab"
      if (loading && identifier && !selection.moved) queuedEnter.current = { mode, key: live.key }
      else activate(rows[activeIndex], mode)
    }
  }

  function onPanelKeyDown(event: ReactKeyboardEvent<HTMLDivElement>) {
    if (event.key === "Escape" && (event.repeat || event.nativeEvent.isComposing || event.keyCode === 229)) event.stopPropagation()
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

  const unavailable = !loading && expected > 0 && failed >= expected
  const partial = !loading && failed > 0 && !unavailable
  const announcement =
    loading && !found
      ? t("nav:go_to.searching")
      : unavailable
        ? t("nav:go_to.unavailable_title")
        : partial
          ? t("nav:go_to.partial", { count: found })
          : t("nav:go_to.result_count", { count: found })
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
            setEditing(false)
            if (onActions && event.target.value.startsWith(">") && !(event.nativeEvent as InputEvent).isComposing) {
              queuedEnter.current = null
              onActions(event.target.value.slice(1))
              return
            }
            setQuery(event.target.value)
            resetSelection()
          }}
          onKeyDown={onInputKeyDown}
          placeholder={t("nav:go_to.placeholder")}
          data-goto-field
          ref={inputRef}
          role="combobox"
          spellCheck={false}
          type="text"
          value={query}
        />
        {onActions && (
          <button type="button" className={styles.closeButton + " text-brand"} onClick={() => onActions("")}>
            {t("nav:palette.title")}
          </button>
        )}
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

      <div
        aria-busy={loading}
        aria-label={t("nav:go_to.list_label")}
        className={styles.list}
        id={listId}
        onMouseEnter={() => (pointerInside.current = true)}
        onMouseLeave={() => {
          pointerInside.current = false
          hoveredId.current = null
        }}
        onTouchCancel={() => {
          pointerInside.current = false
          hoveredId.current = null
        }}
        onTouchEnd={() => {
          pointerInside.current = false
          hoveredId.current = null
        }}
        onTouchStart={() => (pointerInside.current = true)}
        ref={listRef}
        role="listbox"
      >
        {groups.map((group) => (
          <div
            aria-labelledby={group.label ? `${listId}-${group.id}-label` : undefined}
            aria-label={group.label ? undefined : t("nav:go_to.advanced_label")}
            key={group.id}
            role="group"
          >
            {group.label ? (
              <div className={styles.heading} id={`${listId}-${group.id}`} role="presentation">
                <span id={`${listId}-${group.id}-label`}>{group.label}</span>
                {group.id === "favorites" && category === "all" && saved.enabled && (
                  <button
                    type="button"
                    data-goto-edit
                    className={styles.edit}
                    onClick={() => {
                      setEditing(!editing)
                      resetSelection()
                      inputRef.current?.focus()
                    }}
                  >
                    {t(editing ? "nav:go_to.done" : "nav:go_to.edit")}
                  </button>
                )}
              </div>
            ) : null}
            {group.rows.map((target) => {
              rowIndex += 1
              const index = rowIndex
              const active = index === activeIndex
              const { name, tone } = targetIcon(target)
              const isSaved = starred.has(target.id)
              const slot = shortcutEnabled && !editing && !saved.list?.failed ? slots.get(target.id) : undefined
              const binding = slot && slot <= 9 ? slot : undefined
              const tools = [...(extensions.rowTools?.(target) ?? [])]
              if (saved.enabled && group.id !== "advanced") {
                tools.push({
                  id: "favorite",
                  label: t(isSaved ? "nav:go_to.unfavorite" : "nav:go_to.favorite", { title: target.title }),
                  icon: <GoToIcon name="star" className={`size-4 max-[620px]:size-[17px] ${isSaved ? "fill-warning text-warning" : ""}`} />,
                  pressed: isSaved,
                  onSelect: () => saved.toggle(target, isSaved)
                })
              }
              const custom = extensions.renderResult?.(target, { active, query: trimmed })
              const title = safeText(target.title)
              const where = safeText(crumb(target))
              const excerpt = trimmed && target.excerpt ? excerptWindow(target.excerpt, trimmed) : ""
              const detail = excerpt || safeText(target.subtitle ?? target.description)
              return (
                <div
                  key={target.id}
                  data-active={active}
                  className={`group ${styles.rowBase} ${active ? styles.rowActive : styles.rowIdle} ${editing ? "cursor-grab" : ""}`}
                  draggable={editing && !saved.busy && !saved.list?.failed}
                  onDragStart={(event) => {
                    dragged.current = target
                    event.dataTransfer.setData("text/plain", target.id)
                  }}
                  onDragEnd={() => (dragged.current = null)}
                  onDragOver={(event) => {
                    if (editing) event.preventDefault()
                  }}
                  onDrop={(event) => {
                    event.preventDefault()
                    if (dragged.current) move(dragged.current, index)
                    dragged.current = null
                  }}
                  onMouseEnter={() => (hoveredId.current = target.id)}
                  onTouchStart={() => (hoveredId.current = target.id)}
                >
                  {editing && <span aria-hidden="true">⠿</span>}
                  <div
                    role="option"
                    aria-keyshortcuts={binding ? `Control+Shift+${binding}` : undefined}
                    aria-selected={active}
                    data-target-id={target.id}
                    id={`${listId}-row-${index}`}
                    className="flex min-w-0 flex-1 items-center gap-[11px] self-stretch max-[620px]:gap-2"
                    onClick={(event) => onRowClick(event, target)}
                    onMouseDown={(event) => {
                      if (!editing) event.preventDefault()
                    }}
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
                            <Marked query={trimmed} text={title} />
                          </b>
                          {detail || (!target.slug && where) ? (
                            <small className={`${styles.detail} ${target.slug || detail ? "" : "hidden max-[620px]:block"}`}>
                              {detail ? <Marked query={trimmed} text={detail} /> : where}
                            </small>
                          ) : null}
                        </div>
                        {target.slug ? (
                          <span className={`${styles.slug} ${editing ? "max-[620px]:hidden" : ""}`}>
                            <Marked query={trimmed} text={safeText(target.slug)} />
                          </span>
                        ) : where ? (
                          <span className={styles.crumb}>{where}</span>
                        ) : null}
                      </>
                    )}
                  </div>
                  {binding && (
                    <span aria-hidden="true" className="flex shrink-0 gap-[3px] max-[620px]:hidden">
                      <kbd className={styles.footerKey}>{t("nav:go_to.key_ctrl")}</kbd>
                      <kbd className={styles.footerKey}>{t("nav:go_to.key_shift")}</kbd>
                      <kbd className={styles.footerKey}>{binding}</kbd>
                    </span>
                  )}
                  {editing &&
                    [-1, 1].map((step) => (
                      <button
                        key={step}
                        type="button"
                        data-goto-tool
                        tabIndex={-1}
                        className={`${styles.tool} disabled:opacity-40`}
                        disabled={
                          saved.busy ||
                          Boolean(saved.list?.failed) ||
                          (step > 0 ? index === rows.length - 1 : index === 0 && saved.list?.targets[0]?.position === 1)
                        }
                        aria-label={t(step < 0 ? "nav:go_to.move_up" : "nav:go_to.move_down", { title })}
                        onClick={() => move(target, Math.max(0, index + step))}
                      >
                        {step < 0 ? "↑" : "↓"}
                      </button>
                    ))}
                  {tools.map((tool) => (
                    <button
                      aria-label={tool.label}
                      aria-pressed={tool.pressed}
                      disabled={tool.id === "favorite" && (saved.busy || !saved.list || (isSaved && saved.list.failed))}
                      className={`${styles.tool} ${tool.id === "favorite" && !active && !isSaved ? "opacity-0 group-hover:opacity-100 focus:opacity-100 max-[620px]:opacity-100 [@media(pointer:coarse)]:opacity-100" : ""}`}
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
        {!found && !loading ? (
          <div className="px-3 py-[65px] text-center text-text-muted" data-testid="goto-empty">
            <b className="mb-[7px] block text-text">{unavailable ? t("nav:go_to.unavailable_title") : t("nav:go_to.empty_title")}</b>
            {unavailable ? t("nav:go_to.unavailable_body") : t("nav:go_to.empty_body")}
          </div>
        ) : !found && loading ? (
          <div className="px-3 py-[65px] text-center text-text-muted" data-testid="goto-loading">
            {t("nav:go_to.searching")}
          </div>
        ) : loading ? (
          <div className={styles.status} data-testid="goto-status">
            {t("nav:go_to.searching_more")}
          </div>
        ) : unavailable || partial ? (
          <div className={styles.status} data-testid="goto-status">
            {unavailable ? t("nav:go_to.unavailable_some") : t("nav:go_to.partial_note")}
          </div>
        ) : null}
      </div>

      <div aria-live="polite" className="sr-only" role="status">
        {announcement}
      </div>

      <div aria-live="polite" className="sr-only">
        {saved.announcement}
      </div>
      {saved.error && (
        <div role="alert" className={styles.status}>
          {t("nav:go_to.favorite_error")}
          <button type="button" className="text-brand underline" onClick={saved.retry}>
            {t("nav:go_to.retry")}
          </button>
        </div>
      )}
      {preference.failed && (
        <div className={styles.status} role="alert">
          {t("nav:go_to.shortcut_error")}
        </div>
      )}
      <div className={styles.footer}>
        <FooterKeys keys={editing ? [t("nav:go_to.key_shift"), "↑", "↓"] : ["↑", "↓"]} label={t("nav:go_to.footer_move")} />
        {!editing && <FooterKeys keys={["↵"]} label={t("nav:go_to.footer_open")} />}
        <FooterKeys keys={["Tab"]} label={t("nav:go_to.footer_switch_tab")} />
        <FooterKeys keys={["Esc"]} label={t(editing ? "nav:go_to.done" : "nav:go_to.footer_close")} />
        <button className={styles.optOut} disabled={preference.saving} onClick={preference.toggle} type="button">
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
