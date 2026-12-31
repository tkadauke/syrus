import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"

import "../spec/support/localBackend"
import "../spec/support/dockerProcess"

let health: () => Promise<boolean>
beforeEach(() => {
  vi.stubGlobal("fetch", async () => ({ ok: await health() }))
})

const lifecycle = await import("../electron/installer/backendLifecycle")

const deferred = () => {
  let resolve: (value: boolean) => void = () => {}
  const promise = new Promise<boolean>((done) => {
    resolve = done
  })
  return { promise, resolve }
}

describe("backend watchdog", () => {
  beforeEach(() => {
    vi.useFakeTimers()
  })

  afterEach(() => {
    lifecycle.stopWatchdog()
    vi.useRealTimers()
  })

  // The watchdog checked "busy" only when a tick began, then awaited a health
  // probe. A deliberate Stop that completed while that probe was in flight
  // marks the stack as intentionally down; the stale "healthy" answer then
  // flipped it back, and the next tick reported the stopped stack as a
  // "containers-down" outage over the "stopped" page.
  it("never lets a probe that started before a deliberate stop override it", async () => {
    const reports: Array<[boolean, string | null]> = []
    lifecycle.startWatchdog({ onHealthyChanged: (healthy, diagnosis) => reports.push([healthy, diagnosis]) })

    // Tick 1 starts while the stack is up; its probe is slow.
    const slowProbe = deferred()
    const probe = vi.fn(() => slowProbe.promise)
    health = probe
    await vi.advanceTimersToNextTimerAsync()

    expect(probe).toHaveBeenCalled()

    // The user stops the backend while that probe is still outstanding.
    expect(await lifecycle.stopBackend()).toBe(true)

    // The stale probe now answers "healthy" for the stack that was running.
    slowProbe.resolve(true)
    await vi.advanceTimersByTimeAsync(0)

    // Every later tick sees the stack down, as the user intended.
    health = async () => false
    await vi.advanceTimersToNextTimerAsync()
    await vi.advanceTimersToNextTimerAsync()

    expect(reports).toEqual([])
  })

  it("still reports a stack that goes down and comes back on its own", async () => {
    expect(await lifecycle.stopBackend()).toBe(true)
    health = async () => true
    expect(await lifecycle.startBackend()).toBe(true)
    const reports: Array<[boolean, string | null]> = []
    lifecycle.startWatchdog({ onHealthyChanged: (healthy, diagnosis) => reports.push([healthy, diagnosis]) })

    // The first tick catches up with the start.
    await vi.advanceTimersToNextTimerAsync()
    health = async () => false
    await vi.advanceTimersToNextTimerAsync()
    health = async () => true
    await vi.advanceTimersToNextTimerAsync()

    expect(reports).toEqual([
      [true, null],
      [false, "containers-down"],
      [true, null]
    ])
  })
})

// "Reset Test Setup…" checked backendBusy() before its confirmation dialog,
// which waits on the user indefinitely, and the wipe itself never took the
// lifecycle. A start or update confirmed meanwhile therefore ran under
// `compose down -v`, and one begun during the wipe recreated the stack it was
// deleting. The wipe is now a lifecycle action of its own.
describe("test-channel wipe", () => {
  beforeEach(() => {
    vi.useFakeTimers()
    vi.stubEnv("SYRUS_CHANNEL", "test")
  })

  afterEach(() => {
    vi.stubEnv("SYRUS_CHANNEL", "stable")
    vi.useRealTimers()
  })

  it("refuses while another lifecycle action is running, and holds the lifecycle while it wipes", async () => {
    const pending = deferred()
    const probing = deferred()
    health = () => {
      probing.resolve(true)
      return pending.promise
    }
    const starting = lifecycle.startBackend()
    await probing.promise
    expect(lifecycle.backendBusy()).toBe(true)

    await expect(lifecycle.wipeBackendStack()).rejects.toThrow(Error)

    pending.resolve(true)
    expect(await starting).toBe(true)

    health = async () => true
    const wiping = lifecycle.wipeBackendStack()
    expect(lifecycle.backendBusy()).toBe(true)
    expect(await lifecycle.startBackend()).toBe(false)
    await wiping
    expect(lifecycle.backendBusy()).toBe(false)
  })
})
