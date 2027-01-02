import { shortcutOwnedBy } from "../components/goto/shortcut"

export function applePlatform(platform = navigator.platform) {
  return /mac|iphone|ipad|ipod/i.test(platform)
}

export function tokens(combo: string) {
  const normalized = combo.toLowerCase().replace(/\s/g, "")
  if (normalized.endsWith("+")) return [...normalized.slice(0, -1).split("+").filter(Boolean), "+"]
  return normalized.split("+")
}

export function canonicalCombo(combo: string) {
  const parts = tokens(combo)
  const key = parts.pop()!
  const mods = parts.map((part) => (part === "mod" ? (applePlatform() ? "meta" : "ctrl") : part))
  if (!key || mods.some((mod) => !["ctrl", "meta", "alt", "shift"].includes(mod)) || new Set(mods).size !== mods.length) {
    throw new TypeError(`Invalid shortcut ${combo}`)
  }
  // Shift can be intrinsic to a symbol on the current keyboard layout.
  const canonical = /^[^\p{L}\p{N}]$/u.test(key) ? mods.filter((mod) => mod !== "shift") : mods
  return [...canonical.sort(), key].join("+")
}

export const reservedCombos = new Set(["g", ">", "?", "c", "shift+c", "shift+j", "shift+e"])

export function singleCharacter(combo: string) {
  const parts = tokens(combo)
  return parts.pop()?.length === 1 && parts.every((part) => part === "shift")
}

export function matches(event: KeyboardEvent, combo: string, legacy: boolean) {
  const mods = tokens(combo)
  const key = mods.pop()!
  const mod = mods.includes("mod")
  // Legacy callers on hosts without platform information historically accept either.
  const command = applePlatform() || (legacy && !navigator.platform && event.metaKey)
  if (event.ctrlKey !== (mods.includes("ctrl") || (mod && !command))) return false
  if (event.metaKey !== (mods.includes("meta") || (mod && command))) return false
  if (event.altKey !== mods.includes("alt")) return false
  if (event.shiftKey !== mods.includes("shift") && !(event.shiftKey && /^[^\p{L}\p{N}]$/u.test(key))) return false
  if (/^digit[1-9]$/.test(key)) return event.code.toLowerCase() === key
  if (event.altKey && /^[a-z]$/.test(key) && /^Key[A-Z]$/.test(event.code)) return event.code.toLowerCase() === "key" + key
  return (event.key === " " ? "space" : event.key.toLowerCase()) === key
}

const embedded = [
  "iframe",
  "object",
  "embed",
  ".CodeMirror",
  ".ace_editor",
  ".xterm",
  ".cm-editor",
  ".monaco-editor",
  ".ProseMirror",
  "[data-shortcuts='off']",
  "[data-navigation-shortcuts='ignore']",
  "[data-goto-shortcut='off']"
].join(",")
const controls = "button, a[href], summary, select, [role=button], [role=link], [role=slider], [role=menuitem], [role=checkbox], [role=radio], [role=switch]"

export function owned(event: KeyboardEvent, allowWhileTyping: boolean, legacy: boolean) {
  if (event.defaultPrevented || event.isComposing || event.keyCode === 229 || ["Dead", "Process", "Unidentified"].includes(event.key)) return true
  if (event.getModifierState("AltGraph") || window.getSelection()?.isCollapsed === false) return true
  return [...event.composedPath(), document.activeElement].some((node) => {
    if (!(node instanceof Element)) return false
    if (node.closest(embedded)) return true
    if (node.closest(controls) && event.key !== "Escape" && (!legacy || (event.target instanceof Element && ["Enter", " "].includes(event.key)))) return true
    return !allowWhileTyping && shortcutOwnedBy(node)
  })
}
