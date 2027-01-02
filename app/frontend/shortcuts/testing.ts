import type { ShortcutBinding } from "./types"

export function fixtureShortcut(overrides: Partial<ShortcutBinding> = {}): ShortcutBinding {
  return {
    id: "library.open",
    surface: "Library",
    icon: () => null,
    label: "Open book",
    aliases: ["read"],
    group: "Books",
    scope: "route",
    defaultCombo: "o",
    run: () => {},
    ...overrides
  }
}
