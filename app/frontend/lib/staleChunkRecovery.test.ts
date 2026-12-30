import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { APP_UPDATE_EVENT, resetAppUpdateForTests } from "./appUpdate"
import { installChunkNavigationTracking, installStaleChunkRecovery, MAX_RELOADS_PER_REVISION, probeAsset } from "./staleChunkRecovery"

function setRevision(revision: string) {
  document.head.querySelector('meta[name="syrus-asset-revision"]')?.remove()
  const meta = document.createElement("meta")
  meta.name = "syrus-asset-revision"
  meta.content = revision
  document.head.appendChild(meta)
}

function dispatchPreloadError() {
  const event = new Event("vite:preloadError", { cancelable: true })
  window.dispatchEvent(event)
  return event
}

describe("installStaleChunkRecovery", () => {
  let uninstall: () => void = () => {}
  const recordEvent = vi.fn()

  beforeEach(() => {
    window.sessionStorage.clear()
    resetAppUpdateForTests()
    setRevision("rev-1")
    recordEvent.mockClear()
    window.SyrusStartupDiagnostics = { mark: vi.fn(), event: recordEvent }
  })

  afterEach(() => {
    uninstall()
    delete window.SyrusStartupDiagnostics
  })

  it("announces a stale chunk without reloading an in-page component", () => {
    const reload = vi.fn()
    const announced = vi.fn()
    window.addEventListener(APP_UPDATE_EVENT, announced, { once: true })
    uninstall = installStaleChunkRecovery(reload)

    const event = dispatchPreloadError()

    expect(reload).not.toHaveBeenCalled()
    expect(announced).toHaveBeenCalledTimes(1)
    expect(event.defaultPrevented).toBe(true)
    expect(recordEvent).toHaveBeenCalledWith("stale_chunk_failure", { outcome: "reload", revision: "rev-1" })
  })

  it("lets the error reach the boundary once this revision used up its reloads", () => {
    const reload = vi.fn()
    uninstall = installStaleChunkRecovery(reload)

    for (let attempt = 0; attempt < MAX_RELOADS_PER_REVISION; attempt += 1) {
      expect(dispatchPreloadError().defaultPrevented).toBe(true)
    }
    const exhausted = dispatchPreloadError()

    expect(reload).not.toHaveBeenCalled()
    expect(exhausted.defaultPrevented).toBe(false)
    expect(recordEvent).toHaveBeenLastCalledWith("stale_chunk_failure", { outcome: "error_boundary", revision: "rev-1" })
  })

  it("treats a marker from before reloads were counted as used up", () => {
    window.sessionStorage.setItem("syrus:stale-chunk-reload", "rev-1")
    uninstall = installStaleChunkRecovery(vi.fn())

    expect(dispatchPreloadError().defaultPrevented).toBe(false)
  })

  it("allows another reload after the next deploy", () => {
    const reload = vi.fn()
    uninstall = installStaleChunkRecovery(reload)

    dispatchPreloadError()
    setRevision("rev-2")
    dispatchPreloadError()

    expect(reload).not.toHaveBeenCalled()
  })

  it("does not reload when sessionStorage is unavailable, so it cannot loop", () => {
    const reload = vi.fn()
    uninstall = installStaleChunkRecovery(reload)
    const storage = vi.spyOn(window, "sessionStorage", "get").mockImplementation(() => {
      throw new DOMException("blocked", "SecurityError")
    })

    const event = dispatchPreloadError()

    expect(reload).not.toHaveBeenCalled()
    expect(event.defaultPrevented).toBe(false)
    expect(recordEvent).toHaveBeenCalledWith("stale_chunk_failure", { outcome: "error_boundary", revision: "rev-1" })
    storage.mockRestore()
  })

  it("leaves a failure during background warm-up to the warm-up queue instead of reloading", () => {
    const reload = vi.fn()
    let backgroundOnly = true
    uninstall = installStaleChunkRecovery(reload, { backgroundOnlyInFlight: () => backgroundOnly })

    const background = dispatchPreloadError()
    expect(reload).not.toHaveBeenCalled()
    expect(background.defaultPrevented).toBe(false)
    expect(recordEvent).toHaveBeenCalledWith("stale_chunk_failure", { outcome: "warmup_stopped" })

    backgroundOnly = false
    const onDemand = dispatchPreloadError()
    expect(reload).not.toHaveBeenCalled()
    expect(onDemand.defaultPrevented).toBe(true)
  })

  it("turns a stale chunk during navigation into a full load of the target", () => {
    const reload = vi.fn()
    const stopTracking = installChunkNavigationTracking()
    const stopRecovery = installStaleChunkRecovery(reload)
    uninstall = () => {
      stopTracking()
      stopRecovery()
    }
    const anchor = document.createElement("a")
    anchor.href = "/jobs/42"
    document.body.appendChild(anchor)
    anchor.dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true, button: 0 }))

    dispatchPreloadError()

    expect(reload).toHaveBeenCalledWith(`${window.location.origin}/jobs/42`)
    anchor.remove()
  })

  it("tracks a programmatic navigation target for stale chunk recovery", () => {
    const reload = vi.fn()
    const stopTracking = installChunkNavigationTracking()
    const stopRecovery = installStaleChunkRecovery(reload)
    uninstall = () => {
      stopTracking()
      stopRecovery()
    }

    history.pushState({}, "", "/jobs/43")
    dispatchPreloadError()

    expect(reload).toHaveBeenCalledWith(`${window.location.origin}/jobs/43`)
  })

  it("tracks the destination of back and forward navigation", () => {
    const reload = vi.fn()
    const stopTracking = installChunkNavigationTracking()
    const stopRecovery = installStaleChunkRecovery(reload)
    uninstall = () => {
      stopTracking()
      stopRecovery()
    }

    window.dispatchEvent(new PopStateEvent("popstate"))
    dispatchPreloadError()

    expect(reload).toHaveBeenCalledWith(window.location.href)
  })
})

