// Background warm-up for lazy SPA chunks.
//
// Startup downloads only what the first paint needs: the entry, the shell and
// the chunk of the route the URL names. Every other lazy chunk is registered
// here and fetched in the background once React has committed and the browser
// is idle, so later navigations find their module already loaded and a deploy
// that replaces the chunk hashes is less likely to strand an open tab.
//
// The rules the queue keeps:
//   - one background load at a time, highest priority (lowest number) first,
//     registration order within a priority;
//   - a load something on screen is waiting for (`load()` of a registered
//     loader) starts immediately and pauses the queue until it settles;
//   - warm-up yields to the page itself: a background load starts only once
//     no on-demand chunk and no foreground request (`isForegroundBusy`, the
//     app's in-flight queries and mutations) has been seen for a quiet period.
//     A background load pulls its whole dependency graph in parallel, so one
//     started while the page is still fetching its own route chunk or data
//     takes the browser's per-host connections and the server's request
//     threads ahead of them: on a small server -- a Syrus preview, the E2E
//     suite's three-thread Puma -- every first navigation waited behind it;
//   - nothing starts under browser automation (`navigator.webdriver`): an
//     automated session is a fresh, short-lived profile, so warming it only
//     loads the server, and it must prove every page renders without warm-up;
//   - nothing starts while the tab is hidden, and the queue never starts on a
//     connection that asks to save data or reports 2g;
//   - every caller shares one promise per chunk, so a navigation after
//     warm-up issues no second request;
//   - a failed background load stops the queue (after a deploy every
//     remaining chunk would fail the same way) and is forgotten, so the next
//     on-demand load retries and the stale-chunk recovery can reload once.

export type ChunkWarmupOptions = {
  /** Lower runs first. */
  priority: number
  /** Optional group name; `start({ skipGroups })` leaves those entries cold. */
  group?: string
  /** Vite manifest source key, used only by subscribed diagnostics. */
  manifestKey?: string
}

type ConnectionLike = { saveData?: boolean; effectiveType?: string }

export type ChunkWarmupEnvironment = {
  scheduleIdle: (callback: () => void) => void
  isHidden: () => boolean
  onVisible: (callback: () => void) => void
  connection: () => ConnectionLike | undefined
  isAutomated: () => boolean
  scheduleAfter: (callback: () => void, delayMs: number) => void
  now: () => number
}

export type ChunkWarmupStartOptions = {
  skipGroups?: readonly string[]
  /** True while the page has its own requests in flight; warm-up waits for a quiet period after it. */
  isForegroundBusy?: () => boolean
}

/** How long the page must have been quiet before a background load may start. */
export const FOREGROUND_QUIET_MS = 2000
/** How long an on-demand chunk load may be pending before the blocking progress overlay appears. */
export const SLOW_CHUNK_DEMAND_THRESHOLD_MS = 1500
/** How often a busy page is checked again; bounds how late its quiet period is noticed. */
export const FOREGROUND_BUSY_POLL_MS = 250

type Entry = {
  id: string
  priority: number
  group?: string
  order: number
  load: () => Promise<unknown>
  promise?: Promise<unknown>
  loaded: boolean
  manifestKey?: string
}

export type ChunkLoadState = "not_loaded" | "queued" | "loading" | "loaded" | "failed"
export type ChunkLoadSource = "warmup" | "on_demand"
export type ChunkWarmupEntrySnapshot = {
  id: string
  group: string | null
  priority: number
  state: ChunkLoadState
  source: ChunkLoadSource | null
  startedAt: number | null
  durationMs: number | null
  manifestKey: string | null
  size: number | null
}
export type ChunkWarmupSnapshot = {
  entries: ChunkWarmupEntrySnapshot[]
  queue: string[]
  loading: string | null
  paused: boolean
  pauseReasons: string[]
  stoppedAfterFailure: boolean
}

export type ChunkDemandSnapshot = { id: string; manifestKey: string | null; startedAt: number }

type ObservedLoad = { source: ChunkLoadSource; startedAt: number; durationMs: number | null; failed: boolean }

export type WarmableLoader<T> = (() => Promise<T>) & { readonly warmupId: string }

const SLOW_CONNECTION_TYPES = new Set(["slow-2g", "2g"])

