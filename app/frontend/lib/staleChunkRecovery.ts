import { chunkWarmup } from "./chunkWarmup"
import { announceAppUpdate, reloadForAppUpdate } from "./appUpdate"
import { recordStartupEvent } from "./startupDiagnostics"

// A deploy replaces every content-hashed chunk, so a tab opened before it
// still points its lazy routes at chunk URLs the new image no longer has.
// Vite reports that as `vite:preloadError`. A failed route navigation can
// safely full-load its destination; an in-page lazy component instead keeps
// the page alive and announces the available update.
//
// The same failure happens the other way round during a rolling deploy: a page
// from the new release asks for a chunk and the request reaches a pod still on
// the old one. Reloading at once lands in the same rollout, and a browser can
// keep serving the failed response from its cache afterwards. So recovery
// first re-fetches the failed asset past the browser cache, on a backoff while
// the rollout finishes, and reloads only once it is served -- a bounded number
// of times per revision, counted across reloads in the session so a genuinely
// missing chunk cannot loop.
const RELOAD_MARKER_KEY = "syrus:stale-chunk-reload"
export const MAX_RELOADS_PER_REVISION = 3
export const PROBE_DELAYS_MS = [0, 5_000, 15_000, 30_000, 60_000, 120_000]
const FAILED_ASSET_WINDOW_MS = 30_000
const ASSET_URL_PATTERN = /(?:https?:\/\/[^\s"'()]+)?\/assets\/[^\s"'()]+\.(?:js|css)/g

type ReloadMarker = { revision: string; reloads: number }

function assetRevision() {
  return document.querySelector<HTMLMetaElement>('meta[name="syrus-asset-revision"]')?.content ?? ""
}

function readMarker(): ReloadMarker | null {
  let raw: string | null
  try {
    raw = window.sessionStorage.getItem(RELOAD_MARKER_KEY)
  } catch {
    return null
  }
  if (raw == null) return null
  try {
    const parsed = JSON.parse(raw) as Partial<ReloadMarker>
    if (typeof parsed?.revision === "string" && typeof parsed.reloads === "number") {
      return { revision: parsed.revision, reloads: parsed.reloads }
    }
  } catch {
    // A marker from before reloads were counted holds the bare revision.
  }
  return { revision: raw, reloads: MAX_RELOADS_PER_REVISION }
}

function writeMarker(marker: ReloadMarker) {
  try {
    window.sessionStorage.setItem(RELOAD_MARKER_KEY, JSON.stringify(marker))
    return true
  } catch {
    // handled-error-expected: Storage can be refused; the caller then leaves the error to the boundary.
    return false
  }
}

// Re-fetches an asset past the browser cache. A successful answer also
// replaces whatever failure the cache was holding for that URL.
export async function probeAsset(url: string) {
  try {
    const response = await fetch(url, { cache: "reload", credentials: "same-origin" })
    return response.ok
  } catch {
    // handled-error-expected: An unreachable chunk is still missing; recovery probes again on its backoff.
    return false
  }
}

export type StaleChunkRecoveryOptions = {
  probe?: (url: string) => Promise<boolean>
  delays?: readonly number[]
}

//
// Background warm-up (chunkWarmup.ts) fetches chunks nobody is waiting for. A
// failure while only warm-up loads are in flight must not reload the page under
// the operator: the queue stops instead, and the next on-demand load of that
// chunk fails here with a real reason to reload.
export function installStaleChunkRecovery(
  reload: (target?: string) => void = reloadForAppUpdate,
  warmup: Pick<typeof chunkWarmup, "backgroundOnlyInFlight"> = chunkWarmup,
  { probe = probeAsset, delays = PROBE_DELAYS_MS }: StaleChunkRecoveryOptions = {}
) {
  const failedAssets = new Map<string, number>()
  let recovering = false
  let timer: number | null = null
  let stopped = false

  const rememberFailedAsset = (event: Event) => {
    const target = event.target as (HTMLScriptElement & HTMLLinkElement) | null
    const tagName = target?.tagName?.toLowerCase()
    if (!target || (tagName !== "script" && tagName !== "link")) return
    const url = target.src || target.href
    if (url && new URL(url, window.location.href).pathname.startsWith("/assets/")) failedAssets.set(url, Date.now())
  }

  const assetsToProbe = (event: Event) => {
    const now = Date.now()
    const urls = new Set<string>()
    for (const [url, at] of failedAssets) if (now - at <= FAILED_ASSET_WINDOW_MS) urls.add(url)
    const payload = (event as Event & { payload?: unknown }).payload
    const message = payload instanceof Error ? payload.message : typeof payload === "string" ? payload : ""
    for (const match of message.match(ASSET_URL_PATTERN) ?? []) urls.add(new URL(match, window.location.href).href)
    return [...urls]
  }

  const recoverOnceServed = (urls: string[], revision: string, finish: () => void) => {
    if (urls.length === 0) {
      finish()
      return
    }
    let attempt = 0
    const tryProbe = () => {
      timer = null
      if (stopped) return
      void Promise.all(urls.map((url) => probe(url))).then((results) => {
        if (stopped) return
        if (results.every(Boolean)) {
          recordStartupEvent("stale_chunk_failure", { outcome: "served", revision, attempt })
          finish()
          return
        }
        attempt += 1
        const delay = delays[attempt]
        if (delay === undefined) {
          recovering = false
          recordStartupEvent("stale_chunk_failure", { outcome: "still_missing", revision, attempt })
          return
        }
        timer = window.setTimeout(tryProbe, delay)
      })
    }
    const first = delays[0] ?? 0
    if (first > 0) timer = window.setTimeout(tryProbe, first)
    else tryProbe()
  }

  const handler = (event: Event) => {
    if (warmup.backgroundOnlyInFlight()) {
      recordStartupEvent("stale_chunk_failure", { outcome: "warmup_stopped" })
      return
    }
    const revision = assetRevision()
    const marker = readMarker()
    const reloads = marker?.revision === revision ? marker.reloads : 0
    if (recovering || reloads >= MAX_RELOADS_PER_REVISION) {
      recordStartupEvent("stale_chunk_failure", { outcome: "error_boundary", revision })
      return
    }
    // Without a writable marker a reload could loop, so leave the error to
    // the boundary.
    if (!writeMarker({ revision, reloads: reloads + 1 })) {
      recordStartupEvent("stale_chunk_failure", { outcome: "error_boundary", revision })
      return
    }

    event.preventDefault()
    recovering = true
    recordStartupEvent("stale_chunk_failure", { outcome: "reload", revision })
    const navigationTarget = recentNavigationTarget()
    if (!navigationTarget) announceAppUpdate("stale_chunk", `chunk:${revision}`)
    recoverOnceServed(assetsToProbe(event), revision, () => {
      recovering = false
      if (navigationTarget) reload(navigationTarget)
    })
  }

  window.addEventListener("error", rememberFailedAsset, true)
  window.addEventListener("vite:preloadError", handler)
  return () => {
    stopped = true
    if (timer != null) window.clearTimeout(timer)
    window.removeEventListener("error", rememberFailedAsset, true)
    window.removeEventListener("vite:preloadError", handler)
  }
}

let navigationTarget: { href: string; at: number } | null = null

export function installChunkNavigationTracking() {
  const rememberTarget = (href: string) => {
    navigationTarget = { href, at: Date.now() }
  }
  const remember = (event: MouseEvent) => {
    if (event.defaultPrevented || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return
    const anchor = (event.target as Element | null)?.closest<HTMLAnchorElement>("a[href]")
    if (!anchor || anchor.target || anchor.hasAttribute("download") || anchor.origin !== window.location.origin) return
    rememberTarget(anchor.href)
  }
  document.addEventListener("click", remember, true)

  const pushState = history.pushState.bind(history)
  const replaceState = history.replaceState.bind(history)
  const trackHistoryTarget = (url: string | URL | null | undefined) => {
    if (url == null) return
    const href = new URL(String(url), window.location.href).href
    if (href !== window.location.href) rememberTarget(href)
  }
  history.pushState = (data, unused, url) => {
    trackHistoryTarget(url)
    return pushState(data, unused, url)
  }
  history.replaceState = (data, unused, url) => {
    trackHistoryTarget(url)
    return replaceState(data, unused, url)
  }
  const rememberPopstate = () => rememberTarget(window.location.href)
  window.addEventListener("popstate", rememberPopstate)

  return () => {
    document.removeEventListener("click", remember, true)
    window.removeEventListener("popstate", rememberPopstate)
    history.pushState = pushState
    history.replaceState = replaceState
    navigationTarget = null
  }
}

function recentNavigationTarget() {
  if (!navigationTarget || Date.now() - navigationTarget.at > 10_000) return null
  const target = navigationTarget.href
  navigationTarget = null
  return target
}
