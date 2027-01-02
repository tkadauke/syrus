import { createContext, useContext, useLayoutEffect, useRef, useState, useSyncExternalStore, type ReactNode } from "react"
import type { Target } from "../actions/types"
import type { ShortcutRoot } from "./types"

export type CopyTarget = { target: Target; reference?: string; permalink?: string; code?: string }
export type ContextualMenu = { target: Target; open(): void }
type Owner = { root?: ShortcutRoot; copy?: CopyTarget; menu?: ContextualMenu }

function createFocusStore() {
  const owners = new Set<Owner>()
  const regions = new Set<ShortcutRoot>()
  const listeners = new Set<() => void>()
  let snapshot: Owner = {}
  function refresh() {
    const matches = [...owners].filter((owner) => !owner.root || owner.root.current?.contains(document.activeElement))
    const closest = matches.reduce<HTMLElement | null>(
      (node, owner) => (owner.root?.current && (!node || node.contains(owner.root.current)) ? owner.root.current : node),
      null
    )
    snapshot = Object.assign({}, ...matches.filter((owner) => (owner.root?.current ?? null) === closest))
    listeners.forEach((listener) => listener())
  }
  return {
    refresh,
    subscribe(listener: () => void) {
      listeners.add(listener)
      return () => {
        listeners.delete(listener)
      }
    },
    read: () => snapshot,
    publish(owner: Owner) {
      owners.add(owner)
      refresh()
      return () => {
        owners.delete(owner)
        refresh()
      }
    },
    region(root: ShortcutRoot) {
      regions.add(root)
      return () => {
        regions.delete(root)
      }
    },
    cycle(step: -1 | 1) {
      const nodes = [...regions]
        .flatMap(({ current }) =>
          current?.isConnected &&
          !current.closest("[hidden],[inert],[aria-hidden=true],:disabled") &&
          current.checkVisibility?.({ visibilityProperty: true }) !== false
            ? [current]
            : []
        )
        .sort((a, b) => (a.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING ? -1 : 1))
      const index = nodes.findIndex((node) => node.contains(document.activeElement))
      nodes[index < 0 ? (step === 1 ? 0 : nodes.length - 1) : (index + step + nodes.length) % nodes.length]?.focus()
    }
  }
}

const Focus = createContext<ReturnType<typeof createFocusStore> | null>(null)
export function ShortcutFocusProvider({ children }: { children: ReactNode }) {
  const [store] = useState(createFocusStore)
  useLayoutEffect(() => {
    document.addEventListener("focusin", store.refresh)
    document.addEventListener("focusout", store.refresh)
    return () => {
      document.removeEventListener("focusin", store.refresh)
      document.removeEventListener("focusout", store.refresh)
    }
  }, [store])
  return <Focus.Provider value={store}>{children}</Focus.Provider>
}

export function useShortcutRegion(root: ShortcutRoot) {
  const store = useContext(Focus)
  useLayoutEffect(() => store?.region(root), [root, store])
}

export function useRegionCycle() {
  return useContext(Focus)?.cycle
}

export function useCopyTarget(copy: CopyTarget, root?: ShortcutRoot) {
  const store = useContext(Focus)
  const serialized = JSON.stringify(copy)
  useLayoutEffect(() => store?.publish({ root, copy: JSON.parse(serialized) }), [serialized, store, root])
}

export function useContextualMenu(menu: ContextualMenu, root?: ShortcutRoot) {
  const store = useContext(Focus)
  const latest = useRef(menu)
  useLayoutEffect(() => {
    latest.current = menu
  })
  const serialized = JSON.stringify(menu.target)
  useLayoutEffect(() => store?.publish({ root, menu: { target: JSON.parse(serialized), open: () => latest.current.open() } }), [serialized, store, root])
}

const empty = createFocusStore()
export function useShortcutFocus() {
  const store = useContext(Focus) ?? empty
  return useSyncExternalStore(store.subscribe, store.read, store.read)
}