function inferredManifestKey(id: string) {
  if (id.startsWith("route:")) return `app/frontend/routes/${id.slice("route:".length)}.tsx`
  if (id.startsWith("plugin:../../")) return id.slice("plugin:../../".length)
  return undefined
}

function browserEnvironment(): ChunkWarmupEnvironment {
  return {
    scheduleIdle(callback) {
      const idle = (window as Window & { requestIdleCallback?: (cb: () => void, options?: { timeout: number }) => number }).requestIdleCallback
      if (typeof idle === "function") idle.call(window, callback, { timeout: 5000 })
      else window.setTimeout(callback, 250)
    },
    isHidden: () => document.visibilityState === "hidden",
    onVisible(callback) {
      document.addEventListener("visibilitychange", () => {
        if (document.visibilityState !== "hidden") callback()
      })
    },
    connection: () => (navigator as Navigator & { connection?: ConnectionLike }).connection,
    isAutomated: () => navigator.webdriver === true,
    scheduleAfter: (callback, delayMs) => {
      window.setTimeout(callback, delayMs)
    },
    now: () => Date.now()
  }
}

export class ChunkWarmupQueue {
  private entries = new Map<string, Entry>()
  private order = 0
  private started = false
  private stoppedReason: "data_saver" | "slow_connection" | "failure" | null = null
  private skipGroups = new Set<string>()
  private demandsInFlight = 0
  private demandStarts = new Map<string, { startedAt: number; count: number }>()
  private demandListeners = new Set<() => void>()
  private demandSnapshot: ChunkDemandSnapshot[] = []
  private backgroundInFlight: Entry | null = null
  private pumpScheduled = false
  private retryScheduled = false
  private isForegroundBusy: () => boolean = () => false
  private lastForegroundActivityAt = 0
  private visibilityListening = false
  private disabledReason: "signed_out" | "dev_server" | null = null
  private listeners: Set<() => void> | null = null
  private observedLoads: Map<string, ObservedLoad> | null = null
  private readonly environment: () => ChunkWarmupEnvironment

  constructor(environment?: ChunkWarmupEnvironment) {
    let cached = environment
    this.environment = () => (cached ??= browserEnvironment())
  }

  /**
   * Registers a chunk loader and returns the function every caller (lazy(),
   * a preload, the queue) must use, so they all share one request. Calling the
   * returned function is an on-demand load.
   */
  register<T>(id: string, load: () => Promise<T>, options: ChunkWarmupOptions): WarmableLoader<T> {
    let entry = this.entries.get(id)
    if (!entry) {
      entry = {
        id,
        priority: options.priority,
        group: options.group,
        order: this.order++,
        load,
        loaded: false,
        manifestKey: options.manifestKey ?? inferredManifestKey(id)
      }
      this.entries.set(id, entry)
    }
    const registered = entry
    const demand = () => this.demand(registered) as Promise<T>
    return Object.assign(demand, { warmupId: id })
  }

  /** Read-only diagnostics. Tracking is activated only while somebody subscribes. */
  subscribe(listener: () => void) {
    this.listeners ??= new Set()
    this.observedLoads ??= new Map()
    this.listeners.add(listener)
    return () => {
      this.listeners?.delete(listener)
      if (this.listeners?.size === 0) {
        this.listeners = null
        this.observedLoads = null
      }
    }
  }

  /**
   * Lightweight subscription to the outstanding on-demand loads only. Unlike
   * `subscribe()` it does not activate diagnostics tracking, and background
   * loads never notify it. Start times come from the injectable `now()`.
   */
  subscribeDemands(listener: () => void) {
    this.demandListeners.add(listener)
    return () => {
      this.demandListeners.delete(listener)
    }
  }

  /** Outstanding on-demand loads, oldest first. Referentially stable between changes. */
  demandsSnapshot(): ChunkDemandSnapshot[] {
    return this.demandSnapshot
  }

  /** Schedules a callback through the queue's injectable environment. */
  scheduleAfter(callback: () => void, delayMs: number) {
    this.environment().scheduleAfter(callback, delayMs)
  }

  now() {
    return this.environment().now()
  }

  private publishDemands() {
    this.demandSnapshot = Array.from(this.demandStarts, ([id, value]) => ({
      id,
      manifestKey: this.entries.get(id)?.manifestKey ?? null,
      startedAt: value.startedAt
    })).sort((left, right) => left.startedAt - right.startedAt)
    this.demandListeners.forEach((listener) => listener())
  }

