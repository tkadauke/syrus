// Keyboard guards and destination helpers for the Go to… dialog.

const OPT_OUT_KEY = "syrus:go-to:shortcut-disabled"

// Surfaces that own plain letter keys: terminals, code editors and anything
// that opts out explicitly with data-go-to-shortcut="off".
const OWNED_SURFACES = [
  ".xterm",
  ".cm-editor",
  ".monaco-editor",
  ".CodeMirror",
  "[role='textbox']",
  "[role='combobox']",
  "[role='listbox']",
  "[role='menu']",
  "[data-terminal]",
  "[data-go-to-shortcut='off']"
].join(",")

function isEditable(element: HTMLElement) {
  if (["INPUT", "TEXTAREA", "SELECT"].includes(element.tagName)) return true
  if (element.isContentEditable) return true
  const attr = element.getAttribute("contenteditable")
  return attr === "" || attr === "true" || attr === "plaintext-only"
}

export function shortcutDisabled(storage: Pick<Storage, "getItem"> | undefined = safeStorage()) {
  try {
    return storage?.getItem(OPT_OUT_KEY) === "1"
  } catch {
    // handled-error-expected: storage may be blocked; the shortcut then stays on.
    return false
  }
}

export function setShortcutDisabled(disabled: boolean, storage: Pick<Storage, "setItem" | "removeItem"> | undefined = safeStorage()) {
  try {
    if (disabled) storage?.setItem(OPT_OUT_KEY, "1")
    else storage?.removeItem(OPT_OUT_KEY)
  } catch {
    // handled-error-expected: storage may be blocked; the preference then lasts for this page only.
  }
}

function safeStorage() {
  try {
    return typeof window === "undefined" ? undefined : window.localStorage
  } catch {
    // handled-error-expected: accessing localStorage can throw when storage is blocked.
    return undefined
  }
}

// True only for an unmodified, non-repeating `g` that is not typed into a text
// field, composed through an IME, owned by a terminal/editor, or pressed while
// another modal dialog is open.
export function shouldOpenGoTo(event: KeyboardEvent, root: Document = document): boolean {
  if (event.defaultPrevented || event.isComposing || event.repeat || event.keyCode === 229) return false
  if (event.key !== "g" || event.ctrlKey || event.metaKey || event.altKey || event.shiftKey) return false
  const target = event.target instanceof HTMLElement ? event.target : null
  if (target && (isEditable(target) || target.closest(OWNED_SURFACES))) return false
  const active = root.activeElement instanceof HTMLElement ? root.activeElement : null
  if (active && (isEditable(active) || active.closest(OWNED_SURFACES))) return false
  if (root.querySelector("[aria-modal='true'], dialog[open]")) return false
  return !shortcutDisabled()
}

export function destinationHref(prefix: string, target: { url: string; deepLink?: string }) {
  return `${prefix}${target.deepLink ?? target.url}`
}
