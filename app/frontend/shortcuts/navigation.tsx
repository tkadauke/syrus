import { useLayoutEffect, useRef, useState, type MutableRefObject } from "react"
import { useShortcutBindings, useShortcutPreferences } from "../contexts/ShortcutsContext"
import type { ShortcutBinding, ShortcutDefinition, ShortcutRoot } from "./types"

type Metadata = Omit<ShortcutDefinition, "defaultCombo">
type Tab = { id: string; hidden?: boolean; disabled?: boolean; accessible?: boolean }

export function visibleTabs<T extends Tab>(tabs: readonly T[], ready = true) {
  return (ready ? tabs : [])
    .filter((tab) => !tab.hidden && !tab.disabled && tab.accessible !== false)
    .map((tab, index) => ({ tab, key: index < 9 ? String(index + 1) : undefined }))
}

export function cycleTab<T extends Tab>(tabs: readonly T[], current: string, step: 1 | -1) {
  const index = tabs.findIndex((tab) => tab.id === current)
  return index < 0 ? undefined : tabs[(index + step + tabs.length) % tabs.length]
}

export function useVisibleTabs<T extends Tab>(options: {
  tabs: readonly T[]
  current: string
  ready: boolean
  select(tab: T): void
  describe(tab: T): Metadata
  previous: Metadata
  next: Metadata
  root?: ShortcutRoot
}) {
  const { tabs, ready, current, root, select, describe } = options
  const visible = visibleTabs(tabs, ready)
  const ordered = visible.map((item) => item.tab)
  const bindings: ShortcutBinding[] = visible.flatMap(({ tab, key }, order) =>
    key ? [{ ...describe(tab), order, root, defaultCombo: key, run: () => select(tab) }] : []
  )
  for (const step of [-1, 1] as const) {
    const tab = cycleTab(ordered, current, step)
    if (tab && tab.id !== current)
      bindings.push({
        ...(step === 1 ? options.next : options.previous),
        root,
        defaultCombo: step === 1 ? "]" : "[",
        movement: true,
        run: () => select(tab)
      })
  }
  useShortcutBindings(bindings)
  return visible
}

export const collectionKeys = {
  next: "j",
  previous: "k",
  first: "home",
  last: "end",
  open: "enter",
  openNewTab: "mod+enter",
  preview: "space",
  toggle: "x",
  extend: "shift+x",
  unwind: "escape",
  filter: "f",
  clearFilters: "shift+f",
  view: "v",
  sort: "s",
  edit: "e",
  menu: "."
} as const

type Movement = "next" | "previous" | "first" | "last"
type Operation = Exclude<keyof typeof collectionKeys, Movement>
type Description = Omit<Metadata, "scope"> & { combo?: string }
type Operations = Partial<
  Record<
    Operation,
    Description & {
      run(id: string, anchor: string): void
      available?(id: string): boolean
    }
  >
>

export function useShortcutCollection(options: {
  root: ShortcutRoot
  ids: readonly string[]
  movement: Record<Movement, Description>
  operations?: Operations
  memory?: MutableRefObject<string | null>
  reveal?(id: string): void
}) {
  const { root, ids, operations, memory, reveal } = options
  const rows = useRef(new Map<string, HTMLElement>())
  const anchor = useRef<string | null>(null)
  const [current, setCurrent] = useState(memory?.current ?? null)
  const [keyboard, setKeyboard] = useState(false)
  const preferences = useShortcutPreferences()
  const active = current && ids.includes(current) ? current : ids[0]
  const pending = useRef(memory?.current ?? null)

  function remember(id: string) {
    setCurrent(id)
    if (memory) memory.current = id
    if (pending.current !== id) pending.current = null
  }

  function focus(id: string) {
    if (!ids.includes(id)) return
    remember(id)
    pending.current = id
    reveal?.(id)
    restore()
  }

  function restore() {
    const id = pending.current
    const node = id && rows.current.get(id)
    if (!node || !node.isConnected || !ids.includes(id)) return
    pending.current = null
    if (node === document.activeElement) return
    node.focus({ preventScroll: true })
    node.scrollIntoView?.({ block: "nearest" })
  }

  useLayoutEffect(() => {
    restore()
  })
  useLayoutEffect(() => {
    const cancelOutside = (event: Event) => {
      if (pending.current && (!root.current || !event.composedPath().includes(root.current))) pending.current = null
    }
    const pointer = (event: PointerEvent) => {
      setKeyboard(false)
      cancelOutside(event)
    }
    document.addEventListener("focusin", cancelOutside, true)
    window.addEventListener("pointerdown", pointer, true)
    return () => {
      document.removeEventListener("focusin", cancelOutside, true)
      window.removeEventListener("pointerdown", pointer, true)
    }
  }, [root])

  const index = ids.indexOf(active)
  const positions = { next: Math.min(index + 1, ids.length - 1), previous: Math.max(index - 1, 0), first: 0, last: ids.length - 1 }
  const bindings: ShortcutBinding[] = (Object.keys(positions) as Movement[]).map((name) => {
    const description = options.movement[name]
    return {
      ...description,
      scope: "collection",
      root,
      movement: true,
      available: ids.length > 0,
      defaultCombo: description.combo ?? collectionKeys[name],
      run: () => {
        setKeyboard(true)
        focus(ids[positions[name]])
      }
    }
  })
  for (const name of Object.keys(operations ?? {}) as Operation[]) {
    const operation = operations?.[name]
    if (!operation) continue
    bindings.push({
      ...operation,
      scope: "collection",
      root,
      defaultCombo: operation.combo ?? collectionKeys[name],
      available: !!active && (operation.available?.(active) ?? true),
      run: () => {
        setKeyboard(true)
        if (name === "toggle") anchor.current = active
        operation.run(active, anchor.current && ids.includes(anchor.current) ? anchor.current : active)
      }
    })
  }
  useShortcutBindings(bindings)
  return {
    active,
    focus,
    showHints: keyboard && preferences.hints,
    hints: keyboard && preferences.hints ? bindings.filter((item) => item.available) : [],
    rowProps: (id: string) => ({
      tabIndex: id === active ? 0 : -1,
      className: "focus-visible:outline-2 focus-visible:outline-brand",
      ref: (node: HTMLElement | null) => {
        if (node) rows.current.set(id, node)
        else {
          if (rows.current.get(id) === document.activeElement) pending.current = id
          rows.current.delete(id)
        }
      },
      onFocus: () => remember(id)
    })
  }
}

export function ShortcutSelectionStatus({ message }: { message: string }) {
  return (
    <span className="sr-only" role="status">
      {message}
    </span>
  )
}
