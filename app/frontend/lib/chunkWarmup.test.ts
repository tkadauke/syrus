import { describe, expect, it, vi } from "vitest"
import { ChunkWarmupQueue, FOREGROUND_BUSY_POLL_MS, FOREGROUND_QUIET_MS, type ChunkWarmupEnvironment } from "./chunkWarmup"

type Deferred = { promise: Promise<unknown>; resolve: (value?: unknown) => void; reject: (error: unknown) => void }

function deferred(): Deferred {
  let resolve!: Deferred["resolve"]
  let reject!: Deferred["reject"]
  const promise = new Promise<unknown>((res, rej) => {
    resolve = res
    reject = rej
  })
  return { promise, resolve, reject }
}

function fakeEnvironment(overrides: Partial<{ hidden: boolean; automated: boolean; connection: { saveData?: boolean; effectiveType?: string } }> = {}) {
  const idle: Array<() => void> = []
  const timers: Array<{ at: number; callback: () => void }> = []
  const visibleListeners: Array<() => void> = []
  const state = { hidden: overrides.hidden ?? false, now: 0 }
  const environment: ChunkWarmupEnvironment = {
    scheduleIdle: (callback) => idle.push(callback),
    isHidden: () => state.hidden,
    onVisible: (callback) => visibleListeners.push(callback),
    connection: () => overrides.connection,
    isAutomated: () => overrides.automated ?? false,
    scheduleAfter: (callback, delayMs) => timers.push({ at: state.now + delayMs, callback }),
    now: () => state.now
  }
  // Runs idle callbacks (and the microtasks their loads settle in) until
  // nothing is left to schedule, without advancing the clock.
  async function runIdle() {
    for (let round = 0; round < 50; round += 1) {
      await new Promise<void>((resolve) => {
        const { port1, port2 } = new MessageChannel()
        port1.onmessage = () => {
          port1.close()
          port2.close()
          resolve()
        }
        port2.postMessage(null)
      })
      const callbacks = idle.splice(0)
      if (callbacks.length === 0) return
      callbacks.forEach((callback) => callback())
    }
  }
  return {
    environment,
    state,
    runIdle,
    // Moves the clock forward by `ms`, firing the timers that come due.
    async advance(ms: number) {
      state.now += ms
      const due = timers.filter((timer) => timer.at <= state.now)
      due.forEach((timer) => timers.splice(timers.indexOf(timer), 1))
      due.forEach((timer) => timer.callback())
      await runIdle()
    },
    // Lets the page go quiet: runs idle work and every timer, advancing the
    // clock as far as they need.
    async flush() {
      for (let round = 0; round < 50; round += 1) {
        await runIdle()
        if (timers.length === 0) return
        const next = Math.min(...timers.map((timer) => timer.at))
        state.now = Math.max(state.now, next)
        const due = timers.filter((timer) => timer.at <= state.now)
        due.forEach((timer) => timers.splice(timers.indexOf(timer), 1))
        due.forEach((timer) => timer.callback())
      }
    },
    becomeVisible() {
      state.hidden = false
      visibleListeners.forEach((listener) => listener())
    }
  }
}

function controlledLoader(name: string, log: string[]) {
  const pending = deferred()
  const load = vi.fn(() => {
    log.push(`start:${name}`)
    return pending.promise.then((value) => {
      log.push(`done:${name}`)
      return value ?? { name }
    })
  })
  return { load, pending }
}

