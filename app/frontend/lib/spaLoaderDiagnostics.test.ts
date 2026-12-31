import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"

function startupSnapshot() {
  return {
    milestones: [],
    assets: [],
    progress_samples: [],
    progress: null,
    budget: null,
    lazy_chunks: { "app/frontend/routes/Chat.tsx": { file: "spa-Chat.js", size: 8192 } },
    events: [],
    revision: { page: "current", previous: null, changed: false },
    current_state: "ready",
    last_problem_state: null,
    service_worker: { present: false, controlled: false, registration: null, worker_revision: null, counted_requests: [] },
    auto_retry_attempt: 0,
    maximum_auto_retry_attempt: 0
  }
}

describe("spaLoaderDiagnostics", () => {
  beforeEach(async () => {
    vi.resetModules()
    const { chunkWarmup } = await import("./chunkWarmup")
    chunkWarmup.register("route:Chat", async () => ({}), { priority: 0, manifestKey: "app/frontend/routes/Chat.tsx" })
  })

  afterEach(() => {
    delete window.SyrusStartupDiagnostics
  })

  it("activates upstreams for the first subscriber, fans out updates, and tears down after the last", async () => {
    const startupListener = vi.fn()
    const stopStartup = vi.fn()
    window.SyrusStartupDiagnostics = {
      mark: vi.fn(),
      snapshot: startupSnapshot,
      subscribe: (listener) => {
        startupListener.mockImplementation(listener)
        return stopStartup
      }
    }
    const { spaLoaderDiagnostics } = await import("./spaLoaderDiagnostics")
    const first = vi.fn()
    const second = vi.fn()
    const unsubscribeFirst = spaLoaderDiagnostics.subscribe(first)
    const unsubscribeSecond = spaLoaderDiagnostics.subscribe(second)

    const snapshot = spaLoaderDiagnostics.snapshot()
    expect(spaLoaderDiagnostics.snapshot()).toBe(snapshot)
    expect(snapshot.warmup.entries).toContainEqual(expect.objectContaining({ id: "route:Chat", size: 8192 }))
    const { chunkWarmup } = await import("./chunkWarmup")
    chunkWarmup.disable("signed_out")
    expect(first).toHaveBeenCalledOnce()
    expect(second).toHaveBeenCalledOnce()
    expect(spaLoaderDiagnostics.snapshot().warmup.pauseReasons).toContain("signed_out")
    first.mockClear()
    startupListener()
    expect(first).toHaveBeenCalledOnce()

    unsubscribeFirst()
    first.mockClear()
    second.mockClear()
    chunkWarmup.disable("dev_server")
    expect(first).not.toHaveBeenCalled()
    expect(second).toHaveBeenCalledOnce()
    unsubscribeSecond()
    expect(stopStartup).toHaveBeenCalledOnce()
    const detached = spaLoaderDiagnostics.snapshot()
    chunkWarmup.disable("signed_out")
    expect(spaLoaderDiagnostics.snapshot()).toBe(detached)
  })

  it("queues registered chunks and clears the queue through the in-tab testing actions", async () => {
    const { spaLoaderDiagnostics } = await import("./spaLoaderDiagnostics")
    const unsubscribe = spaLoaderDiagnostics.subscribe(() => {})
    spaLoaderDiagnostics.warmEverythingNow()
    expect(spaLoaderDiagnostics.snapshot().warmup.queue).toContain("route:Chat")
    spaLoaderDiagnostics.clearWarmupState()
    expect(spaLoaderDiagnostics.snapshot().warmup.queue).not.toContain("route:Chat")
    unsubscribe()
  })
})
