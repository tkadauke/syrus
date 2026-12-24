import { act, fireEvent, render, screen } from "@testing-library/react"
import { afterEach, describe, expect, it, vi } from "vitest"
import { ChunkWarmupQueue, SLOW_CHUNK_DEMAND_THRESHOLD_MS, type ChunkWarmupEnvironment } from "../lib/chunkWarmup"

const queueRef: { current: ChunkWarmupQueue } = { current: undefined as unknown as ChunkWarmupQueue }
vi.mock("../lib/chunkWarmup", async (importOriginal) => {
  const original = await importOriginal<typeof import("../lib/chunkWarmup")>()
  return {
    ...original,
    get chunkWarmup() {
      return queueRef.current
    }
  }
})

const { SlowChunkOverlay } = await import("./SlowChunkOverlay")

function setup() {
  const state = { now: 0 }
  let timers: Array<{ at: number; callback: () => void }> = []
  const environment: ChunkWarmupEnvironment = {
    scheduleIdle: () => undefined,
    isHidden: () => false,
    onVisible: () => undefined,
    connection: () => undefined,
    isAutomated: () => false,
    scheduleAfter: (callback, delayMs) => timers.push({ at: state.now + delayMs, callback }),
    now: () => state.now
  }
  queueRef.current = new ChunkWarmupQueue(environment)
  return {
    queue: queueRef.current,
    advance(ms: number) {
      state.now += ms
      const due = timers.filter((timer) => timer.at <= state.now)
      timers = timers.filter((timer) => !due.includes(timer))
      act(() => due.forEach((timer) => timer.callback()))
    }
  }
}

function defer() {
  let resolve!: (value?: unknown) => void
  let reject!: (error: unknown) => void
  const promise = new Promise<unknown>((res, rej) => {
    resolve = res
    reject = rej
  })
  return { promise, resolve, reject }
}

afterEach(() => {
  delete window.SyrusStartupDiagnostics
  vi.unstubAllGlobals()
})

describe("SlowChunkOverlay", () => {
  it("shows nothing before the threshold and an accessible blocking dialog after it", async () => {
    const { queue, advance } = setup()
    const gate = defer()
    render(<SlowChunkOverlay />)
    act(() => {
      void queue.register("x", () => gate.promise, { priority: 1 })()
    })
    advance(SLOW_CHUNK_DEMAND_THRESHOLD_MS - 1)
    expect(screen.queryByRole("dialog")).toBeNull()
    advance(1)
    const dialog = screen.getByRole("dialog")
    expect(dialog).toHaveAttribute("aria-modal", "true")
    expect(dialog).toHaveAttribute("aria-labelledby")
    expect(dialog.parentElement).toHaveAttribute("data-html2canvas-ignore")
    expect(screen.getByTestId("slow-chunk-overlay")).toHaveAttribute("aria-describedby")
    // Focus moves into the dialog; Tab and Escape cannot escape or dismiss it.
    expect(dialog.contains(document.activeElement)).toBe(true)
    fireEvent.keyDown(document, { key: "Tab" })
    fireEvent.keyDown(document, { key: "Escape" })
    expect(screen.getByRole("dialog")).toBeInTheDocument()
    expect(screen.getByTestId("slow-chunk-spinner")).toBeInTheDocument()
    const bar = screen.getByRole("progressbar")
    expect(bar).not.toHaveAttribute("aria-valuenow")
    await act(async () => gate.resolve({}))
    expect(screen.queryByRole("dialog")).toBeNull()
  })

  it("never appears for a load that settles under the threshold", async () => {
    const { queue, advance } = setup()
    const gate = defer()
    render(<SlowChunkOverlay />)
    act(() => {
      void queue.register("x", () => gate.promise, { priority: 1 })()
    })
    await act(async () => gate.resolve({}))
    advance(SLOW_CHUNK_DEMAND_THRESHOLD_MS * 2)
    expect(screen.queryByRole("dialog")).toBeNull()
  })

  it("hides when the load rejects", async () => {
    const { queue, advance } = setup()
    const gate = defer()
    render(<SlowChunkOverlay />)
    act(() => {
      queue
        .register("x", () => gate.promise, { priority: 1 })()
        .catch(() => undefined)
    })
    advance(SLOW_CHUNK_DEMAND_THRESHOLD_MS)
    expect(screen.getByRole("dialog")).toBeInTheDocument()
    await act(async () => gate.reject(new Error("boom")))
    expect(screen.queryByRole("dialog")).toBeNull()
  })

  it("renders determinate progress from the manifest file list, never reaching 100%", async () => {
    window.SyrusStartupDiagnostics = {
      snapshot: () => ({ lazy_chunks: { "k/x.tsx": { file: "a.js", size: 1, files: ["a.js", "b.js"] } } })
    } as unknown as typeof window.SyrusStartupDiagnostics
    let callback: ((list: { getEntries: () => Array<{ name: string }> }) => void) | undefined
    vi.stubGlobal(
      "PerformanceObserver",
      class {
        constructor(cb: typeof callback) {
          callback = cb
        }
        observe() {}
        disconnect() {}
      }
    )
    const { queue, advance } = setup()
    const gate = defer()
    render(<SlowChunkOverlay />)
    act(() => {
      void queue.register("x", () => gate.promise, { priority: 1, manifestKey: "k/x.tsx" })()
    })
    advance(SLOW_CHUNK_DEMAND_THRESHOLD_MS)
    let bar = screen.getByRole("progressbar")
    expect(bar).toHaveAttribute("aria-valuemin", "0")
    expect(bar).toHaveAttribute("aria-valuemax", "2")
    expect(bar).toHaveAttribute("aria-valuenow", "0")
    act(() => callback?.({ getEntries: () => [{ name: "https://h/assets/a.js" }, { name: "https://h/assets/b.js" }] }))
    bar = screen.getByRole("progressbar")
    expect(bar).toHaveAttribute("aria-valuenow", "1")
    await act(async () => gate.resolve({}))
    expect(screen.queryByRole("progressbar")).toBeNull()
  })
})
