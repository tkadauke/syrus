import { render } from "@testing-library/react"
import { afterEach, expect, it, vi } from "vitest"
import { StartupRenderMarker } from "./StartupRenderMarker"

afterEach(() => {
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
})

it("marks commit before the first completed paint boundary", () => {
  const mark = vi.fn()
  const callbacks: FrameRequestCallback[] = []
  vi.stubGlobal("SyrusStartupDiagnostics", { mark })
  vi.spyOn(window, "requestAnimationFrame").mockImplementation((callback) => {
    callbacks.push(callback)
    return callbacks.length
  })

  render(<StartupRenderMarker />)
  expect(mark).toHaveBeenCalledWith("react_commit")
  expect(mark).not.toHaveBeenCalledWith("react_post_paint")

  callbacks.shift()?.(10)
  expect(mark).not.toHaveBeenCalledWith("react_post_paint")
  callbacks.shift()?.(20)
  const milestones = mark.mock.calls.map(([name]) => name)
  expect(milestones.filter((name) => name === "react_commit" || name === "react_post_paint")).toEqual(["react_commit", "react_post_paint"])
})
