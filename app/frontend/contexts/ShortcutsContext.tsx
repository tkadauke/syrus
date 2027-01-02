import { ShortcutFocusProvider } from "../shortcuts/focus"
import { createContext, useContext, useLayoutEffect, useRef, useState, useSyncExternalStore, type ComponentType, type ReactNode } from "react"
import { useActionContext } from "../actions/ActionScope"
import { emptyContext, describeShortcut, assertShortcutCatalog, byOrder, ShortcutRegistry, type Entry, type ShortcutOptions } from "../shortcuts/registry"
import { defaultShortcutPreferences, type ShortcutBinding, type ShortcutPreferences } from "../shortcuts/types"

export type { ShortcutOptions, ShortcutRegistration } from "../shortcuts/registry"

const ShortcutsContext = createContext<ShortcutRegistry | null>(null)
const ShortcutLayerContext = createContext(0)
const inactive = new ShortcutRegistry()
let nextRegistrationId = 0
let nextLayerId = 1

export type ShortcutPreferencesView = ComponentType<{ onBack: () => void }>
const Preferences = createContext(defaultShortcutPreferences)
const PreferencesView = createContext<ShortcutPreferencesView | undefined>(undefined)
export const useShortcutPreferences = () => useContext(Preferences)
export function ShortcutPreferencesSlot({ onBack }: { onBack: () => void }) {
  const View = useContext(PreferencesView)
  return View ? <View onBack={onBack} /> : null
}

export function ShortcutsProvider({
  children,
  preferences,
  preferencesView
}: {
  children: ReactNode
  preferences?: Partial<ShortcutPreferences>
  preferencesView?: ShortcutPreferencesView
}) {
  const actions = useActionContext()
  const [registry] = useState(() => new ShortcutRegistry())
  const settings = { ...defaultShortcutPreferences, ...preferences }
  const serialized = JSON.stringify(settings)
  useLayoutEffect(() => {
    registry.preferences = JSON.parse(serialized)
    registry.context = actions ? () => actions.snapshot() : () => emptyContext
    registry.refresh()
    const unsubscribe = actions?.subscribe(registry.refresh)
    return () => {
      unsubscribe?.()
    }
  }, [actions, registry, serialized])

  useLayoutEffect(() => {
    window.addEventListener("keydown", registry.dispatch, true)
    document.addEventListener("focusin", registry.refresh)
    document.addEventListener("focusout", registry.refresh)
    return () => {
      window.removeEventListener("keydown", registry.dispatch, true)
      document.removeEventListener("focusin", registry.refresh)
      document.removeEventListener("focusout", registry.refresh)
    }
  }, [registry])

  return (
    <ShortcutsContext.Provider value={registry}>
      <Preferences.Provider value={settings}>
        <PreferencesView.Provider value={preferencesView}>
          <ShortcutFocusProvider>{children}</ShortcutFocusProvider>
        </PreferencesView.Provider>
      </Preferences.Provider>
    </ShortcutsContext.Provider>
  )
}

export function InactiveShortcutsProvider({ children }: { children: ReactNode }) {
  return <ShortcutsContext.Provider value={inactive}>{children}</ShortcutsContext.Provider>
}

function useShortcutsContext() {
  const context = useContext(ShortcutsContext)
  if (!context) throw new Error("useShortcut must be used within a ShortcutsProvider")
  return context
}

type ShortcutHandler = (event: KeyboardEvent) => void

type Legacy = { keys: string; handler: ShortcutHandler | null; options: ShortcutOptions }

export function useOptionalShortcut(keys: string, handler: ShortcutHandler, options: ShortcutOptions) {
  useBindings(useContext(ShortcutsContext) ?? inactive, [], { keys, handler, options })
}

export function useShortcut(binding: ShortcutBinding): void
export function useShortcut(keys: string, handler: ShortcutHandler, options: ShortcutOptions): void
export function useShortcut(...args: [ShortcutBinding] | [string, ShortcutHandler, ShortcutOptions]) {
  const legacy = args.length === 3 ? { keys: args[0], handler: args[1], options: args[2] } : undefined
  useBindings(useShortcutsContext(), args.length === 1 ? args : [], legacy)
}

