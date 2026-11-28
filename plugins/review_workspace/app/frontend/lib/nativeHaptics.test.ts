import { afterEach, describe, expect, it, vi } from "vitest"
import { beginReviewDragHaptics, cancelReviewDragHaptics, commitReviewDragHaptics, moveReviewDragHaptics } from "./nativeHaptics"

afterEach(() => {
  Reflect.deleteProperty(window, "webkit")
  vi.unstubAllGlobals()
})

describe("native review haptics adapter", () => {
  it("is a no-op in ordinary browsers", () => {
    expect(() => {
      beginReviewDragHaptics("drag_1")
      moveReviewDragHaptics("drag_1", 24)
      commitReviewDragHaptics("drag_1")
    }).not.toThrow()
  })

  it("sends the narrow gesture lifecycle to the iOS handler", () => {
    const postMessage = vi.fn()
    Object.assign(window, { webkit: { messageHandlers: { syrusHaptics: { postMessage } } } })
    beginReviewDragHaptics("drag_2", 30)
    moveReviewDragHaptics("drag_2", -61)
    commitReviewDragHaptics("drag_2")
    cancelReviewDragHaptics("drag_3")
    expect(postMessage.mock.calls.map(([message]) => message)).toEqual([
      { type: "begin", gestureId: "drag_2", increment: 30 },
      { type: "move", gestureId: "drag_2", distance: -61 },
      { type: "commit", gestureId: "drag_2" },
      { type: "cancel", gestureId: "drag_3" }
    ])
  })

  it("preserves the commit lifecycle for reduced motion without forwarding invalid distances", () => {
    const postMessage = vi.fn()
    Object.assign(window, { webkit: { messageHandlers: { syrusHaptics: { postMessage } } } })
    vi.stubGlobal(
      "matchMedia",
      vi.fn(() => ({ matches: true }))
    )
    beginReviewDragHaptics("drag_4")
    moveReviewDragHaptics("drag_4", Number.NaN)
    commitReviewDragHaptics("drag_4")
    expect(postMessage.mock.calls.map(([message]) => message)).toEqual([
      { type: "begin", gestureId: "drag_4", increment: 24 },
      { type: "commit", gestureId: "drag_4" }
    ])
  })
})