describe("ChunkWarmupQueue", () => {
  it("warms registered chunks one at a time in priority order, registration order within a priority", async () => {
    const env = fakeEnvironment()
    const queue = new ChunkWarmupQueue(env.environment)
    const log: string[] = []
    const admin = controlledLoader("admin", log)
    const chat = controlledLoader("chat", log)
    const plugin = controlledLoader("plugin", log)
    const job = controlledLoader("job", log)
    queue.register("admin", admin.load, { priority: 4 })
    queue.register("chat", chat.load, { priority: 0 })
    queue.register("plugin", plugin.load, { priority: 2 })
    queue.register("job", job.load, { priority: 0 })

    queue.start()
    await env.flush()
    expect(log).toEqual(["start:chat"])

    chat.pending.resolve()
    await env.flush()
    expect(log).toEqual(["start:chat", "done:chat", "start:job"])

    job.pending.resolve()
    await env.flush()
    plugin.pending.resolve()
    await env.flush()
    admin.pending.resolve()
    await env.flush()

    expect(log).toEqual(["start:chat", "done:chat", "start:job", "done:job", "start:plugin", "done:plugin", "start:admin", "done:admin"])
  })

  it("does nothing before start, so warm-up cannot join the startup download", async () => {
    const env = fakeEnvironment()
    const queue = new ChunkWarmupQueue(env.environment)
    const load = vi.fn(async () => ({}))
    queue.register("chat", load, { priority: 0 })

    await env.flush()

    expect(load).not.toHaveBeenCalled()
  })

  it("cancels a scheduled warm-up when its in-tab state is cleared", async () => {
    const env = fakeEnvironment()
    const queue = new ChunkWarmupQueue(env.environment)
    const load = vi.fn(async () => ({}))
    queue.register("chat", load, { priority: 0 })

    queue.start()
    queue.clearWarmupState()
    await env.flush()

    expect(load).not.toHaveBeenCalled()
    expect(queue.snapshot().entries[0].state).toBe("not_loaded")
  })

  it("does not collect timing diagnostics when nobody subscribes", async () => {
    const env = fakeEnvironment()
    const queue = new ChunkWarmupQueue(env.environment)
    const now = vi.spyOn(performance, "now")
    const load = queue.register("chat", async () => ({}), { priority: 0 })

    await load()

    expect(now).not.toHaveBeenCalled()
    now.mockRestore()
  })

  it("loads an on-demand chunk ahead of the queue and pauses warm-up until it settles", async () => {
    const env = fakeEnvironment()
    const queue = new ChunkWarmupQueue(env.environment)
    const log: string[] = []
    const first = controlledLoader("first", log)
    const second = controlledLoader("second", log)
    const wanted = controlledLoader("wanted", log)
    queue.register("first", first.load, { priority: 0 })
    queue.register("second", second.load, { priority: 1 })
    const loadWanted = queue.register("wanted", wanted.load, { priority: 4 })

    queue.start()
    await env.flush()
    expect(log).toEqual(["start:first"])

    const demanded = loadWanted()
    expect(log).toEqual(["start:first", "start:wanted"])
    expect(queue.backgroundOnlyInFlight()).toBe(false)

    first.pending.resolve()
    await env.flush()
    // The background load finished, but the user is still waiting on theirs.
    expect(log).toEqual(["start:first", "start:wanted", "done:first"])

    wanted.pending.resolve()
    await demanded
    await env.flush()
    expect(log).toEqual(["start:first", "start:wanted", "done:first", "done:wanted", "start:second"])
  })

  it("shares one request between an on-demand load and a finished or in-flight warm-up", async () => {
    const env = fakeEnvironment()
    const queue = new ChunkWarmupQueue(env.environment)
    const module = { ChatRoute: () => null }
    const load = vi.fn(async () => module)
    const loadChat = queue.register("chat", load, { priority: 0 })

    queue.start()
    await env.flush()
    expect(load).toHaveBeenCalledTimes(1)
    expect(queue.isLoaded("chat")).toBe(true)

    await expect(loadChat()).resolves.toBe(module)
    await expect(loadChat()).resolves.toBe(module)
    expect(load).toHaveBeenCalledTimes(1)

    const inFlight = deferred()
    const slowLoad = vi.fn(() => inFlight.promise)
    const loadJob = queue.register("job", slowLoad, { priority: 0 })
    const waiting = loadJob()
    const again = loadJob()
    inFlight.resolve(module)
    await Promise.all([waiting, again])
    expect(slowLoad).toHaveBeenCalledTimes(1)
  })

  it("never starts on a connection that asks to save data", async () => {
    const env = fakeEnvironment({ connection: { saveData: true, effectiveType: "4g" } })
    const queue = new ChunkWarmupQueue(env.environment)
    const load = vi.fn(async () => ({}))
    const loadChat = queue.register("chat", load, { priority: 0 })

    queue.start()
    await env.flush()
    expect(load).not.toHaveBeenCalled()

    // On-demand loads still work.
    await loadChat()
    expect(load).toHaveBeenCalledTimes(1)
  })

  it("never starts on a 2g connection", async () => {
    const env = fakeEnvironment({ connection: { effectiveType: "slow-2g" } })
    const queue = new ChunkWarmupQueue(env.environment)
    const load = vi.fn(async () => ({}))
    queue.register("chat", load, { priority: 0 })

    queue.start()
    await env.flush()

    expect(load).not.toHaveBeenCalled()
  })

  it("does not relabel a connection stop as a failure when the connection improves", () => {
    const connection = { effectiveType: "2g" }
    const env = fakeEnvironment({ connection })
    const queue = new ChunkWarmupQueue(env.environment)
    queue.register("chat", async () => ({}), { priority: 0 })
    queue.subscribe(() => {})

    queue.start()
    connection.effectiveType = "4g"

    expect(queue.snapshot().stoppedAfterFailure).toBe(false)
    expect(queue.snapshot()).toMatchObject({ paused: true, pauseReasons: ["slow_connection"] })
  })

  it("waits while the tab is hidden and resumes when it becomes visible", async () => {
    const env = fakeEnvironment({ hidden: true })
    const queue = new ChunkWarmupQueue(env.environment)
    const load = vi.fn(async () => ({}))
    queue.register("chat", load, { priority: 0 })

    queue.start()
    await env.flush()
    expect(load).not.toHaveBeenCalled()

    env.becomeVisible()
    await env.flush()
    expect(load).toHaveBeenCalledTimes(1)
  })

  it("stops after the next load once the tab is hidden", async () => {
    const env = fakeEnvironment()
    const queue = new ChunkWarmupQueue(env.environment)
    const log: string[] = []
    const first = controlledLoader("first", log)
    const second = controlledLoader("second", log)
    queue.register("first", first.load, { priority: 0 })
    queue.register("second", second.load, { priority: 0 })

    queue.start()
    await env.flush()
    env.state.hidden = true
    first.pending.resolve()
    await env.flush()
    expect(log).toEqual(["start:first", "done:first"])

    env.becomeVisible()
    await env.flush()
    expect(log).toEqual(["start:first", "done:first", "start:second"])
  })

  it("skips groups the caller leaves cold", async () => {
    const env = fakeEnvironment()
    const queue = new ChunkWarmupQueue(env.environment)
    const adminLoad = vi.fn(async () => ({}))
    const chatLoad = vi.fn(async () => ({}))
    queue.register("admin", adminLoad, { priority: 4, group: "admin" })
    queue.register("chat", chatLoad, { priority: 0 })

    queue.start({ skipGroups: ["admin"] })
    await env.flush()

    expect(chatLoad).toHaveBeenCalledTimes(1)
    expect(adminLoad).not.toHaveBeenCalled()
  })

  it("stops warm-up after a failed background load and lets the next on-demand load retry", async () => {
    const env = fakeEnvironment()
    const queue = new ChunkWarmupQueue(env.environment)
    const failing = deferred()
    const staleLoad = vi.fn().mockReturnValueOnce(failing.promise).mockResolvedValueOnce({ fresh: true })
    const laterLoad = vi.fn(async () => ({}))
    const loadStale = queue.register("stale", staleLoad, { priority: 0 })
    queue.register("later", laterLoad, { priority: 1 })

    queue.start()
    await env.flush()
    expect(queue.backgroundOnlyInFlight()).toBe(true)

    failing.reject(new Error("Failed to fetch dynamically imported module"))
    await env.flush()

    expect(queue.backgroundOnlyInFlight()).toBe(false)
    expect(laterLoad).not.toHaveBeenCalled()
    await expect(loadStale()).resolves.toEqual({ fresh: true })
    expect(staleLoad).toHaveBeenCalledTimes(2)
  })
  it("waits for a quiet period after the first commit before warming anything", async () => {
    const env = fakeEnvironment()
    const queue = new ChunkWarmupQueue(env.environment)
    const load = vi.fn(async () => ({}))
    queue.register("chat", load, { priority: 0 })

    queue.start()
    await env.runIdle()
    await env.advance(FOREGROUND_QUIET_MS - 1)
    expect(load).not.toHaveBeenCalled()

    await env.advance(1)
    expect(load).toHaveBeenCalledTimes(1)
  })

  it("starts no background load while the page's own requests are in flight", async () => {
    const env = fakeEnvironment()
    const queue = new ChunkWarmupQueue(env.environment)
    const load = vi.fn(async () => ({}))
    queue.register("chat", load, { priority: 0 })
    let pageFetching = true

    queue.start({ isForegroundBusy: () => pageFetching })
    for (let elapsed = 0; elapsed < 5 * FOREGROUND_QUIET_MS; elapsed += FOREGROUND_BUSY_POLL_MS) await env.advance(FOREGROUND_BUSY_POLL_MS)
    expect(load).not.toHaveBeenCalled()

    // Its data arrived; warm-up still leaves it a quiet period to render and
    // ask for anything that rendering needs.
    // (Busy is sampled, so the quiet period may count from the last sample.)
    pageFetching = false
    await env.advance(FOREGROUND_QUIET_MS - FOREGROUND_BUSY_POLL_MS)
    expect(load).not.toHaveBeenCalled()
    await env.advance(FOREGROUND_QUIET_MS)
    expect(load).toHaveBeenCalledTimes(1)
  })

  it("lets a plugin page's on-demand chunk load alone, then waits a quiet period before resuming", async () => {
    const env = fakeEnvironment()
    const queue = new ChunkWarmupQueue(env.environment)
    const log: string[] = []
    const background = controlledLoader("background", log)
    const pluginPage = controlledLoader("plugin-page", log)
    queue.register("background", background.load, { priority: 0 })
    const loadPluginPage = queue.register("plugin-page", pluginPage.load, { priority: 3 })
    let pageFetching = true

    // A plugin page learns which component to render from an API response,
    // so its chunk is demanded only after that response arrives -- after
    // warm-up has started. Nothing in the background may be ahead of it.
    queue.start({ isForegroundBusy: () => pageFetching })
    await env.advance(FOREGROUND_QUIET_MS * 2)
    pageFetching = false
    const demanded = loadPluginPage()
    await env.advance(FOREGROUND_QUIET_MS * 2)
    expect(log).toEqual(["start:plugin-page"])

    pluginPage.pending.resolve()
    await demanded
    await env.advance(FOREGROUND_QUIET_MS - 1)
    expect(log).toEqual(["start:plugin-page", "done:plugin-page"])

    await env.advance(1)
    expect(log).toEqual(["start:plugin-page", "done:plugin-page", "start:background"])
  })

  it("never warms under browser automation, while on-demand loads still work", async () => {
    const env = fakeEnvironment({ automated: true })
    const queue = new ChunkWarmupQueue(env.environment)
    const load = vi.fn(async () => ({ name: "chat" }))
    const background = vi.fn(async () => ({}))
    const loadChat = queue.register("chat", load, { priority: 0 })
    queue.register("job", background, { priority: 0 })

    queue.start()
    await env.flush()
    expect(load).not.toHaveBeenCalled()

    await expect(loadChat()).resolves.toEqual({ name: "chat" })
    await env.flush()
    expect(load).toHaveBeenCalledTimes(1)
    expect(background).not.toHaveBeenCalled()
  })

  it("publishes queue transitions and stops diagnostic work after unsubscribe", async () => {
    const env = fakeEnvironment()
    const queue = new ChunkWarmupQueue(env.environment)
    const pending = deferred()
    const load = queue.register("chat", () => pending.promise, { priority: 2, group: "routes" })
    const listener = vi.fn()
    const unsubscribe = queue.subscribe(listener)

    queue.start()
    expect(queue.snapshot().entries[0]).toMatchObject({ id: "chat", state: "queued", group: "routes", priority: 2 })
    await env.flush()
    expect(queue.snapshot()).toMatchObject({ loading: "chat", stoppedAfterFailure: false })

    pending.resolve()
    await load()
    expect(queue.snapshot().entries[0]).toMatchObject({ state: "loaded", source: "warmup" })
    expect(listener).toHaveBeenCalled()

    unsubscribe()
    listener.mockClear()
    queue.clearWarmupState()
    expect(listener).not.toHaveBeenCalled()
  })

  it("reports connection, visibility, and on-demand pause reasons", async () => {
    const env = fakeEnvironment({ hidden: true, connection: { saveData: true, effectiveType: "2g" } })
    const queue = new ChunkWarmupQueue(env.environment)
    const pending = deferred()
    const demand = queue.register("chat", () => pending.promise, { priority: 0 })
    queue.subscribe(() => {})
    void demand()

    expect(queue.snapshot().pauseReasons).toEqual(["data_saver", "slow_connection", "hidden_tab", "on_demand"])
    pending.resolve()
    await pending.promise
  })
})

