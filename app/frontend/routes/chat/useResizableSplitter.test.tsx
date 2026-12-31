import { act, renderHook } from "@testing-library/react"
import type { MouseEvent as ReactMouseEvent } from "react"
import { afterEach, describe, expect, it, vi } from "vitest"
import { useResizableSplitter } from "./useResizableSplitter"

function resizeStartEvent(clientX: number): ReactMouseEvent<HTMLDivElement> {
  return { clientX, preventDefault: vi.fn() } as unknown as ReactMouseEvent<HTMLDivElement>
}

describe("useResizableSplitter", () => {
  afterEach(() => {
    window.localStorage.clear()
    vi.restoreAllMocks()
    vi.useRealTimers()
  })

  it("removes active window resize listeners when unmounted mid-drag", () => {
    const clampWidth = vi.fn((width: number) => width)
    const { result, unmount } = renderHook(() =>
      useResizableSplitter({
        widthKey: "splitter-width",
        collapsedKey: "splitter-collapsed",
        initialWidth: 160,
        initialCollapsed: false,
        defaultWidth: 160,
        snapClosedWidth: 40,
        reopenWidth: 72,
        clampWidth
      })
    )

    act(() => {
      result.current.beginResize(resizeStartEvent(100))
    })

    act(() => {
      window.dispatchEvent(new MouseEvent("mousemove", { clientX: 120 }))
    })
    expect(result.current.width).toBe(180)
    expect(window.localStorage.getItem("splitter-width")).toBe("180")

    unmount()
    clampWidth.mockClear()
    const setItem = vi.spyOn(window.localStorage, "setItem")
    act(() => {
      window.dispatchEvent(new MouseEvent("mousemove", { clientX: 220 }))
    })
    vi.useFakeTimers()
    act(() => {
      window.dispatchEvent(new MouseEvent("mouseup"))
    })

    expect(clampWidth, "Mousemove still resizes the unmounted splitter").not.toHaveBeenCalled()
    expect(window.localStorage.getItem("splitter-width")).toBe("180")
    expect(window.localStorage.getItem("splitter-collapsed")).toBe("false")
    expect(setItem).not.toHaveBeenCalledWith("splitter-width", expect.anything())
    expect(setItem).not.toHaveBeenCalledWith("splitter-collapsed", expect.anything())
    expect(vi.getTimerCount(), "A stale mouseup handler scheduled a drag reset").toBe(0)
  })

  it("clears the delayed dragged reset timer when unmounted after mouseup", () => {
    const { result, unmount } = renderHook(() =>
      useResizableSplitter({
        widthKey: "splitter-width",
        collapsedKey: "splitter-collapsed",
        initialWidth: 160,
        initialCollapsed: false,
        defaultWidth: 160,
        snapClosedWidth: 40,
        reopenWidth: 72,
        clampWidth: (width) => width
      })
    )

    act(() => {
      result.current.beginResize(resizeStartEvent(100))
    })
    vi.useFakeTimers()
    act(() => {
      window.dispatchEvent(new MouseEvent("mouseup"))
    })

    expect(vi.getTimerCount(), "Mouseup should defer the drag reset").toBeGreaterThan(0)
    unmount()
    expect(vi.getTimerCount(), "Drag reset still pending after unmount").toBe(0)
  })
})