  snapshot(): ChunkWarmupSnapshot {
    const pauseReasons: string[] = []
    const connection = this.environment().connection()
    if (connection?.saveData) pauseReasons.push("data_saver")
    if (SLOW_CONNECTION_TYPES.has(connection?.effectiveType ?? "")) pauseReasons.push("slow_connection")
    if (this.environment().isHidden()) pauseReasons.push("hidden_tab")
    if (this.demandsInFlight > 0) pauseReasons.push("on_demand")
    if (this.disabledReason) pauseReasons.push(this.disabledReason)
    if (this.stoppedReason && this.stoppedReason !== "failure" && !pauseReasons.includes(this.stoppedReason)) pauseReasons.push(this.stoppedReason)
    const entries = Array.from(this.entries.values()).map((entry): ChunkWarmupEntrySnapshot => {
      const observed = this.observedLoads?.get(entry.id)
      let state: ChunkLoadState = entry.loaded ? "loaded" : "not_loaded"
      if (!entry.loaded && observed?.failed) state = "failed"
      else if (!entry.loaded && entry.promise) state = "loading"
      else if (!entry.loaded && this.started && !(entry.group && this.skipGroups.has(entry.group))) state = "queued"
      return {
        id: entry.id,
        group: entry.group ?? null,
        priority: entry.priority,
        state,
        source: observed?.source ?? null,
        startedAt: observed?.startedAt ?? null,
        durationMs: observed?.durationMs ?? null,
        manifestKey: entry.manifestKey ?? null,
        size: null
      }
    })
    return {
      entries,
      queue: entries
        .filter((entry) => entry.state === "queued")
        .sort((left, right) => left.priority - right.priority)
        .map((entry) => entry.id),
      loading: this.backgroundInFlight?.id ?? entries.find((entry) => entry.state === "loading")?.id ?? null,
      paused: pauseReasons.length > 0,
      pauseReasons,
      stoppedAfterFailure: this.stoppedReason === "failure"
    }
  }

  /** In-tab testing actions used by the diagnostics page. */
  warmEverythingNow() {
    this.started = true
    this.stoppedReason = null
    this.skipGroups.clear()
    this.disabledReason = null
    this.schedulePump()
    this.notify()
  }

  clearWarmupState() {
    this.started = false
    this.stoppedReason = null
    this.skipGroups.clear()
    this.observedLoads?.clear()
    this.notify()
  }

  disable(reason: "signed_out" | "dev_server") {
    this.disabledReason = reason
    this.notify()
  }

  /** Begins background warm-up. Idempotent; call it after the first commit. */
  start({ skipGroups = [], isForegroundBusy }: ChunkWarmupStartOptions = {}) {
    this.disabledReason = null
    skipGroups.forEach((group) => this.skipGroups.add(group))
    if (isForegroundBusy) this.isForegroundBusy = isForegroundBusy
    if (this.started) return
    this.started = true
    // The first commit is foreground activity too: the page has only just
    // started asking for its data.
    this.lastForegroundActivityAt = this.environment().now()
    if (this.environment().isAutomated()) {
      this.notify()
      return
    }
    const connectionStopReason = this.connectionStopReason()
    if (connectionStopReason) {
      this.stoppedReason = connectionStopReason
      this.notify()
      return
    }
    if (!this.visibilityListening) {
      this.visibilityListening = true
      this.environment().onVisible(() => this.schedulePump())
    }
    this.schedulePump()
    this.notify()
  }

  /** True while the only chunk loads in flight are background ones. */
  backgroundOnlyInFlight() {
    return this.backgroundInFlight !== null && this.demandsInFlight === 0
  }

  isLoaded(id: string) {
    return this.entries.get(id)?.loaded ?? false
  }

  private connectionStopReason(): "data_saver" | "slow_connection" | null {
    const connection = this.environment().connection()
    if (connection?.saveData === true) return "data_saver"
    if (SLOW_CONNECTION_TYPES.has(connection?.effectiveType ?? "")) return "slow_connection"
    return null
  }

