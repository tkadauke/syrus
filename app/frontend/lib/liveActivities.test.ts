import { afterEach, describe, expect, it, vi } from "vitest"
import { startLiveActivity, supportsLiveActivities } from "./liveActivities"

describe("live activity bridge", () => {
  afterEach(() => delete (window as typeof window & { webkit?: unknown }).webkit)

  it("is hidden in unsupported browsers and posts only the selected job id in the iOS shell", () => {
    expect(supportsLiveActivities()).toBe(false)
    const postMessage = vi.fn()
    ;(window as typeof window & { webkit?: unknown }).webkit = { messageHandlers: { syrusLiveActivity: { postMessage } } }
    expect(supportsLiveActivities()).toBe(true)
    startLiveActivity(42)
    expect(postMessage).toHaveBeenCalledWith({ action: "start", job_id: 42 })
  })
})
