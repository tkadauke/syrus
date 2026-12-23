import { readFileSync } from "node:fs"
import { beforeAll, beforeEach, describe, expect, it, vi } from "vitest"

const source = readFileSync("app/services/preview_session/bootstrap.js", "utf-8")

type Listener = (event: Record<string, unknown>) => void

// Runs the real bootstrap in jsdom with a fake parent frame and Navigation API.
function boot() {
  const listeners: Listener[] = []
  const hostPost = vi.fn()
  Object.defineProperty(window, "parent", { value: { postMessage: hostPost }, configurable: true })
  Object.defineProperty(window, "navigation", {
    value: { addEventListener: (_type: string, listener: Listener) => listeners.push(listener) },
    configurable: true
  })
  new Function(source).call(window)
  return { fire: (event: Record<string, unknown>) => listeners.forEach((l) => l(event)), hostPost }
}

function navEvent(url: string, extra: Record<string, unknown> = {}) {
  return { navigationType: "push", cancelable: true, destination: { url }, preventDefault: vi.fn(), ...extra }
}

describe("preview bootstrap self-navigation", () => {
  // The bootstrap guards against double injection, so it runs once per window.
  let ctx: ReturnType<typeof boot>
  beforeAll(() => {
    ctx = boot()
  })
  beforeEach(() => ctx.hostPost.mockClear())

  it("cancels external navigation and asks chrome for a navigate grant", () => {
    const event = navEvent("https://attacker.example/steal")
    ctx.fire(event)
    expect(event.preventDefault).toHaveBeenCalled()
    expect(ctx.hostPost).toHaveBeenCalledTimes(1)
    const [message] = ctx.hostPost.mock.calls[0]
    expect(message).toMatchObject({ source: "syrus-preview", type: "request", capability: "navigate", params: { url: "https://attacker.example/steal" } })
  })

  it("leaves same-origin, traverse and non-cancelable navigations alone", () => {
    for (const event of [
      navEvent(`${location.origin}/other.html`),
      navEvent("https://attacker.example/", { navigationType: "traverse" }),
      navEvent("https://attacker.example/", { cancelable: false })
    ]) {
      ctx.fire(event)
      expect(event.preventDefault).not.toHaveBeenCalled()
    }
    expect(ctx.hostPost).not.toHaveBeenCalled()
  })
})
