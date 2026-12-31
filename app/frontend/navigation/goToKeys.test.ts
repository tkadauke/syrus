import { afterEach, describe, expect, it } from "vitest"
import { destinationHref, setShortcutDisabled, shortcutDisabled, shouldOpenGoTo } from "./goToKeys"

function press(init: KeyboardEventInit, target?: HTMLElement) {
  const event = new KeyboardEvent("keydown", { key: "g", bubbles: true, cancelable: true, ...init })
  Object.defineProperty(event, "target", { value: target ?? document.body })
  return event
}

afterEach(() => {
  document.body.innerHTML = ""
  setShortcutDisabled(false)
})

describe("shouldOpenGoTo", () => {
  it("opens on a bare g", () => {
    expect(shouldOpenGoTo(press({}))).toBe(true)
  })

  it.each([
    ["modified", { ctrlKey: true }],
    ["meta", { metaKey: true }],
    ["alt", { altKey: true }],
    ["shifted", { shiftKey: true }],
    ["repeating", { repeat: true }],
    ["composing", { isComposing: true }],
    ["another key", { key: "h" }]
  ])("ignores %s presses", (_name, init) => {
    expect(shouldOpenGoTo(press(init))).toBe(false)
  })

  it("ignores text fields, editors, terminals and opted-out regions", () => {
    for (const html of [
      "<input id=t>",
      "<textarea id=t></textarea>",
      "<div id=t contenteditable=true></div>",
      "<div class=xterm><span id=t></span></div>",
      "<div class=cm-editor><span id=t></span></div>",
      "<div data-go-to-shortcut=off><button id=t></button></div>"
    ]) {
      document.body.innerHTML = html
      expect(shouldOpenGoTo(press({}, document.getElementById("t")!))).toBe(false)
    }
  })

  it("ignores presses while another modal dialog is open", () => {
    document.body.innerHTML = "<div role=dialog aria-modal=true></div>"
    expect(shouldOpenGoTo(press({}))).toBe(false)
  })

  it("honours the keyboard shortcut opt-out", () => {
    setShortcutDisabled(true)
    expect(shortcutDisabled()).toBe(true)
    expect(shouldOpenGoTo(press({}))).toBe(false)
    setShortcutDisabled(false)
    expect(shouldOpenGoTo(press({}))).toBe(true)
  })
})

describe("destinationHref", () => {
  it("keeps the route prefix and prefers the anchored deep link", () => {
    expect(destinationHref("/app-shell", { url: "/jobs/1" })).toBe("/app-shell/jobs/1")
    expect(destinationHref("/app-shell", { url: "/jobs/1", deepLink: "/jobs/1#comment-4" })).toBe("/app-shell/jobs/1#comment-4")
  })
})
