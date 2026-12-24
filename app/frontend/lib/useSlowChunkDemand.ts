import { useEffect, useMemo, useState, useSyncExternalStore } from "react"
import { chunkWarmup, SLOW_CHUNK_DEMAND_THRESHOLD_MS, type ChunkDemandSnapshot, type ChunkWarmupQueue } from "./chunkWarmup"

export type SlowChunkDemand = {
  slow: boolean
  /** Files finished / files expected, or null (indeterminate) when the total is unknown. */
  progress: { done: number; total: number } | null
}

/**
 * Progress signal: dynamic `import()` exposes no byte progress, so we count
 * files. The Vite manifest (embedded by the server as `lazy_chunks`) lists the
 * chunk and its static imports (`files`). Files the browser already had when
 * the load began are not counted; the rest count as done when a `resource`
 * performance entry for them appears. Without a manifest list (or a
 * PerformanceObserver) the bar is indeterminate. `done` never reaches `total`
 * while the load is outstanding, so the bar cannot show a fake 100%.
 */
function expectedFiles(demands: ChunkDemandSnapshot[]): string[] | null {
  const lazyChunks = window.SyrusStartupDiagnostics?.snapshot?.()?.lazy_chunks
  if (!lazyChunks || demands.length === 0) return null
  const files = new Set<string>()
  for (const demand of demands) {
    const listed = demand.manifestKey ? lazyChunks[demand.manifestKey]?.files : undefined
    if (!listed || listed.length === 0) return null
    listed.forEach((file) => files.add(file))
  }
  return Array.from(files)
}

function loadedResourceNames(): string[] {
  return typeof performance?.getEntriesByType === "function" ? performance.getEntriesByType("resource").map((entry) => entry.name) : []
}

function matches(resourceName: string, file: string) {
  return resourceName.split(/[?#]/)[0].endsWith(`/${file}`)
}

export function useSlowChunkDemand(queue: ChunkWarmupQueue = chunkWarmup, thresholdMs: number = SLOW_CHUNK_DEMAND_THRESHOLD_MS): SlowChunkDemand {
  const demands = useSyncExternalStore(
    (listener) => queue.subscribeDemands(listener),
    () => queue.demandsSnapshot()
  )
  const oldestStartedAt = demands.length > 0 ? demands[0].startedAt : null
  const [, setTick] = useState(0)

  const slowNow = oldestStartedAt !== null && queue.now() - oldestStartedAt >= thresholdMs

  useEffect(() => {
    if (oldestStartedAt === null) return
    let cancelled = false
    const remaining = Math.max(0, oldestStartedAt + thresholdMs - queue.now())
    queue.scheduleAfter(() => {
      if (!cancelled) setTick((tick) => tick + 1)
    }, remaining)
    return () => {
      cancelled = true
    }
  }, [queue, oldestStartedAt, thresholdMs])

  const [progress, setProgress] = useState<{ done: number; total: number } | null>(null)
  const files = useMemo(() => (slowNow ? expectedFiles(demands) : null), [slowNow, demands])
  const filesKey = files?.join("|") ?? null

  useEffect(() => {
    if (!files || typeof PerformanceObserver === "undefined") {
      setProgress(null)
      return
    }
    const pending = files.filter((file) => !loadedResourceNames().some((name) => matches(name, file)))
    if (pending.length === 0) {
      setProgress(null)
      return
    }
    const finished = new Set<string>()
    const update = (names: string[]) => {
      names.forEach((name) => pending.forEach((file) => matches(name, file) && finished.add(file)))
      setProgress({ done: Math.min(finished.size, pending.length - 1), total: pending.length })
    }
    update([])
    const observer = new PerformanceObserver((list) => update(list.getEntries().map((entry) => entry.name)))
    observer.observe({ type: "resource", buffered: true })
    return () => observer.disconnect()
  }, [filesKey])

  if (!slowNow) return { slow: false, progress: null }
  return { slow: true, progress: files ? progress : null }
}
