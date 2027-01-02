import { useShortcutPreferences } from "../contexts/ShortcutsContext"
import { applePlatform, singleCharacter, tokens } from "./keyboard"
import type { ShortcutDefinition } from "./types"

export function shortcutTokens(combo: string) {
  const apple = applePlatform()
  const labels: Record<string, string> = {
    mod: apple ? "⌘" : "Ctrl",
    alt: apple ? "⌥" : "Alt",
    escape: "Esc",
    arrowup: "↑",
    arrowdown: "↓",
    arrowleft: "←",
    arrowright: "→"
  }
  return tokens(combo).map((key) => labels[key] ?? (key.charAt(0).toUpperCase() + key.slice(1)).replace(/^Digit(\d)$/, "$1"))
}

export function useShortcutHint(item: ShortcutDefinition) {
  const preferences = useShortcutPreferences()
  const enabled = !preferences.disabledIds.includes(item.id) && (preferences.singleCharacter || !singleCharacter(item.defaultCombo))
  const names: Record<string, string> = {
    mod: applePlatform() ? "Meta" : "Control",
    ctrl: "Control",
    meta: "Meta",
    shift: "Shift",
    alt: "Alt",
    space: "Space",
    enter: "Enter",
    escape: "Escape",
    arrowup: "ArrowUp",
    arrowdown: "ArrowDown",
    arrowleft: "ArrowLeft",
    arrowright: "ArrowRight"
  }
  const aria = tokens(item.defaultCombo)
    .map((key) => names[key] ?? key.replace(/^digit(\d)$/, "$1"))
    .join("+")
  const hint = enabled && preferences.hints ? (item.hint ?? shortcutTokens(item.defaultCombo).join(" + ")) : undefined
  return { title: hint ? `${item.label} (${hint})` : item.label, "aria-keyshortcuts": enabled ? aria : undefined, hint }
}

export function ShortcutKeycap({ item, incidental = false }: { item: ShortcutDefinition; incidental?: boolean }) {
  const { hint } = useShortcutHint(item)
  if (incidental && !hint) return null
  const keycap = "inline-flex h-[21px] min-w-[21px] items-center justify-center rounded-[5px] border border-border bg-surface px-[5px] text-xs text-text-muted"
  return <kbd className={keycap}>{item.hint ?? shortcutTokens(item.defaultCombo).join(" + ")}</kbd>
}

export function ShortcutHintStrip({ items }: { items: readonly ShortcutDefinition[] }) {
  const preferences = useShortcutPreferences()
  if (!preferences.hints) return null
  const visible = items.filter((item) => !preferences.disabledIds.includes(item.id) && (preferences.singleCharacter || !singleCharacter(item.defaultCombo)))
  if (!visible.length) return null
  return (
    <div className="flex flex-wrap gap-3 text-xs text-text-muted">
      {visible.map((item) => (
        <span key={item.id}>
          <ShortcutKeycap item={item} incidental /> {item.label}
        </span>
      ))}
    </div>
  )
}