export function useShortcutBindings(bindings: readonly ShortcutBinding[]) {
  useBindings(useShortcutsContext(), bindings)
}

// Publish one atomic set, including when a list of visible tabs changes length.
function useBindings(registry: ShortcutRegistry, bindings: readonly ShortcutBinding[], legacy?: Legacy) {
  const layer = useContext(ShortcutLayerContext)
  const [key] = useState(() => Symbol())
  const previous = useRef<{ signature: string; entries: Entry[] } | null>(null)
  useLayoutEffect(
    () => () => {
      previous.current = null
      if (registry !== inactive) registry.remove(key)
    },
    [registry, key]
  )
  useLayoutEffect(() => {
    if (registry === inactive) return
    const signature = JSON.stringify([layer, legacy?.keys, legacy?.options, bindings.map(describeShortcut)])
    const prior = previous.current
    if (prior?.signature === signature) {
      prior.entries.forEach((entry, i) => {
        entry.binding = bindings[i]
        entry.run = legacy ? legacy.handler : bindings[i].run
        if (entry.binding) {
          entry.registration.allowWhileTyping = entry.binding.allowWhileTyping
        }
      })
      // Eligibility can close over changing data even if the labels are stable.
      if (!legacy) registry.refresh()
      return
    }
    assertShortcutCatalog(bindings)
    const entries: Entry[] = bindings.map((binding) => ({
      layer,
      binding,
      run: binding.run,
      registration: {
        id: nextRegistrationId++,
        keys: binding.defaultCombo.toLowerCase(),
        description: binding.label,
        group: binding.group,
        groupOrder: binding.groupOrder,
        allowWhileTyping: binding.allowWhileTyping,
        definition: describeShortcut(binding)
      }
    }))
    if (legacy)
      entries.push({
        layer,
        run: legacy.handler,
        registration: { ...legacy.options, id: nextRegistrationId++, keys: legacy.keys.toLowerCase() }
      })
    previous.current = { signature, entries }
    registry.set(key, entries)
  })
}

export function useShortcutBinding(binding: ShortcutBinding) {
  useShortcutBindings([binding])
}

// Advertise a shortcut owned by a separate listener without consuming its events.
export function useShortcutHint(keys: string, enabled: boolean, options: ShortcutOptions): void {
  useBindings(useContext(ShortcutsContext) ?? inactive, [], enabled ? { keys, handler: null, options } : undefined)
}

export interface ShortcutLayerOptions {
  displayShortcutsFromParent?: boolean
}

export function ShortcutLayer({ children, displayShortcutsFromParent = false }: { children: ReactNode } & ShortcutLayerOptions) {
  const context = useContext(ShortcutsContext)
  const parent = useContext(ShortcutLayerContext)
  const [id] = useState(() => nextLayerId++)
  const [invoker] = useState(() => document.activeElement)
  useLayoutEffect(() => {
    if (!context || context === inactive) return
    return context.push({ id, parent, displayParent: displayShortcutsFromParent, invoker })
  }, [context, id, parent, displayShortcutsFromParent, invoker])
  return <ShortcutLayerContext.Provider value={id}>{children}</ShortcutLayerContext.Provider>
}

// Legacy shell listeners check at keydown time, including layers with no bindings.
export function usePageShortcutsBlocked() {
  return useShortcutsContext().pageBlocked
}

export function useActiveShortcuts() {
  const registry = useShortcutsContext()
  return useSyncExternalStore(registry.subscribe, registry.active, registry.active)
}

export function useParentShortcuts() {
  return useActiveShortcuts()
    .flatMap((item) => (item.definition && item.definition.scope !== "global" ? [item.definition] : []))
    .sort(byOrder)
}

export function useGlobalShortcuts() {
  const registry = useShortcutsContext()
  return useSyncExternalStore(registry.subscribe, registry.global, registry.global)
}
