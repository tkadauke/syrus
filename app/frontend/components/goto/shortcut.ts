import { useEffect } from "react"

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
  "[data-navigation-shortcuts='ignore']",
  ".CodeMirror",
  ".ace_editor",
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

/** Match the produced character. Shift can be needed for punctuation on some layouts. */
export function useGoToShortcut(onOpen: () => void, enabled: boolean, key = "g") {
  useEffect(() => {
    if (!enabled) return
    function onKeyDown(event: KeyboardEvent) {
      if (event.key !== key || event.repeat || event.isComposing || event.keyCode === 229 || event.defaultPrevented) return
      if (event.ctrlKey || event.metaKey || event.altKey || (key === "g" && event.shiftKey) || event.getModifierState("AltGraph")) return
      if (event.composedPath().some(shortcutOwnedBy) || shortcutOwnedBy(event.target) || shortcutOwnedBy(document.activeElement) || modalOpen()) return
      event.preventDefault()
      onOpen()
    }
    window.addEventListener("keydown", onKeyDown)
    return () => window.removeEventListener("keydown", onKeyDown)
  }, [enabled, key, onOpen])
}

export function favoriteSurface(open: boolean, target: EventTarget | null) {
  if (!open) return !shortcutOwnedBy(target) && !shortcutOwnedBy(document.activeElement) && !modalOpen()
  const modals = document.querySelectorAll(MODAL_SELECTOR)
  if (modals.length !== 1 || !(target instanceof Element) || !modals[0].contains(target)) return false
  const field = modals[0].querySelector("[data-goto-field]")
  return Boolean(field && [target, document.activeElement].every((element) => element === field || !shortcutOwnedBy(element)))
}

/** Shift produces different symbols across layouts. Only the physical number row binds. */
export function favoritePosition(event: KeyboardEvent, open: boolean) {
  if (event.repeat || event.defaultPrevented || event.isComposing || event.keyCode === 229 || event.key === "Dead" || event.key === "Process") return
  if (!event.ctrlKey || !event.shiftKey || event.altKey || event.metaKey || event.getModifierState("AltGraph")) return
  const digit = /^Digit([1-9])$/.exec(event.code)?.[1]
  if (!digit || !favoriteSurface(open, event.target) || event.composedPath().some((node) => node !== event.target && shortcutOwnedBy(node))) return
  return Number(digit)
}
