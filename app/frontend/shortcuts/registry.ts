import type { Context } from "../actions/types"
import { modalOpen } from "../components/goto/shortcut"
import { canonicalCombo, matches, owned, reservedCombos, singleCharacter } from "./keyboard"
import { defaultShortcutPreferences, scopeOrder, type ShortcutBinding, type ShortcutDefinition, type ShortcutPreferences } from "./types"

export interface ShortcutOptions {
  description: string
  group: string
  allowWhileTyping?: boolean
  groupOrder?: number
}

export interface ShortcutRegistration extends ShortcutOptions {
  id: number
  keys: string
  definition?: ShortcutDefinition
}

export type Entry = {
  registration: ShortcutRegistration
  binding?: ShortcutBinding
  run: ShortcutBinding["run"] | null
  layer: number
}
type Layer = { id: number; parent: number; displayParent: boolean; invoker: Element | null }
export const emptyContext: Context = { account: 0, route: "", plugins: [], accessVersion: "", selection: [] }

// Explicit projection keeps callbacks, targets and DOM refs out of help.
export function describeShortcut(item: ShortcutDefinition): ShortcutDefinition {
  const { id, surface, scope, defaultCombo, label, aliases, icon, group, groupOrder, order, hint, contextual, plugin } = item
  return { id, surface, scope, defaultCombo, label, aliases, icon, group, groupOrder, order, hint, contextual, plugin }
}

export function catalogKey(item: ShortcutDefinition, combo = canonicalCombo(item.defaultCombo)) {
  return JSON.stringify([item.surface, item.scope, combo])
}

export function assertShortcutCatalog(items: readonly ShortcutDefinition[]) {
  const ids = new Set<string>()
  const keys = new Set<string>()
  for (const item of items) {
    const combo = canonicalCombo(item.defaultCombo)
    const key = catalogKey(item, combo)
    if (!item.id.trim() || ids.has(item.id) || keys.has(key)) throw new Error(`Ambiguous shortcut ${item.id} (${combo})`)
    if (reservedCombos.has(combo) && item.scope !== "global" && item.scope !== "dialog") throw new Error(`Reserved shortcut ${combo}`)
    ids.add(item.id)
    keys.add(key)
  }
}

export function byOrder(a: ShortcutDefinition, b: ShortcutDefinition) {
  return (a.groupOrder ?? 0) - (b.groupOrder ?? 0) || a.group.localeCompare(b.group) || (a.order ?? 0) - (b.order ?? 0) || a.id.localeCompare(b.id)
}

function applicable(entry: Entry, focus: Element | null, context: Context) {
  const binding = entry.binding
  if (!binding) return true
  if (binding.plugin && !context.plugins.includes(binding.plugin)) return false
  if (binding.root) return Boolean(binding.root.current?.isConnected && binding.root.current.contains(focus))
  return true
}

function rank(entry: Entry) {
  return scopeOrder.indexOf(entry.binding?.scope ?? "route")
}

function winner(entries: Entry[]) {
  const best = entries.sort((a, b) => rank(b) - rank(a) || b.registration.id - a.registration.id)[0]
  if (!best) return
  // Nested widgets may claim the same combo. Equal roots are ambiguous.
  const peers = entries.filter((entry) => entry.binding && rank(entry) === rank(best))
  if (!peers.length) return best
  const deepest = peers.filter(
    (entry) =>
      !peers.some((other) => {
        const root = entry.binding?.root?.current
        const nested = other.binding?.root?.current
        return nested && root !== nested && (!root || root.contains(nested))
      })
  )
  if (deepest.length === 1) return deepest[0]
  if (import.meta.env.MODE === "test") throw new Error(`Ambiguous shortcut ${best.registration.keys}`)
}

export class ShortcutRegistry {
  private entries = new Map<symbol, Entry[]>()
  private layers: Layer[] = []
  private listeners = new Set<() => void>()
  private snapshot: ShortcutRegistration[] = []
  private globals: ShortcutDefinition[] = []
  preferences: ShortcutPreferences = defaultShortcutPreferences
  context: () => Context = () => emptyContext