describe("ChunkWarmupQueue demand reporting", () => {
  it("reports on-demand loads with start times and clears them on resolve and on reject", async () => {
    const env = fakeEnvironment()
    const queue = new ChunkWarmupQueue(env.environment)
    const listener = vi.fn()
    queue.subscribeDemands(listener)
    const ok = deferred()
    const bad = deferred()
    const loadOk = queue.register("a", () => ok.promise, { priority: 1, manifestKey: "k/a.tsx" })
    const loadBad = queue.register("b", () => bad.promise, { priority: 1 })

    env.state.now = 10
    loadOk()
    env.state.now = 20
    const failing = loadBad()
    failing.catch(() => undefined)
    expect(queue.demandsSnapshot()).toEqual([
      { id: "a", manifestKey: "k/a.tsx", startedAt: 10 },
      { id: "b", manifestKey: null, startedAt: 20 }
    ])

    ok.resolve({})
    bad.reject(new Error("boom"))
    await env.runIdle()
    expect(queue.demandsSnapshot()).toEqual([])
    expect(listener).toHaveBeenCalled()
  })

  it("does not report background loads", async () => {
    const env = fakeEnvironment()
    const queue = new ChunkWarmupQueue(env.environment)
    const gate = deferred()
    queue.register("bg", () => gate.promise, { priority: 1 })
    queue.start()
    await env.flush()
    expect(queue.demandsSnapshot()).toEqual([])
    gate.resolve({})
  })

  it("reports a demand attached to an in-flight background load, keeping the demand's own start time", async () => {
    const env = fakeEnvironment()
    const queue = new ChunkWarmupQueue(env.environment)
    const gate = deferred()
    const load = queue.register("bg", () => gate.promise, { priority: 1 })
    queue.start()
    await env.flush()
    env.state.now += 5
    const startedAt = env.state.now
    load()
    expect(queue.demandsSnapshot()).toEqual([{ id: "bg", manifestKey: null, startedAt }])
    gate.resolve({})
    await env.runIdle()
    expect(queue.demandsSnapshot()).toEqual([])
  })
})
