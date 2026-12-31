import { useEffect, useSyncExternalStore } from "react"

const STORAGE_KEY = "syrus.goto.shortcut"
const EVENT = "syrus:goto-shortcut"

export function goToShortcutEnabled() {
  try {
    return window.localStorage.getItem(STORAGE_KEY) !== "off"
  } catch {
    // handled-error-expected: Storage may be blocked; the shortcut then stays on by default.
    return true
  }
}

export function setGoToShortcutEnabled(enabled: boolean) {
  try {
    if (enabled) window.localStorage.removeItem(STORAGE_KEY)
    else window.localStorage.setItem(STORAGE_KEY, "off")
  } catch {
    // handled-error-expected: Storage may be blocked; the preference then lasts for this page only.
  }
  window.dispatchEvent(new Event(EVENT))
}

export function useGoToShortcutEnabled() {
  return useSyncExternalStore(
    (listener) => {
      window.addEventListener(EVENT, listener)
      window.addEventListener("storage", listener)
      return () => {
        window.removeEventListener(EVENT, listener)
        window.removeEventListener("storage", listener)
      }
    },
    goToShortcutEnabled,
    () => true
  )
}

// Surfaces that own their keyboard: text entry, IME composition, terminals and
// code editors. `data-goto-shortcut="off"` lets any surface opt itself out.
const OWNED_SELECTOR = [
  "input",
  "textarea",
  "select",
  "[contenteditable]:not([contenteditable='false'])",
  "[role='textbox']",
  "[role='combobox']",
  "[role='searchbox']",
  ".xterm",
  ".cm-editor",
  ".monaco-editor",
  ".ProseMirror",
  "[data-goto-shortcut='off']"
].join(",")

const MODAL_SELECTOR = "[aria-modal='true'], dialog[open]"

export function shortcutOwnedBy(target: EventTarget | null) {
  return target instanceof Element && Boolean(target.closest(OWNED_SELECTOR))
}

export function modalOpen() {
  return Boolean(document.querySelector(MODAL_SELECTOR))
}

/** Opens on an unmodified `g` outside typing, IME, terminals, editors, modals and key repeats. */
export function useGoToShortcut(onOpen: () => void, enabled: boolean) {
  useEffect(() => {
    if (!enabled) return
    function onKeyDown(event: KeyboardEvent) {
      if (event.key !== "g" || event.repeat || event.isComposing || event.defaultPrevented) return
      if (event.ctrlKey || event.metaKey || event.altKey || event.shiftKey) return
      if (shortcutOwnedBy(event.target) || shortcutOwnedBy(document.activeElement) || modalOpen()) return
      event.preventDefault()
      onOpen()
    }
    window.addEventListener("keydown", onKeyDown)
    return () => window.removeEventListener("keydown", onKeyDown)
  }, [enabled, onOpen])
}

/** Only the quick navigation field accepts digit shortcuts while typing. */
export function favoritePosition(event: KeyboardEvent, open: boolean) {
  if (event.repeat || event.defaultPrevented || event.isComposing || !event.ctrlKey || !event.shiftKey || event.altKey || event.metaKey) return
  const digit = /^Digit([1-9])$/.exec(event.code)?.[1]
  if (!digit) return
  if (open) {
    if (!(event.target instanceof HTMLInputElement && event.target.hasAttribute("data-goto-field"))) return
  } else if (shortcutOwnedBy(event.target) || shortcutOwnedBy(document.activeElement) || modalOpen()) return
  return Number(digit)
}