describe("stale chunk recovery during a rolling deploy", () => {
  let uninstall: () => void = () => {}
  const recordEvent = vi.fn()
  const chunk = `${window.location.origin}/assets/spa-JobHeader-B7K4csam.digested.js`

  beforeEach(() => {
    vi.useFakeTimers()
    window.sessionStorage.clear()
    resetAppUpdateForTests()
    setRevision("rev-1")
    recordEvent.mockClear()
    window.SyrusStartupDiagnostics = { mark: vi.fn(), event: recordEvent }
  })

  afterEach(() => {
    uninstall()
    vi.useRealTimers()
    delete window.SyrusStartupDiagnostics
    document.querySelectorAll("link[data-test-chunk]").forEach((link) => link.remove())
  })

  // The browser reports a failed modulepreload as an error on its <link>.
  function failChunkLoad(href = chunk) {
    const link = document.createElement("link")
    link.rel = "modulepreload"
    link.href = href
    link.dataset.testChunk = "true"
    document.head.appendChild(link)
    link.dispatchEvent(new Event("error"))
  }

  function navigateTo(path: string) {
    history.pushState({}, "", path)
  }

  function install(reload: (target?: string) => void, probe: (url: string) => Promise<boolean>) {
    const stopTracking = installChunkNavigationTracking()
    const stopRecovery = installStaleChunkRecovery(reload, undefined, { probe, delays: [0, 1_000, 2_000] })
    uninstall = () => {
      stopTracking()
      stopRecovery()
    }
  }

  // Regression: a reload landing mid-rollout met the same missing chunk, the
  // one reload allowed per revision was spent, and the page stayed broken
  // after the rollout finished.
  it("waits until the rollout serves the failed chunk, then reloads", async () => {
    const reload = vi.fn()
    const probe = vi.fn().mockResolvedValueOnce(false).mockResolvedValueOnce(false).mockResolvedValue(true)
    install(reload, probe)
    navigateTo("/review/JOB-1")
    failChunkLoad()

    dispatchPreloadError()
    await vi.advanceTimersByTimeAsync(0)
    expect(probe).toHaveBeenCalledWith(chunk)
    expect(reload).not.toHaveBeenCalled()

    await vi.advanceTimersByTimeAsync(1_000)
    expect(reload).not.toHaveBeenCalled()

    await vi.advanceTimersByTimeAsync(2_000)
    expect(probe).toHaveBeenCalledTimes(3)
    expect(reload).toHaveBeenCalledWith(`${window.location.origin}/review/JOB-1`)
    expect(recordEvent).toHaveBeenCalledWith("stale_chunk_failure", { outcome: "served", revision: "rev-1", attempt: 2 })
  })

  it("gives up without reloading when the chunk never comes back", async () => {
    const reload = vi.fn()
    install(reload, vi.fn().mockResolvedValue(false))
    navigateTo("/review/JOB-1")
    failChunkLoad()

    dispatchPreloadError()
    await vi.advanceTimersByTimeAsync(10_000)

    expect(reload).not.toHaveBeenCalled()
    expect(recordEvent).toHaveBeenLastCalledWith("stale_chunk_failure", { outcome: "still_missing", revision: "rev-1", attempt: 3 })
  })

  it("re-fetches the failed chunk for an in-page component without reloading under the operator", async () => {
    const reload = vi.fn()
    const probe = vi.fn().mockResolvedValue(true)
    const stopRecovery = installStaleChunkRecovery(reload, undefined, { probe, delays: [0] })
    uninstall = stopRecovery
    failChunkLoad()

    dispatchPreloadError()
    await vi.advanceTimersByTimeAsync(0)

    expect(probe).toHaveBeenCalledWith(chunk)
    expect(reload).not.toHaveBeenCalled()
  })

  it("probes the chunk a browser names in the import error", async () => {
    const probe = vi.fn().mockResolvedValue(true)
    uninstall = installStaleChunkRecovery(vi.fn(), undefined, { probe, delays: [0] })
    const event = new Event("vite:preloadError", { cancelable: true }) as Event & { payload?: unknown }
    event.payload = new TypeError(`Failed to fetch dynamically imported module: ${chunk}`)

    window.dispatchEvent(event)
    await vi.advanceTimersByTimeAsync(0)

    expect(probe).toHaveBeenCalledWith(chunk)
  })

  it("counts reloads across page loads in the session", () => {
    for (let pageLoad = 0; pageLoad < MAX_RELOADS_PER_REVISION; pageLoad += 1) {
      const stop = installStaleChunkRecovery(vi.fn(), undefined, { probe: vi.fn().mockResolvedValue(true) })
      expect(dispatchPreloadError().defaultPrevented).toBe(true)
      stop()
    }
    uninstall = installStaleChunkRecovery(vi.fn())

    expect(dispatchPreloadError().defaultPrevented).toBe(false)
  })
})

describe("probeAsset", () => {
  afterEach(() => vi.unstubAllGlobals())

  it("fetches past the browser cache so a cached failure is replaced", async () => {
    const fetchMock = vi.fn().mockResolvedValue(new Response("", { status: 200 }))
    vi.stubGlobal("fetch", fetchMock)

    await expect(probeAsset("/assets/spa-a.js")).resolves.toBe(true)
    expect(fetchMock).toHaveBeenCalledWith("/assets/spa-a.js", { cache: "reload", credentials: "same-origin" })
  })

  it("reports a missing or unreachable chunk as not served", async () => {
    vi.stubGlobal(
      "fetch",
      vi
        .fn()
        .mockResolvedValueOnce(new Response("", { status: 404 }))
        .mockRejectedValueOnce(new TypeError("offline"))
    )

    await expect(probeAsset("/assets/spa-a.js")).resolves.toBe(false)
    await expect(probeAsset("/assets/spa-a.js")).resolves.toBe(false)
  })
})