  private fetch(entry: Entry) {
    if (!entry.promise) {
      if (this.listeners)
        this.observedLoads?.set(entry.id, {
          source: this.backgroundInFlight === entry ? "warmup" : "on_demand",
          startedAt: performance.now(),
          durationMs: null,
          failed: false
        })
      this.notify()
      entry.promise = entry.load().then(
        (module) => {
          entry.loaded = true
          this.finishObservedLoad(entry, false)
          return module
        },
        (error: unknown) => {
          // Forget the failure so the next on-demand load can retry.
          entry.promise = undefined
          this.finishObservedLoad(entry, true)
          throw error
        }
      )
    }
    return entry.promise
  }

  private finishObservedLoad(entry: Entry, failed: boolean) {
    const observed = this.observedLoads?.get(entry.id)
    if (observed) {
      observed.durationMs = performance.now() - observed.startedAt
      observed.failed = failed
    }
    this.notify()
  }

  private notify() {
    this.listeners?.forEach((listener) => listener())
  }

  private demand(entry: Entry) {
    if (entry.loaded && entry.promise) return entry.promise
    this.demandsInFlight += 1
    const tracked = this.demandStarts.get(entry.id)
    if (tracked) tracked.count += 1
    else this.demandStarts.set(entry.id, { startedAt: this.environment().now(), count: 1 })
    this.publishDemands()
    this.notify()
    const promise = this.fetch(entry)
    const settle = () => {
      this.demandsInFlight -= 1
      const current = this.demandStarts.get(entry.id)
      if (current && --current.count <= 0) this.demandStarts.delete(entry.id)
      this.publishDemands()
      if (this.started) this.lastForegroundActivityAt = this.environment().now()
      this.schedulePump()
      this.notify()
    }
    promise.then(settle, settle)
    return promise
  }

  private schedulePump() {
    if (!this.started || this.stoppedReason || this.pumpScheduled) return
    this.pumpScheduled = true
    this.environment().scheduleIdle(() => {
      this.pumpScheduled = false
      this.pump()
    })
  }

  private scheduleRetry(delayMs: number) {
    if (this.retryScheduled) return
    this.retryScheduled = true
    this.environment().scheduleAfter(() => {
      this.retryScheduled = false
      this.schedulePump()
    }, delayMs)
  }

  /** Milliseconds until the page has been quiet long enough; 0 when it has. */
  private foregroundWaitMs() {
    const now = this.environment().now()
    if (this.isForegroundBusy()) {
      this.lastForegroundActivityAt = now
      return FOREGROUND_BUSY_POLL_MS
    }
    return Math.max(0, this.lastForegroundActivityAt + FOREGROUND_QUIET_MS - now)
  }

  private nextEntry() {
    let next: Entry | undefined
    for (const entry of this.entries.values()) {
      if (entry.promise || (entry.group && this.skipGroups.has(entry.group))) continue
      if (!next || entry.priority < next.priority || (entry.priority === next.priority && entry.order < next.order)) next = entry
    }
    return next
  }

  private pump() {
    if (!this.started || this.stoppedReason || this.backgroundInFlight || this.demandsInFlight > 0) return
    if (this.environment().isAutomated()) return
    if (this.environment().isHidden()) return
    const entry = this.nextEntry()
    if (!entry) return
    const waitMs = this.foregroundWaitMs()
    if (waitMs > 0) {
      this.scheduleRetry(waitMs)
      return
    }

    this.backgroundInFlight = entry
    this.notify()
    this.fetch(entry).then(
      () => {
        this.backgroundInFlight = null
        this.schedulePump()
        this.notify()
      },
      () => {
        // handled-error-expected: a background load failing (typically a chunk a deploy replaced) stops warm-up; the on-demand load retries and owns recovery.
        this.backgroundInFlight = null
        this.stoppedReason = "failure"
        this.notify()
      }
    )
  }
}

export const chunkWarmup = new ChunkWarmupQueue()

export function warmableChunk<T>(id: string, load: () => Promise<T>, options: ChunkWarmupOptions): WarmableLoader<T> {
  return chunkWarmup.register(id, load, options)
}

export function startChunkWarmup(options?: ChunkWarmupStartOptions) {
  chunkWarmup.start(options)
}

export function disableChunkWarmup(reason: "signed_out" | "dev_server") {
  chunkWarmup.disable(reason)
}