  subscribe = (listener: () => void) => {
    this.listeners.add(listener)
    return () => {
      this.listeners.delete(listener)
    }
  }
  pageBlocked = () => this.layers.length > 0 || modalOpen()
  active = () => this.snapshot
  global = () => this.globals

  set(key: symbol, entries: Entry[]) {
    this.entries.set(key, entries)
    this.refresh()
  }

  remove(key: symbol) {
    this.entries.delete(key)
    this.refresh()
  }

  push(layer: Layer) {
    // Child layout effects run before their parent on a simultaneous mount.
    const child = this.layers.findIndex((item) => item.parent === layer.id)
    this.layers.splice(child < 0 ? this.layers.length : child, 0, layer)
    this.refresh()
    return () => {
      this.layers = this.layers.filter((item) => item !== layer)
      this.refresh()
    }
  }

  private candidates(layer: number, focus: Element | null, context: Context) {
    return [...this.entries.values()].flat().filter((entry) => entry.layer === layer && applicable(entry, focus, context))
  }

  private enabled(entry: Entry, context: Context) {
    const binding = entry.binding
    if (!this.preferences.singleCharacter && singleCharacter(entry.registration.keys)) return false
    if (!binding) return true
    if (this.preferences.disabledIds.includes(binding.id) || binding.available === false) return false
    if (binding.target) {
      const target = context.focus ?? context.current
      if (!target || target.id !== binding.target.id || target.type !== binding.target.type || target.revision !== binding.target.revision) return false
    }
    return !binding.eligible || binding.eligible(context) === true
  }

  refresh = () => {
    const context = this.context()
    let focus = document.activeElement
    let index = this.layers.length - 1
    while (this.layers[index]?.displayParent) focus = this.layers[index--].invoker
    const active = this.candidates(this.layers[index]?.id ?? 0, focus, context)
    const groups = new Map<string, Entry[]>()
    for (const entry of active) {
      const key = canonicalCombo(entry.registration.keys)
      const group = groups.get(key) ?? []
      group.push(entry)
      groups.set(key, group)
    }
    const snapshot = [...groups.values()].flatMap((group) => {
      const entry = winner(group)
      return entry && this.enabled(entry, context) ? [entry.registration] : []
    })
    const globals = this.candidates(0, focus, context)
      .flatMap((entry) => (entry.binding?.scope === "global" && this.enabled(entry, context) ? [entry.registration.definition!] : []))
      .sort(byOrder)
    if (
      snapshot.length === this.snapshot.length &&
      snapshot.every((item, i) => this.snapshot[i] === item) &&
      globals.length === this.globals.length &&
      globals.every((item, i) => this.globals[i] === item)
    )
      return
    this.snapshot = snapshot
    this.globals = globals
    this.listeners.forEach((listener) => listener())
  }

  dispatch = (event: KeyboardEvent) => {
    const layer = this.layers.at(-1)?.id ?? 0
    if (!layer && modalOpen()) return
    const context = this.context()
    const focus = event.composedPath().find((node) => node instanceof Element) ?? document.activeElement
    const entry = winner(this.candidates(layer, focus, context).filter((item) => matches(event, item.registration.keys, !item.binding)))
    if (owned(event, !!entry?.registration.allowWhileTyping, !!entry && !entry.binding)) return
    if (!entry) {
      // Keep lower-layer keys away from legacy window listeners during migration.
      if (
        layer &&
        [...this.entries.values()].some((entries) => entries.some((item) => item.run && item.layer !== layer && matches(event, item.registration.keys, !item.binding)))
      ) {
        event.preventDefault()
        event.stopImmediatePropagation()
      }
      return
    }
    if (!entry.run) return
    // A local claim also shadows legacy bubble listeners when it cannot run.
    // Only a dispatch that actually runs should cancel the browser default.
    event.stopImmediatePropagation()
    if (event.repeat && !entry.binding?.movement) return
    if (!this.enabled(entry, context)) return
    event.preventDefault()
    entry.run(event, context)
  }
}
